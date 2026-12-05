// Vega56 Monitor
// A tiny macOS menu-bar + window app that reads AMD Radeon GPU telemetry
// (power, temperature, clocks, fan, utilisation) straight from the IORegistry,
// records CSV logs, and can optionally install a watchdog for mediaanalysisd.
//
// No third-party dependencies. Build with ./scripts/build.sh.

import AppKit
import Foundation
import ServiceManagement

// MARK: - Paths

let appSupportDir: URL = {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return base.appendingPathComponent("Vega56Monitor", isDirectory: true)
}()

let recordsDir = appSupportDir.appendingPathComponent("records", isDirectory: true)
let guardDir = appSupportDir.appendingPathComponent("guard", isDirectory: true)

// MARK: - Helpers

func fs(_ path: String) -> String {
    (path as NSString).expandingTildeInPath
}

@discardableResult
func runProcess(_ launchPath: String, _ args: [String], timeout: TimeInterval = 4) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: launchPath)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
    } catch {
        return (-1, "")
    }
    let deadline = Date().addingTimeInterval(timeout)
    while p.isRunning && Date() < deadline {
        usleep(20_000)
    }
    if p.isRunning {
        p.terminate()
        p.waitUntilExit()
        return (-2, "")
    }
    p.waitUntilExit()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

func nowString() -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f.string(from: Date())
}

// MARK: - Sample

struct GpuSample {
    var utilA: Int?
    var utilB: Int?
    var coreMHz: Int?
    var memMHz: Int?
    /// Driver-reported "Total Power(W)". Measured against a wall meter this value
    /// reads about 2x the real board power on this platform, so the UI/CSV use
    /// powerW below (raw * powerScale).
    var rawPowerW: Int?
    var powerW: Int?
    var tempC: Int?
    var fanRPM: Int?
    var fanPct: Int?
    var vramMB: Int?
    var gfxCmds: Int?
    var uvdDec: Int?
    var vceEnc: Int?
    var displayAsleep: Bool = false
    var mediaanalysisRunning: Bool = false
    var gpuName: String = "AMD Radeon RX Vega 56"
}

// Calibration: on this black-apple Vega 56 the driver's Total Power(W) is
// consistently 2x the wall-meter reading (50% load: 94 W -> ~47 W rise;
// full load: 420 W -> ~210 W, matching the 210 W Vega 56 TDP).
let powerScale = 0.5

enum GpuReader {

    static func anyInt(_ dict: [String: Any], _ key: String) -> Int? {
        if let n = dict[key] as? NSNumber { return n.intValue }
        if let n = dict[key] as? Int { return n }
        if let s = dict[key] as? String { return Int(s) }
        return nil
    }

    static func findAccelerator(_ object: Any) -> [String: Any]? {
        if let dict = object as? [String: Any] {
            if dict["PerformanceStatistics"] is [String: Any] {
                return dict
            }
            for (_, v) in dict {
                if let found = findAccelerator(v) { return found }
            }
        } else if let arr = object as? [Any] {
            for v in arr {
                if let found = findAccelerator(v) { return found }
            }
        }
        return nil
    }

    static func read() -> GpuSample? {
        let (status, output) = runProcess("/usr/sbin/ioreg", ["-a", "-r", "-d", "1", "-c", "IOAccelerator"])
        guard status == 0, let data = output.data(using: .utf8) else { return nil }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let accel = findAccelerator(plist),
              let stats = accel["PerformanceStatistics"] as? [String: Any] else { return nil }

        var s = GpuSample()
        s.utilA = anyInt(stats, "Device Utilization %")
        s.coreMHz = anyInt(stats, "Core Clock(MHz)")
        s.memMHz = anyInt(stats, "Memory Clock(MHz)")
        s.rawPowerW = anyInt(stats, "Total Power(W)")
        s.powerW = s.rawPowerW.map { Int((Double($0) * powerScale).rounded()) }
        s.tempC = anyInt(stats, "Temperature(C)")
        s.fanRPM = anyInt(stats, "Fan Speed(RPM)")
        s.fanPct = anyInt(stats, "Fan Speed(%)")
        if let vram = anyInt(stats, "inUseVidMemoryBytes") {
            s.vramMB = vram / 1_048_576
        }
        s.gfxCmds = anyInt(stats, "HWChannel GFX | Commands Submitted")
        s.uvdDec = anyInt(stats, "HWChannel UVDDec | Commands Submitted")
        s.vceEnc = anyInt(stats, "HWChannel VCE | Commands Submitted")

        // A second "Device Utilization %" lives in the accumulators; expose it as utilB.
        if let accum = accel["PerformanceStatisticsAccum"] as? [String: Any] {
            s.utilB = anyInt(accum, "Device Utilization %")
        }

        if let model = accel["model"] as? String, !model.isEmpty {
            s.gpuName = model
        }

        // Display power state: pmset reports the display wrangler state; 0 means asleep.
        let (ps, pout) = runProcess("/usr/bin/pmset", ["-g", "powerstate", "IODisplayWrangler"])
        if ps == 0 {
            let lines = pout.split(separator: "\n")
            if let last = lines.last {
                let cols = last.split(separator: " ", omittingEmptySubsequences: true)
                if cols.count >= 2, let st = Int(cols[1]) {
                    s.displayAsleep = (st == 0)
                }
            }
        }

        let (pg, _) = runProcess("/usr/bin/pgrep", ["-x", "mediaanalysisd"])
        s.mediaanalysisRunning = (pg == 0)
        return s
    }
}

// MARK: - CSV recorder

final class CSVRecorder {
    let url: URL
    private var handle: FileHandle?
    private(set) var count = 0

    static let header = "time,disp_asleep,util_a,util_b,core_mhz,mem_mhz,power_w,temp_c,fan_rpm,vram_used_mb,gfx_cmds,uvd_dec,vce_enc,top1,top2\n"

    init?() {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: recordsDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmmss"
        url = recordsDir.appendingPathComponent("gpu_\(f.string(from: Date())).csv")
        guard fm.createFile(atPath: url.path, contents: CSVRecorder.header.data(using: .utf8)) else { return nil }
        handle = try? FileHandle(forWritingTo: url)
        handle?.seekToEndOfFile()
    }

    func append(_ s: GpuSample) {
        let line = [
            nowString(),
            s.displayAsleep ? "1" : "0",
            str(s.utilA), str(s.utilB), str(s.coreMHz), str(s.memMHz),
            str(s.powerW), str(s.tempC), str(s.fanRPM), str(s.vramMB),
            str(s.gfxCmds), str(s.uvdDec), str(s.vceEnc), "", ""
        ].joined(separator: ",") + "\n"
        if let d = line.data(using: .utf8) {
            handle?.write(d)
            count += 1
        }
    }

    func close() {
        if let d = "done \(nowString())\n".data(using: .utf8) {
            handle?.write(d)
        }
        handle?.closeFile()
        handle = nil
    }

    private func str(_ v: Int?) -> String { v.map(String.init) ?? "" }
}

// MARK: - AppDelegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {

    var statusItem: NSStatusItem!
    var window: NSWindow!
    var timer: Timer?
    var sample: GpuSample?
    var recorder: CSVRecorder?

    // Status menu items
    let powerItem = NSMenuItem(title: "功耗 —", action: nil, keyEquivalent: "")
    let tempItem = NSMenuItem(title: "温度 —", action: nil, keyEquivalent: "")
    let fanItem = NSMenuItem(title: "风扇 —", action: nil, keyEquivalent: "")
    let clockItem = NSMenuItem(title: "频率 —", action: nil, keyEquivalent: "")
    let utilItem = NSMenuItem(title: "占用 —", action: nil, keyEquivalent: "")
    let displayItem = NSMenuItem(title: "显示器 —", action: nil, keyEquivalent: "")
    let mediaItem = NSMenuItem(title: "mediaanalysisd —", action: nil, keyEquivalent: "")
    lazy var recordItem = NSMenuItem(title: "开始记录 CSV", action: #selector(toggleRecording), keyEquivalent: "r")
    lazy var guardItem = NSMenuItem(title: "停用 mediaanalysisd（根因）", action: #selector(toggleGuard), keyEquivalent: "")
    lazy var autostartItem = NSMenuItem(title: "登录时自动启动", action: #selector(toggleAutostart), keyEquivalent: "")

    // Window labels
    let nameLabel = NSTextField(labelWithString: "AMD Radeon RX Vega 56")
    let powerLabel = NSTextField(labelWithString: "— W")
    let tempLabel = NSTextField(labelWithString: "— °C")
    let fanLabel = NSTextField(labelWithString: "— RPM")
    let clockLabel = NSTextField(labelWithString: "— MHz")
    let vramLabel = NSTextField(labelWithString: "— MB")
    let utilLabel = NSTextField(labelWithString: "— %")
    let stateLabel = NSTextField(labelWithString: "读取中…")
    let recordButton = NSButton(title: "开始记录 CSV", target: nil, action: nil)
    let guardButton = NSButton(title: "停用 mediaanalysisd", target: nil, action: nil)
    let autostartButton = NSButton(checkboxWithTitle: "登录时自动启动", target: nil, action: nil)

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenuBar()
        // Login items fire a few seconds after boot. Start silently in that case
        // (menu bar only), so logging in does not pop a window over the desktop.
        let launchedAtLogin = Date().timeIntervalSince(Self.bootDate() ?? Date()) < 300
        let quiet = launchedAtLogin || CommandLine.arguments.contains("--quiet")
        buildWindow(show: !quiet)
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        recorder?.close()
    }

    // Two-line menu-bar label: card name on top, power + temperature below.
    func statusTitle(power: Int?, temp: Int?) -> NSAttributedString {
        let line1 = "VEGA 56"
        let line2 = "\(power.map { "\($0)W" } ?? "—W") \(temp.map { "\($0)°" } ?? "—°")"
        let attrs1: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 8.5, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
        ]
        let attrs2: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium),
            .foregroundColor: NSColor.labelColor,
        ]
        let s = NSMutableAttributedString(string: line1 + "\n", attributes: attrs1)
        s.append(NSAttributedString(string: line2, attributes: attrs2))
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineSpacing = -2
        s.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: s.length))
        return s
    }

    // MARK: Menu bar

    func buildMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: 66)
        if let b = statusItem.button {
            b.font = NSFont.systemFont(ofSize: 9)
            b.cell?.wraps = true
            b.cell?.usesSingleLineMode = false
            b.cell?.alignment = .center
            b.attributedTitle = statusTitle(power: nil, temp: nil)
        }

        let menu = NSMenu()
        let showItem = NSMenuItem(title: "显示监视窗口", action: #selector(showWindow), keyEquivalent: "o")
        showItem.target = self
        menu.addItem(showItem)
        menu.addItem(.separator())
        for item in [powerItem, tempItem, fanItem, clockItem, utilItem, displayItem, mediaItem] {
            item.isEnabled = false
            menu.addItem(item)
        }
        menu.addItem(.separator())
        recordItem.target = self
        menu.addItem(recordItem)
        let openItem = NSMenuItem(title: "打开记录文件夹", action: #selector(openRecords), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        menu.addItem(.separator())
        guardItem.target = self
        menu.addItem(guardItem)
        autostartItem.target = self
        menu.addItem(autostartItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 Vega56 Monitor", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)
        statusItem.menu = menu
    }

    @objc func showWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openRecords() {
        try? FileManager.default.createDirectory(at: recordsDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(recordsDir)
    }

    // MARK: Window

    func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: size, weight: weight)
        l.textColor = color
        return l
    }

    func metricRow(_ title: String, _ valueLabel: NSTextField) -> NSView {
        let t = label(title, size: 12, color: .secondaryLabelColor)
        t.alignment = .left
        valueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        valueLabel.alignment = .right
        valueLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [t, valueLabel])
        row.orientation = .horizontal
        row.distribution = .fill
        row.spacing = 12
        return row
    }

    func buildWindow(show: Bool) {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 596),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false)
        window.title = "Vega56 Monitor"
        window.center()
        window.delegate = self
        window.isReleasedWhenClosed = false

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 14
        root.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 22, right: 24)
        root.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 92).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 92).isActive = true

        let iconRow = NSStackView(views: [icon])
        iconRow.alignment = .centerX

        let title = label("Vega56 Monitor", size: 26, weight: .bold)
        nameLabel.font = NSFont.systemFont(ofSize: 13)
        nameLabel.textColor = .secondaryLabelColor

        powerLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 46, weight: .light)
        powerLabel.alignment = .center
        let powerRow = NSStackView(views: [powerLabel])
        powerRow.alignment = .centerX

        stateLabel.font = NSFont.systemFont(ofSize: 12)
        stateLabel.textColor = .secondaryLabelColor
        stateLabel.alignment = .center

        let grid = NSStackView(views: [
            metricRow("温度", tempLabel),
            metricRow("风扇", fanLabel),
            metricRow("核心 / 显存", clockLabel),
            metricRow("显存占用", vramLabel),
            metricRow("GPU 利用率", utilLabel),
        ])
        grid.orientation = .vertical
        grid.spacing = 8
        grid.alignment = .leading

        recordButton.target = self
        recordButton.action = #selector(toggleRecording)
        recordButton.bezelStyle = .rounded
        recordButton.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let openButton = NSButton(title: "打开记录文件夹", target: self, action: #selector(openRecords))
        openButton.bezelStyle = .rounded

        guardButton.target = self
        guardButton.action = #selector(toggleGuard)
        guardButton.bezelStyle = .rounded

        autostartButton.target = self
        autostartButton.action = #selector(toggleAutostart)

        let buttonRow = NSStackView(views: [recordButton, openButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 10

        let footer = label("功耗为墙插校准值（驱动上报 × 0.5）· 数据源：IORegistry · 每 2 秒刷新", size: 11, color: .tertiaryLabelColor)

        for v in [iconRow, title, nameLabel, powerRow, stateLabel, grid, buttonRow, guardButton, autostartButton, footer] {
            root.addArrangedSubview(v)
        }
        // Centre the title and name.
        root.setCustomSpacing(2, after: title)

        let content = window.contentView!
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor),
            grid.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -48),
        ])
        // Centre rows that should be centred.
        for v in [iconRow, title, nameLabel, powerRow, stateLabel, footer, guardButton, autostartButton] {
            v.translatesAutoresizingMaskIntoConstraints = false
        }
        iconRow.centerXAnchor.constraint(equalTo: root.centerXAnchor).isActive = true
        title.centerXAnchor.constraint(equalTo: root.centerXAnchor).isActive = true
        nameLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor).isActive = true
        powerRow.centerXAnchor.constraint(equalTo: root.centerXAnchor).isActive = true
        stateLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor).isActive = true
        guardButton.centerXAnchor.constraint(equalTo: root.centerXAnchor).isActive = true
        autostartButton.centerXAnchor.constraint(equalTo: root.centerXAnchor).isActive = true

        window.contentView?.wantsLayer = true
        window.contentView?.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        if show {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    static func bootDate() -> Date? {
        var mib = [CTL_KERN, KERN_BOOTTIME]
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(tv.tv_sec))
    }

    // MARK: Refresh

    func refresh() {
        guard let s = GpuReader.read() else {
            statusItem.button?.attributedTitle = statusTitle(power: nil, temp: nil)
            stateLabel.stringValue = "未检测到 AMD GPU（IORegistry 无 IOAccelerator 数据）"
            return
        }
        sample = s
        recorder?.append(s)

        let power = s.powerW.map { "\($0) W" } ?? "— W"
        let temp = s.tempC.map { "\($0) °C" } ?? "— °C"
        let fan = s.fanRPM.map { "\($0) RPM" + (s.fanPct.map { " (\($0)%)" } ?? "") } ?? "— RPM"
        let clocks = "\(s.coreMHz.map(String.init) ?? "—") / \(s.memMHz.map(String.init) ?? "—") MHz"
        let util = s.utilA.map { "\($0)%" } ?? "— %"
        let vram = s.vramMB.map { "\($0) MB" } ?? "— MB"

        powerLabel.stringValue = power
        tempLabel.stringValue = temp
        fanLabel.stringValue = fan
        clockLabel.stringValue = clocks
        vramLabel.stringValue = vram
        utilLabel.stringValue = util
        nameLabel.stringValue = s.gpuName

        statusItem.button?.attributedTitle = statusTitle(power: s.powerW, temp: s.tempC)

        powerItem.title = "功耗　\(power)"
        tempItem.title = "温度　\(temp)"
        fanItem.title = "风扇　\(fan)"
        clockItem.title = "频率　\(clocks)"
        utilItem.title = "占用　\(util)"
        displayItem.title = "显示器　\(s.displayAsleep ? "睡眠" : "唤醒")"

        if s.mediaanalysisRunning {
            mediaItem.title = "mediaanalysisd　运行中（会拉高空闲功耗）"
        } else {
            mediaItem.title = "mediaanalysisd　未运行"
        }

        var states: [String] = []
        if s.displayAsleep { states.append("显示器睡眠") }
        if s.mediaanalysisRunning { states.append("后台媒体分析正在占用 GPU") }
        if recorder != nil { states.append("记录中 \(recorder!.count) 条") }
        stateLabel.stringValue = states.isEmpty ? "空闲监测中" : states.joined(separator: " · ")
        stateLabel.textColor = s.mediaanalysisRunning ? .systemOrange : .secondaryLabelColor

        recordItem.title = recorder == nil ? "开始记录 CSV" : "停止记录 CSV（\(recorder!.count) 条）"
        recordButton.title = recordItem.title

        guardButton.title = isGuardInstalled() ? "恢复 mediaanalysisd" : "停用 mediaanalysisd"
        guardItem.title = guardButton.title

        let auto = isAutostartEnabled()
        autostartButton.state = auto ? .on : .off
        autostartItem.state = auto ? .on : .off
    }

    // MARK: Recording

    @objc func toggleRecording() {
        if let r = recorder {
            r.close()
            recorder = nil
            if let s = sample { _ = s }
        } else {
            guard let r = CSVRecorder() else {
                let a = NSAlert()
                a.messageText = "无法创建记录文件"
                a.informativeText = "检查 \(recordsDir.path) 的写入权限。"
                a.runModal()
                return
            }
            recorder = r
            if let s = sample { recorder?.append(s) }
        }
        refresh()
    }

    // MARK: Autostart (launch at login)

    func legacyAutostartPlistPath() -> String {
        fs("~/Library/LaunchAgents/io.github.changjianghome.vega56monitor.autostart.plist")
    }

    func isAutostartEnabled() -> Bool {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return FileManager.default.fileExists(atPath: legacyAutostartPlistPath())
    }

    @objc func toggleAutostart() {
        if #available(macOS 13.0, *) {
            do {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                } else {
                    try SMAppService.mainApp.register()
                }
            } catch {
                alert("设置开机启动失败", "\(error.localizedDescription)\n\n请先把 Vega56Monitor.app 放进「应用程序」文件夹再试。")
            }
        } else {
            legacyAutostart(enable: !isAutostartEnabled())
        }
        refresh()
    }

    /// macOS 12 fallback: a per-user LaunchAgent that opens the bundle at login.
    func legacyAutostart(enable: Bool) {
        let path = legacyAutostartPlistPath()
        let uid = getuid()
        if enable {
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>Label</key><string>io.github.changjianghome.vega56monitor.autostart</string>
                <key>ProgramArguments</key>
                <array><string>/usr/bin/open</string><string>-b</string><string>io.github.changjianghome.vega56monitor</string></array>
                <key>RunAtLoad</key><true/>
            </dict>
            </plist>
            """
            try? plist.write(toFile: path, atomically: true, encoding: .utf8)
            _ = runProcess("/bin/launchctl", ["bootstrap", "gui/\(uid)", path])
        } else {
            _ = runProcess("/bin/launchctl", ["bootout", "gui/\(uid)/io.github.changjianghome.vega56monitor.autostart"])
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    // MARK: mediaanalysisd guard

    func guardPlistPath() -> String {
        fs("~/Library/LaunchAgents/local.vega56.monitor.guard.plist")
    }

    func isGuardInstalled() -> Bool {
        FileManager.default.fileExists(atPath: fs(guardPlistPath())) && FileManager.default.fileExists(atPath: guardDir.appendingPathComponent("guard.sh").path)
    }

    @objc func toggleGuard() {
        if isGuardInstalled() {
            installGuard(enable: false)
        } else {
            installGuard(enable: true)
        }
    }

    func installGuard(enable: Bool) {
        try? FileManager.default.createDirectory(at: guardDir, withIntermediateDirectories: true)
        let guardScript = guardDir.appendingPathComponent("guard.sh")
        let script = """
        #!/bin/zsh
        # Watchdog installed by Vega56 Monitor. Reaps mediaanalysisd if the system relaunches it.
        LOG="\(guardDir.path)/guard.log"
        PIDS=$(pgrep -x mediaanalysisd 2>/dev/null)
        if [[ -n "$PIDS" ]]; then
          echo "$(date '+%F %T') found mediaanalysisd: $(echo $PIDS | tr '\\n' ' ') -> kill" >> "$LOG"
          pkill -x mediaanalysisd 2>/dev/null
          sleep 1
          LEFT=$(pgrep -x mediaanalysisd 2>/dev/null | tr '\\n' ' ')
          echo "$(date '+%F %T') after kill: ${LEFT:-none}" >> "$LOG"
        fi
        """
        try? script.write(to: guardScript, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: guardScript.path)

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>local.vega56.monitor.guard</string>
            <key>ProgramArguments</key>
            <array><string>/bin/zsh</string><string>\(guardScript.path)</string></array>
            <key>RunAtLoad</key><true/>
            <key>StartInterval</key><integer>300</integer>
            <key>StandardOutPath</key><string>\(guardDir.path)/guard_launchd.log</string>
            <key>StandardErrorPath</key><string>\(guardDir.path)/guard_launchd.err</string>
        </dict>
        </plist>
        """
        let plistPath = guardPlistPath()
        try? plist.write(toFile: plistPath, atomically: true, encoding: .utf8)

        let uid = getuid()
        if enable {
            // The disable database entry lives in a root-owned file on current macOS,
            // so ask for administrator rights once.
            let cmd = """
            /bin/launchctl bootout gui/\(uid)/local.vega56.monitor.guard 2>/dev/null; \
            /bin/launchctl bootstrap gui/\(uid) "\(plistPath)"; \
            /bin/launchctl enable gui/\(uid)/local.vega56.monitor.guard; \
            /bin/launchctl disable gui/\(uid)/com.apple.mediaanalysisd; \
            /usr/bin/pkill -x mediaanalysisd 2>/dev/null; \
            /bin/launchctl kickstart -k gui/\(uid)/local.vega56.monitor.guard 2>/dev/null; \
            echo OK
            """
            let (ok, out) = runPrivileged(cmd)
            if !ok || !out.contains("OK") {
                alert("安装失败", "未能安装 mediaanalysisd 守卫。\n\n\(out)")
            }
        } else {
            let cmd = """
            /bin/launchctl bootout gui/\(uid)/local.vega56.monitor.guard 2>/dev/null; \
            /bin/launchctl enable gui/\(uid)/com.apple.mediaanalysisd; \
            /bin/rm -f "\(plistPath)"; \
            echo OK
            """
            let (ok, out) = runPrivileged(cmd)
            if !ok || !out.contains("OK") {
                alert("恢复失败", "未能恢复 mediaanalysisd。\n\n\(out)")
            }
        }
        refresh()
    }

    /// Run a shell command via AppleScript with an administrator prompt.
    func runPrivileged(_ command: String) -> (Bool, String) {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with administrator privileges"
        var err: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return (false, "AppleScript 初始化失败") }
        let result = script.executeAndReturnError(&err)
        if let err = err {
            let msg = (err[NSAppleScript.errorMessage] as? String) ?? "\(err)"
            return (false, msg)
        }
        return (true, result.stringValue ?? "")
    }

    func alert(_ title: String, _ body: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = body
        a.alertStyle = .warning
        a.runModal()
    }
}

// MARK: - Main

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
let mainMenu = NSMenu()
let appMenuItem = NSMenuItem()
mainMenu.addItem(appMenuItem)
let appMenu = NSMenu()
appMenu.addItem(NSMenuItem(title: "关于 Vega56 Monitor", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""))
appMenu.addItem(.separator())
appMenu.addItem(NSMenuItem(title: "隐藏", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
appMenu.addItem(NSMenuItem(title: "退出 Vega56 Monitor", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
appMenuItem.submenu = appMenu
app.mainMenu = mainMenu
app.run()

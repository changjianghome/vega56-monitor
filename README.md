# Vega56 Monitor

一个只读的 macOS 显卡监测小工具。菜单栏实时显示 AMD Radeon 显卡的功耗、温度、风扇转速、核心/显存频率、显存占用和 GPU 利用率，可把采样写成 CSV，并可选安装一个 `mediaanalysisd` 看门狗。

为 **AMD Radeon RX Vega 56**（黑苹果 / X99 平台）编写，数据直接来自 IORegistry（`IOAccelerator` / `AMDRadeonX5000`），不注入内核扩展、不需要 root、不修改显卡驱动。

![icon](Resources/icon_master.png)

![screenshot](assets/screenshot_v3.png)

## 功能

- **菜单栏常驻（不占 Dock）**：两行显示，上排 `VEGA 56` 显卡名，下排 `14W 40°` 功耗与温度
- **主窗口**：功耗、温度、风扇 RPM / 百分比、核心与显存频率、显存占用、GPU 利用率、显示器睡眠状态、`mediaanalysisd` 是否在跑
- **CSV 记录**：每 2 秒一条，字段与排查脚本一致，默认写入
  `~/Library/Application Support/Vega56Monitor/records/`
- **登录时自动启动**：主窗口勾选即可，默认关闭；macOS 13+ 走系统 `SMAppService`（会出现在「系统设置 → 通用 → 登录项」），macOS 12 回退到用户 LaunchAgent
- **静默启动**：登录自启时只在菜单栏出现，不弹主窗口；手动打开（开机 5 分钟后）仍会显示窗口。也可以用 `open -a Vega56Monitor --args --quiet` 强制静默
- **可选的 mediaanalysisd 看门狗**：`mediaanalysisd`（照片/视频场景分析）在空闲时会拉起 GPU 推理，是这类平台「静置后显卡飙到 100W+、一动鼠标就掉」的常见根因。工具可以安装一个 LaunchAgent，每 5 分钟检查一次并结束该进程。
  - 默认**不启用**，需要手动点按钮并输入管理员密码
  - 副作用：照片/聚焦里的看图识物、Live Text 视觉搜索会失去分析结果
  - 真正的长期方案仍然是系统层面（如 OpenCore RestrictEvents 的 `revblock=pci,media`），本工具的看门狗只是兜底

## 安装

1. 下载 `Vega56_Monitor_v1.0.3.dmg`（仓库 `dist/` 或 Releases）
2. 打开 DMG，把 `Vega56Monitor.app` 拖进「应用程序」
3. 首次打开被 Gatekeeper 拦下时：在 Finder 里 **右键 → 打开**，或执行

   ```bash
   xattr -dr com.apple.quarantine /Applications/Vega56Monitor.app
   ```

4. 启动后图标出现在菜单栏：上排显卡名、下排功耗与温度。这是菜单栏应用，**Dock 里不会出现图标**；关掉窗口后从菜单栏图标 →「显示监视窗口」重新打开。

应用是 ad-hoc 签名，没有 Apple 开发者公证。

系统要求：macOS 12+。已在 macOS 26.7.3（x86_64，Xeon E5-2698B v3 + RX Vega 56）实测。

## 实测背景

这台机器的原始问题：空闲时 GPU 功耗从 30W 飙到 100W+（峰值 245W / 73℃），动一下鼠标又立刻回落。用同类采样脚本定位到 `mediaanalysisd` 后：

| 状态 | 核心频率 | 整卡功耗（驱动原始值） | 温度 |
|---|---|---|---|
| mediaanalysisd 分析中 | 1349–1772 MHz | 122–245 W | 52–73 ℃ |
| 结束进程后空闲 | 163–173 MHz | 33–35 W | 51–54 ℃ |

> 上表是驱动 IORegistry 的原始读数；本机实测为实际功耗的 2 倍，换算见下方「功耗校准」。

本工具就是把那套采样逻辑做成了可双击运行的小应用。

## 功耗校准（2026-12-05 墙插实测）

这块 Vega 56 在黑苹果下，驱动 `PerformanceStatistics` 里的 `Total Power(W)` 恰好是**实际板载功耗的 2 倍**。用墙插功率计同时对照：

| 状态 | 驱动上报 | 墙插实测/推算 | 应用显示 |
|---|---|---|---|
| 空闲 | 23–33 W | 约 12–17 W | 12–17 W |
| 50% GPU 负载 | 87–104 W | 约 44–52 W 增量 | 44–52 W |
| 100% GPU 负载（Metal） | 417–424 W | 约 210 W（与 Vega 56 的 210 W TDP 吻合） | 209–212 W |

因此应用内统一按 `powerScale = 0.5` 换算后再显示和写 CSV。**这个系数是本机 + 当前驱动实测出来的**；换显卡、换驱动版本或换机型时需要重新对照一次，改 `Sources/Vega56Monitor/main.swift` 顶部的 `powerScale` 即可。

温度、风扇、频率、利用率是驱动真实寄存器读数，未做任何缩放。

## 从源码构建

需要 Xcode Command Line Tools（`swiftc`、`iconutil`、`hdiutil`）：

```bash
./scripts/build.sh      # 生成 build/Vega56Monitor.app
./scripts/make_dmg.sh   # 生成 dist/Vega56_Monitor_v1.0.0.dmg
```

无第三方依赖、无 Swift Package、单文件 `Sources/Vega56Monitor/main.swift`。

## 数据字段说明

采样来自：

```bash
ioreg -a -r -d 1 -c IOAccelerator
```

读取 `PerformanceStatistics` 中的 `Total Power(W)`、`Temperature(C)`、`Fan Speed(RPM)`、`Core Clock(MHz)`、`Memory Clock(MHz)`、`Device Utilization %` 等键。不同 AMD 卡/驱动版本的键可能缺失，缺失时界面显示 `—`，不会崩溃。

CSV 列：

```
time,disp_asleep,util_a,util_b,core_mhz,mem_mhz,power_w,temp_c,fan_rpm,
vram_used_mb,gfx_cmds,uvd_dec,vce_enc,top1,top2
```

## 已知限制

- 只验证过 RX Vega 56 + macOS 26；其他 AMD 卡字段可能不同
- 没有 Intel/Apple Silicon 核显数据支持
- `mediaanalysisd` 看门狗依赖 launchd 用户域，系统大版本升级后可能需要重新安装
- 应用未公证，首次运行会被 Gatekeeper 提示

## 目录

```
Sources/Vega56Monitor/main.swift   # 全部应用代码
Resources/Info.plist               # bundle 信息
Resources/AppIcon.icns             # 图标
Resources/icon_master.png          # 图标源图（1024×1024）
scripts/build.sh                   # 编译 + ad-hoc 签名
scripts/make_dmg.sh                # 打包 DMG
scripts/agnes_image.py             # 生成图标用的免费出图脚本（可选）
```

## License

MIT

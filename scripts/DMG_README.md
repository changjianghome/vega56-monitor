# Vega56 Monitor 使用说明

1. 把 **Vega56Monitor.app** 拖进右侧的「应用程序」（Applications）文件夹。
2. 首次打开：在「应用程序」里右键点击它，选 **打开**，再点「打开」。
   （应用未做 Apple 公证，直接双击会被 Gatekeeper 拦下。）
   也可以用终端执行：

   ```
   xattr -dr com.apple.quarantine /Applications/Vega56Monitor.app
   ```

3. 启动后图标出现在菜单栏，点击可看实时功耗/温度；主窗口显示完整指标。
4. 「开始记录 CSV」把采样写到
   `~/Library/Application Support/Vega56Monitor/records/`
5. 「停用 mediaanalysisd」需要管理员密码，会安装一个每 5 分钟运行的看门狗，
   用于阻止系统在空闲时反复拉起照片/视频分析进程（该进程会让 AMD 显卡功耗大幅升高）。
   不需要时可随时点同一按钮恢复。

数据只读自 IORegistry，不需要关闭 SIP，不安装内核扩展。

源码与问题反馈：https://github.com/changjianghome/vega56-monitor

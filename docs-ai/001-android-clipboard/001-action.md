# 001 · Mac 到 Pixel 6 无线剪贴板实施记录

2026-12-23 · 本地功能分支 `feat/mac-android-clipboard` · [获批方案与验收条件](000-plan.md) · [构建与操作说明](../../macos/README.md)

## 交付范围

- 新增独立的 macOS 菜单栏应用。启动不注册登录项，不启动原来的 HTTP 服务。iPhone、网页、Windows、Linux 均保持原样。
- 用户明确选择设备并决定是否开启同步。关闭时停止查找及读取。退出保留选择。重开后只自动连接已核验的原手机。断线、锁屏、休眠及重新连接都不补发旧内容。
- 仅传一次复制的一项普通文本，保留空格和换行，上限 65,536 个 UTF-8 字节。已标记的敏感、临时、自动生成内容和非文本项目跳过。未标记的验证码等仍可能发送，开启前会提示覆盖风险。
- Pixel 6 无需安装 APK。需用户开启无线调试并授权 Mac。临时 DEX 在已授权的 shell 进程中运行，写入后核对本次随机标签和内容，用户自行粘贴。关闭或退出不改手机的调试设置。
- 构建物仅用本机临时签名，未公证或发布。使用范围限本次 Apple Silicon Mac、已有 Platform Tools 35.0.2、Google Pixel 6 Android 17。系统更新后需复验内部接口。

## 实施时间线

| 模块 | 本地提交 | 实际落点 |
| --- | --- | --- |
| 方案 | `c25e4ee` | 确认稿、竞品对比和 [设计规范](../../DESIGN.md) |
| 状态和绑定 | `110b0a4`、`fcf6462`、`5dfcde1`、`91a9eed`、`a380128`、`83e9847`、`d68114e` | [Coordinator](../../macos/Sources/BridgeCore/Coordinator.swift) 控制会话和重连，[FileBindingStore](../../macos/Sources/BridgeCore/BindingStore.swift) 保存设备开关。每次落盘使用新标识与单独的同意记录核对 |
| Android | `0841ed4`、`2ae7e53` | [ClipboardAgent](../../macos/Android/ClipboardAgent.java)、[ShellContext](../../macos/Android/ShellContext.java)、帧解析、构建和打包 |
| 菜单栏 | `9416a16`、`cf4601f`、`b34669d`、`a9e43af` | [MenuController](../../macos/Sources/DropBridgeMac/MenuController.swift) 负责系统入口及退出，[PasteboardSource](../../macos/Sources/DropBridgeMac/PasteboardSource.swift) 复核权限、类型与复制版本 |
| 无线连接 | `7e713c2`、`b8fdaed`、`e5ff682` | [WirelessLink](../../macos/Sources/BridgeCore/WirelessLink.swift) 管理连接及回执。[AgentDeployment](../../macos/Sources/BridgeCore/AgentDeployment.swift) 独立处理目标确认、资源核验和临时目录 |

## 已取得的开发验证

1. 手机端先独立运行正式 DEX。拔线并核对无线服务端口后，在另一个临时进程中调用原生 EditText 的粘贴动作。链接、中文、多行组合表情、空白与符号、6,418 字节、65,536 字节均与输入的 SHA-256 相符。写入回执耗时 13–133 毫秒，未计 Mac 观察开销。结束后手机剪贴板已恢复，助手退出，临时目录删除。
2. 将正式剪贴板源接到独立的具名 NSPasteboard，走 Bonjour、ADB、临时助手和原生输入框。首轮五种常用样本从复制到写入回执为 51–161 毫秒，另测 64 KiB 边界。多 1 字节、敏感标记均跳过。快速复制三次最终与第三项一致。
3. 同一测试进程内重建同步控制器与连接。记住开启后，重启前文本不发送。记住关闭后读取次数不增加。忘记设备后回到未绑定。仅终止本次传输进程，约 7 秒自动恢复，断线期间复制的内容未补发。此项没有切换手机的无线调试开关。
4. 这些验证使用测试数据和独立的后台输入框。前台应用实际按键、手机可见输入框长按粘贴及对应录像单独验收。临时验证程序不进入应用包或仓库。

## 评审与修正

- 避免将断线前迟到的回执当成新会话成功。异步发送前复核复制版本。已撤销许可的旧设备记录不能在删除失败后恢复自动同步。剪贴板拒绝与本地网络拒绝由当前会话区分。
- 菜单首次未绑定时展开，主动重开应用可调出面板。按钮状态独立，选取 adb 时使用单独的系统文件选择器。候选版已实际走通输入页 Esc 返回和取消文件选择后恢复面板。
- 针对评审提出的端口兼容性疑问，重新核查 Pixel 6。该设备的 `dumpsys adb` 有一条独立的 `tls_port`，与发现地址完全相同。`getprop service.adb.tls.port` 为空。保留前者，不能核验时停止。Bonjour 失败时释放当前查询，允许同名服务重新解析。
- 专用 ADB 改由 [AdbSupervisor](../../macos/Sources/BridgeCore/AdbSupervisor.swift) 通过独占管道管理。强制结束测试宿主后，182 毫秒内确认监听消失，再次验证同机后清理原临时文件。对监护进程分别发送 TERM、INT、HUP，修前均残留监听，修后三次全部退出 0，默认 ADB 进程未改变。此测试没有同时强杀全部相关进程。

## 汇合版本与验收

本地提交 `e36384d` 完成接线。功能分支依次运行下列命令，退出码均为 0。应用和 ZIP 位于本机 `output/macos/`，不进 Git。解压后再次通过签名检查。

| 命令 | 结果 |
| --- | --- |
| `swift test --package-path macos` | 5 组、55 项全部通过。含权限来源、确认超时、身份不符、端口变化、锁屏和强制回收 |
| `bash macos/scripts/test-agent.sh` | 430 条断言通过，DEX 入口和 SHA-256 通过 |
| `swift build --package-path macos -c release`、`bash macos/scripts/package.sh` | Release 构建与打包通过，内置只读助手 |
| `codesign --verify --deep --strict --verbose=2 output/macos/DropBridge.app`、`plutil -lint output/macos/DropBridge.app/Contents/Info.plist` | 签名、资源和属性表有效 |
| `open output/macos/DropBridge.app` | 经原生界面选中唯一已授权的 Pixel 6，测试时在确认页选择开启，状态变为 Wi-Fi 已连接。临时测试完成已退出，设备与开启偏好保留 |

**正式包实测**。此时 USB 已重新接入，应用仍经独立 Wi-Fi 通道传输，核对两种连接确为同一台手机。首轮测试期间 Mac 剪贴板发生外部变化，测试工具停止写入并保留当时新内容。重新取基线后打开签名应用，约 5.2 秒观察到手机助手启动，旧内容没有发出。Mac 系统剪贴板按顺序写入链接、中文、多行表情、带空白的符号、6,418 字节和 65,536 字节六组数据，独立 Android 原生输入框粘贴结果全部匹配。单次从复制到粘贴校验耗时 61–155 毫秒，仅代表这次网络。敏感标记、65,537 字节均未覆盖前一项。应用退出后两端原内容恢复，助手和测试程序均为零残留，授权仍可用。

**证据索引**。本机 `output/macos/verification/` 下的 `commands.txt`、`menu.png`、`wireless.json`、`release-usb-and-wifi.json`、`kill-and-reconnect.json` 和 `release-supervisor.txt` 分别保存命令、应用窗口、拔线集成、正式应用及两类退出验证。仅保留脱敏结果，不记录正文。桌面检查由 computer_use 执行。Gemini Helium 独立核对事件顺序与证据缺口。

**与计划的差异**。为分离界面状态、部署和进程生命周期，按职责额外拆分 Swift 文件。ADB 服务由同一程序的独立监护入口管理，不持久化端口或 PID。正式应用测试使用系统剪贴板自动写入，手机接收端使用独立原生输入框，没有操作私人应用中的输入框。

**严格验收统计**。4 个开发切片均已合入。按原计划拆为 14 个平台观察点，TC1 通过，其余 13 个部分实测，完整验收受阻，已完成的最终断言均通过。TC2–TC8 要求的过程视频未齐，桌面工具只能录制含其他用户内容的整个显示器，故仅保留应用窗口截图和命令证据。分诊后保留以下待补项。

| 用例 | 已验证 | 待补条件与动作 |
| --- | --- | --- |
| TC2、TC3 及 Android 侧 | 已授权选择、确认、无线写入、原生粘贴校验 | 用独立未配对环境测首次配对及过期码。拔线后在可录制的非私人环境使用日常 Mac 应用按 ⌘C，手机可见输入框长按粘贴 |
| TC4 及 Android 侧 | 正式包记住开启，隔离验证关闭、忘记和损坏记录 | 用独立偏好执行完整的关、重启、忘记、再启动并留双端视频 |
| TC5、TC6 及 Android 侧 | 测试传输中断、自动重连、过滤及竞态 | 在不影响日常使用的时段切换 Wi-Fi、锁屏和拒绝系统授权，核查权限恢复与脱敏日志。未改动用户网络或配对设置 |
| TC7 及 Android 侧 | 隔离强退与再连接清理、正式包正常退出及信号回收 | 还需单独强制中断手机端助手，并录制真实应用强退及恢复全过程 |
| TC8 | 深色面板、手动输入页 Esc 返回、取消文件选择 | 独立环境下复核首页 Esc 收起、浅色、VoiceOver、长设备名和减少动态效果，补过程视频 |

# 004 — Mac 多设备单活绑定与通用 Android 兼容：方案

| | |
| --- | --- |
| **状态** | 已批准（2026-12-27，含本地 commit 授权；已本地交付，TC4 待真机 Redmi 8A 复测） |
| **锚定日期** | 2026-12-27 |
| **主要 PR / Commit** | `feat/multi-device-android-compat`：`42aa336`..`c60967d`（本地未 push） |
| **关联文档** | [001-android-clipboard](../001-android-clipboard/000-plan.md)、[003-mac-device-panel](../003-mac-device-panel/000-plan.md)、[DESIGN.md](../../DESIGN.md) |

## 背景

当前 `DropBridgeMac` 剪贴板同步存在两重限制：

1. **单设备绑定模型**：`Coordinator.binding` 仅保存单台设备（`macos/Sources/BridgeCore/Coordinator.swift`），`FileBindingStore` 仅落盘单个 `Binding`（`macos/Sources/BridgeCore/BindingStore.swift`）。接入另一台 USB 手机时只能报「接入的 USB 设备与绑定记录不符，已忽略」，无法快捷切换或追加绑定。
2. **硬编码机型/版本白名单**：`AdbTarget` 写死仅接受 `Google / Pixel 6 / oriole / SDK 37`（`macos/Sources/BridgeCore/AgentDeployment.swift`），且 `ShellContext.prepareSharedMemory()` 反射的 `com.android.internal.os.ApplicationSharedMemory` 在旧版本 Android 上会直接抛出 `ClassNotFoundException`（`macos/Android/ShellContext.java`）。

用户实际存在多台 Android 手机轮换场景（如 Google Pixel 6 Android 17 + Xiaomi Redmi 8A Android 10 / MIUI 12.5），需要支持**多设备列表 + 单活显式切换**并放开**Android 10（API 29）起通用真机兼容**。

## 目标

- **多设备单活管理**：支持记住多台已绑定 Android 手机，每台独立保存 `autoSync` 开关、`ConnectionMode` 与 `supportsWireless` 能力标记；同一时刻仅 1 台处于活跃同步状态，切换设备立即断开旧会话且绝不补发切换前复制的内容。
- **首页快捷切换与新设备入口**：首页顶部设备名支持下拉切换已绑定设备或发起「绑定新设备…」；插上另一台已绑定 USB 手机时提示并提供手动「切换」按钮，插上未绑定 USB 手机时提示并提供「绑定…」/「去绑定…」快捷入口。
- **无损取消与逐台忘记**：在已有绑定时进入「绑定新设备…」或 USB 快捷绑定流程，中途取消/返回无损恢复原激活设备及其开关；设置页支持查看全部已绑定设备并逐台切换或忘记（忘记非当前设备不中断当前同步，忘记当前设备自动切到剩余下一台并保留其开关，删空回首次引导页）。
- **通用 Android 真机兼容（API 29+）**：移除 Pixel 6 / SDK 37 硬编码限制，放开 Android 10（API 29）及以上真机（继续拒绝模拟器）；Android 10 仅支持 USB 调试并锁定「仅 USB」偏好，Android 11+（API 30+）同时支持 USB 与 TLS 无线调试。
- **向后兼容迁移**：保留旧版单设备 `device.json` 与 `UserDefaults` 同意令牌安全语义，升级后自动迁移已有 Pixel 6 绑定且不意外开启已关闭同步。

## 非目标（Out-of-Scope）

- **不做多设备同时广播同步** — 理由：避免敏感剪贴板内容意外广播到闲置备用机，并保持单会话状态机与 324 pt 菜单栏简洁反馈。
- **不做 Android 10 及以下明文 `adb tcpip 5555` 无线连接** — 理由：缺少 TLS 配对与端口校验，存在局域网明文暴露风险；Android 10 仅走 USB，无线调试仅面向 Android 11+ TLS。
- **不做手机端 APK、手机 → Mac 反向自动同步与剪贴板历史** — 理由：延续免安装只读临时 DEX 架构与单向低侵入定位。
- **不做自定义设备备注名** — 理由：沿用系统上报型号名，同名设备以序列号尾号自动区分。
- **不做按机型替换设备插画与跨 Mac 设备列表云同步** — 理由：沿用 `DESIGN.md` 统一 Mac+手机插画，所有记录仅存本机。

## Spike / 前置验证结论

2026-12-27 在真机 **Xiaomi Redmi 8A**（`21e728130807`，`olivelite`，Android 10 / API 29，MIUI V12.5.3.0.QCPCNXM，`persist.security.adbinput=1`）执行只读临时 DEX Spike（仓库与手机剪贴板零改动，临时文件已全部清理）：

- **通过项**：`Process.myUid() == SHELL_UID (2000)`、`Looper.prepareMainLooper()`、`ActivityThread.systemMain()`、`createPackageContext("com.android.shell", 0)`、`ContextImpl.mPackageInfo` / `createAppContext(ActivityThread, LoadedApk)`、`Instrumentation.newApplication`、`ClipboardManager` / `KeyguardManager` / `PowerManager` 获取、`unlocked()`、`getPrimaryClipDescription()`、内联 `ClipDescription.EXTRA_IS_SENSITIVE` 构造 `ClipData` 全部通过；`com.android.shell` 已获 `READ_CLIPBOARD_IN_BACKGROUND`。
- **唯一阻塞项**：`ShellContext.prepareSharedMemory()` 反射 `com.android.internal.os.ApplicationSharedMemory` 在 API 29 抛 `ClassNotFoundException`；捕获 `ClassNotFoundException` 安全跳过后初始化完全通过。
- **已核查边界**：
  - MIUI 12.5 初始化 `ActivityThread` 时向 stderr 输出无害 `ThemeCompatibilityLoader` 日志，stdout 保持纯净，且 `AdbProcess` 对 agent 已将 stderr 重定向至 `/dev/null`。
  - Android 10 `dumpsys adb` 无 `tls_port` 字段，印证需按 `sdk >= 30` 区分无线调试能力。
  - `ClipDescription.EXTRA_IS_SENSITIVE` 运行期字段在 API 29 不存在，依赖 `javac` 编译期内联字面量 `"android.content.extra.IS_SENSITIVE"`，不可改为反射读取。
  - 实际 `setPrimaryClip` + `readIfLabeled` 往返写入留待阶段 4 真机实测验证。

## UI / UX 设计锚点

- **风格基线与模式**：分支 A（沿用现有 [DESIGN.md](../../DESIGN.md) B 版设备视图 324 × 296 pt 视觉语言、圆角、色彩与 Mac+手机插画），`Operate` 工具模式，路径 1（真代码隔离 HTML 原型 + `impeccable shot` 截屏单上下文自审）。
- **设计正本与确认稿归档**：
  - 全仓唯一 `DESIGN.md` 正本：[DESIGN.md](../../DESIGN.md)
  - 确认稿归档目录：`docs-ai/004-multi-device-android-compat/ui/`（[交互原型](ui/index.html) · [深色四状态](ui/default-dark.png) · [浅色四状态](ui/default-light.png) · [连接设置](ui/settings.png) · [忘记与确认](ui/confirm.png) · [边界态](ui/edge.png)）
- **核心 UX 状态机**：
  - 首页设备名（可用宽 140 pt，尾部截断，完整型号保留辅助名称/tooltip）下拉菜单列出全部已绑定设备（当前项勾选 + 通道，其他 USB 在线标「USB 已接入」，重名带「· 尾号 XXXX」）与「绑定新设备…」；切换即断开旧会话并按目标开关恢复，不补发旧内容。
  - USB 接入提示：未绑定已授权「发现新 USB 设备 `<型号>`」+「绑定…」；未授权「发现新 USB 设备，允许调试后可绑定」+「去绑定…」；另一台已绑定「已接入 `<型号>`」+「切换」；插线绝不自动切换。
  - 新增绑定暂挂原会话，确认页显示验证通道、序列号尾号、Android 10 仅 USB 说明与返回恢复提示（原开显示「`<原设备>` 的同步已暂停，返回后恢复。」、原关显示「返回后，`<原设备>` 的同步仍会保持关闭。」），返回/Esc 无损恢复。
  - Android 10 设备在连接方式菜单和设置分段控件中锁定「仅 USB」，禁用其余两项并解释「Android 10 仅支持 USB 调试。」。
  - 设置页「已绑定设备」列出全部设备（行高 ≥ 53 pt），点非当前行切换，右侧独立「忘记…」（热区 ≥ 44 × 32 pt）进二次确认；忘记确认默认聚焦「取消」，明确区分忘记非当前设备、忘记当前设备（写明接替设备并保持其原有开关）与删空回首次引导。
- **无障碍与动效规格**：
  - 浅色底琥珀色提示 ≥ 5.4∶1、操作蓝 ≥ 5.8∶1、辅助文字 ≥ 5.5∶1；首页 Tab 顺序：设置 → 设备名 → 连接方式 → 可见 USB 操作 → 剪贴板同步 → 快速分享；Esc 逐层收起并还焦。
  - 入场 160 ms `cubic-bezier(0.23, 1, 0.32, 1)`，开关约 140 ms，菜单走系统原生过渡；**刻意不动清单**：插线、设备切换、锁屏、解锁、同步成功、时间更新、状态点与波纹插画均不加动画，减少动态效果时即时更新。
- **跨栈工程桥接**：原生 macOS SwiftUI / Swift 6（挂载 `swiftui-pro` + `write-swift` + `apple-design`），以 `DESIGN.md` 与 `ui/` 归档截图驱动 `S3`。

## 设计方案与关键接口

### 1. 契约与持久化（`macos/Sources/BridgeCore/Contract.swift`、`BindingStore.swift`）

- `Binding` 遵循 `Identifiable`（`id = deviceID`），新增 `public var supportsWireless: Bool`（默认 `true`，兼容旧 JSON 解码；`!supportsWireless` 时强制 `mode = .usb`）与计算属性 `public var effectiveMode: ConnectionMode { supportsWireless ? mode : .usb }`。
- `Session` 新增 `public let supportsWireless: Bool`（默认 `true`）。
- 新增 `BindingSet: Codable, Equatable, Sendable { public var activeDeviceID: String?; public var devices: [Binding] }`，维持不变量：无重复或空 `deviceID`、`devices` 非空时 `activeDeviceID` 必指向其中某台。
- `BindingStore` 新增 `loadAll() throws -> BindingSet`、`saveAll(_ set: BindingSet) throws`、`removeAll() throws`；`FileBindingStore` 采用 `version: 2` 格式写入同一 `device.json`（`0o600`），保留单代 `permit: UUID` 对应 `UserDefaults` 同意键（写入失败或文件回滚时撤销所有设备的 `autoSync`），并无损兼容读取旧版单设备 `device.json`。

### 2. 通用 Android 兼容（`macos/Android/ShellContext.java`、`macos/Sources/BridgeCore/AgentDeployment.swift`、`WirelessLink.swift`）

- `ShellContext.prepareSharedMemory()` 捕获 `ClassNotFoundException` 直接返回；保留内联 `EXTRA_IS_SENSITIVE` 与其余安全检查。
- `AdbTarget` 移除 `Pixel 6 / oriole / Google / sdk == 37` 硬编码，校验非模拟器（`ro.kernel.qemu`、`ro.boot.qemu`）、有效 `ro.serialno`、非空 `ro.product.manufacturer` 与 `sdk >= 29`；`model` 取 `ro.product.model`（空则回退 `ro.product.device` / `"Android"`），`supportsWireless = sdk >= 30`；无线路径额外校验 `sdk >= 30` 与现有 `AdbServer.verifyTLS`。
- `WirelessLink` 将 `target.supportsWireless` 写入返回的 `Session`。

### 3. 多设备单活状态机（`macos/Sources/BridgeCore/Coordinator.swift`）

- 公开状态：`bindings: [Binding]`、`activeDeviceID: String?`、`binding: Binding?`（计算属性）、`addingDevice: Bool`。
- 新增操作：
  - `switchDevice(to deviceID: String)`：立即 `reset()` 断开旧会话、更新 `activeDeviceID` 并持久化，按目标设备记住的 `autoSync` 进入 `.disabled` 或 `search()`。
  - `beginAddingDevice(via channel: SyncChannel? = nil)` / `beginBindingUSB(_ device: USBDevice)`：先 `reset()` 暂挂原设备（不改动其 `autoSync`），设 `addingDevice = true` 并以 `expected = nil`（或指定未绑定 USB 序列号）走发现/确认；若选择已绑定设备则原地更新元数据避免重复条目。
  - `cancelAddingDevice()`（及 `addingDevice == true` 时的 `cancel()`）：清零 `addingDevice` 并无损恢复原激活设备及其开关。
  - `forget(deviceID: String? = nil)`：忘记非当前设备时仅删记录并持久化，不打断当前同步；忘记当前激活设备时 `reset()`、删除并自动切到剩余邻近设备（保留其 `autoSync`，删空则回 `.unbound`）。
  - `refreshUSBDevices()`：供菜单栏面板展开时按需做一次被动 USB 扫描（`IOKit` 无物理设备时不启动/探测 `adb`），在不破坏后台关闭/仅 Wi-Fi 零轮询约束的前提下及时发现新插上的设备。

### 4. macOS 菜单栏交互（`macos/Sources/DropBridgeMac/*`）

- `DevicePanel.swift`：设备标题升级为原生下拉切换菜单（已绑定设备列表 + 当前勾选 + USB 在线标记 + 「绑定新设备…」）；Android 10 设备的连接方式菜单禁用「自动 / 仅 Wi-Fi」并提示「Android 10 仅支持 USB」；通知条支持两种可操作卡片行（已绑定另一台 USB → 「已接入 `<名>`」+「切换」；未绑定新 USB → 「发现新 USB 设备 `<名>`」+「绑定…」/「去绑定…」）。
- `ConnectionSettings.swift`：展示全部已绑定设备列表，支持逐台切换与单独「忘记」二次确认（区分忘记当前设备与忘记非当前设备的提示语）；为不支持无线调试的设备在设置内同样锁定「仅 USB」并附说明。
- `MenuModel.swift`、`USBConnection.swift`、`ConnectionSteps.swift`、`ConnectionView.swift`、`PanelStatus.swift`、`MenuController.swift`：更新文案（去除“仅限 Pixel 6 / Android 17”）、同名设备尾号区分、新增绑定返回/Esc 无损恢复、展开面板时触发 `refreshUSBDevices()`。

## 决策切片与检查点

总计 4 个高内聚切片（≤ 4，不设中间 C 节点），合入后统一进入阶段 4 全量打包与真机/桌面端黑盒验收。

| 切片 / 检查点 | 范围与核心改动 | 依赖 | 波次 | 风险 | 前置定向自测与证据形式 |
| --- | --- | --- | --- | --- | --- |
| S0 | 契约与多设备持久化底座：`macos/Sources/BridgeCore/Contract.swift`、`BindingStore.swift`、`macos/Tests/BridgeTests/Fixtures.swift`、`CoordinatorTests.swift`（新增 v2 存储、v1 自动迁移、同意撤销不变量单测） | - | W1 | 低 | `[cmd]` `swift test --package-path macos --filter "CoordinatorTests\|ChannelSwitchTests"` 退出码 `0` |
| S1 | 通用 Android 兼容与部署校验：`macos/Android/ShellContext.java`、`macos/Sources/BridgeCore/AgentDeployment.swift`、`WirelessLink.swift`、`macos/Tests/BridgeTests/WirelessTests.swift` | S0 | W2 | 高风险 | `[cmd]` `bash macos/scripts/test-agent.sh && swift test --package-path macos --filter "WirelessTests\|USBLinkTests"` 退出码 `0` |
| S2 | 多设备单活状态机与热插拔/切换/忘记逻辑：`macos/Sources/BridgeCore/Coordinator.swift`、`macos/Tests/BridgeTests/CoordinatorTests.swift`、`ChannelSwitchTests.swift` | S0 | W2 | 高风险 | `[cmd]` `swift test --package-path macos --filter "CoordinatorTests\|ChannelSwitchTests"` 退出码 `0` |
| S3 | macOS 菜单栏多设备切换、快捷绑定/切换通知、API 29 通道限制与设置管理 UI（对齐 2B `DESIGN.md` 与原型）：`macos/Sources/DropBridgeMac/*.swift`、`macos/Tests/BridgeTests/MenuTests.swift`、`USBMenuTests.swift`、`macos/README.md` | S1, S2 | W3 | 中 | `[cmd]` `swift test --package-path macos` 退出码 `0` |

## 冒烟与验收测试用例

所有命令失败必须非零退出，禁止临时补丁、固定 `sleep` 碰运气或放宽断言。

| 用例 | 测试场景 | 所属端 | 关联切片 | 执行命令 / 入口 | 预期结果与证据形式 |
| --- | --- | --- | --- | --- | --- |
| TC1 | Agent DEX 构建、API 29 兼容桩测试与全量 Swift/Rust 单元回归 | API | S0, S1, S2, S3 | `swift test --package-path macos && bash macos/scripts/test-agent.sh && cargo test --locked --manifest-path macos/QuickShare/Cargo.toml --workspace --target aarch64-apple-darwin` | `[cmd]` 全部退出码 `0`，覆盖 v1→v2 迁移、多设备切换/取消/忘记、API 29 兼容与无线校验用例 |
| TC2 | Release 完整打包与签名/摘要自检 | Desktop | S1, S2, S3 | `bash macos/scripts/package.sh && codesign --verify --deep --strict --verbose=2 output/macos/DropBridge.app` | `[cmd]` 退出码 `0`，生成 `output/macos/DropBridge.app` 且 `ClipboardAgent.jar` 摘要匹配 |
| TC3 | 菜单栏多设备下拉切换、API 29 仅 USB 禁用提示与设置页逐台管理（深浅色） | Desktop | S3 | 启动 `output/macos/DropBridge.app`，通过 `cua-driver` 打开菜单栏面板，检视首页设备下拉菜单、USB 新设备/已绑定设备提示条、连接方式菜单与设置页多设备列表及忘记确认 | `[screenshot+video]` 菜单栏面板宽度保持 324 pt 无截断溢出，深/浅色清晰可读；下拉菜单可列全部设备与「绑定新设备…」；Android 10 设备连接方式锁定「仅 USB」并展示原因；忘记非当前设备不打断当前状态 |
| TC4 | 真机 Redmi 8A（Android 10 / MIUI 12.5）USB 发现、快捷绑定、无损取消与实机剪贴板同步 | Android | S1, S2, S3 | 在已绑定原设备（或未绑定）状态下接入 USB 真机 Redmi 8A（`21e728130807`），经 DropBridge 面板完成「绑定…」→ 中途取消恢复 → 再次绑定确认开启 → 在 Mac 复制中文/换行文本并在手机验证粘贴/确认状态 | `[cmd+screenshot]` 面板提示发现 Redmi 8A 并提供「绑定…」；取消后原设备无损恢复；确认后状态变为 `USB 已连接`，Mac 复制后显示 `已同步到手机`，不显示正文；若 MIUI 12.5 限制写入则如实记录错误并定因 |
| TC5 | 多设备热插拔显式切换与忘记当前设备自动回退 | Desktop | S2, S3 | 绑定 Redmi 8A 与另一台设备记录（或真机+迁移记录），通过下拉菜单与 USB 提示条在两台设备间切换，测试切换不补发旧剪贴板、忘记非当前设备与忘记当前设备后的自动回退 | `[video]` 切换时旧连接立即断开且不补发切换前剪贴板；忘记当前设备自动切到剩余下一台并保持其原有开关，绝不意外开启已关闭设备 |

## 备选方案与决策

- **绑定管理：方案 B（多设备单活切换）vs 方案 A（单设备快捷换绑）vs 方案 C（多机广播）**：选方案 B。保留现有单 `LinkJob` / 单 `Session` 隐私与简洁模型，又避免在两台手机间频繁“忘记-重绑”。
- **USB 插线切换策略：始终手动显式切换 vs 自动静默切换**：选始终手动显式切换，确保用户在高敏感场景（密码/验证码）下完全清楚当前同步目标。
- **Android 10 无线调试：仅限 USB vs 放开 `adb tcpip 5555`**：选仅限 USB，守住 DropBridge 仅允许 TLS 认证无线调试的安全底线，并在 UI 层禁用/说明 Android 10 的无线选项以防误操作。
- **旧版存储迁移：复用 `device.json` 内置 v1→v2 解码 vs 新文件名**：选复用 `device.json`，保证单文件权限（`0o600`）与 `UserDefaults` 同意撤销机制连续无缝。

## 增补记录

（暂无）

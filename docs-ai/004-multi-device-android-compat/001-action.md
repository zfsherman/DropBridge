# 004 — Mac 多设备单活绑定与通用 Android 兼容：行动日志

## 时间线

| 日期 | 变更内容 | 引用 |
| --- | --- | --- |
| 2026-12-27 | 完成两轮需求收敛、Redmi 8A 只读 Spike 与阶段 2B 视觉设计，锚定方案及 `ui/` 归档并更新 `DESIGN.md` | `42aa336` |
| 2026-12-27 | 实现 `S0`：多设备契约（`supportsWireless`、`BindingSet`）与 `FileBindingStore` v2 存储及 v1 迁移 | `9dddf11` |
| 2026-12-27 | 实现并独立强审合入 `S1`：放开 Android 10+ 真机校验、适配 API 29 `ShellContext`、过滤型号控制符与桩单测 | `84e33ba` / `ab5f694` / `dc7256f` |
| 2026-12-27 | 实现并经 2 轮独立强审合入 `S2`：多设备单活 `Coordinator`、重绑通道合规校验与确定性测试屏障 | `5144518` / `3822a19` / `e0ed805` |
| 2026-12-27 | 实现并经 2 轮独立审阅合入 `S3`：菜单栏多设备下拉、USB 快捷提示条、Android 10 仅 USB 锁定与设置页管理 | `c8c0e58` / `480b9b1` / `c60967d` |
| 2026-12-27 | 完成阶段 4 完整打包与独立黑盒 QA：`TC1`/`TC2`/`TC3`/`TC5` 通过，`TC4` 因 Redmi 8A 未接 USB 阻塞 | 本地交付（未 push） |

## 落地结果与现状（截至 2026-12-27）

- **契约与存储**：`macos/Sources/BridgeCore/Contract.swift`（`Binding.supportsWireless`、`effectiveMode`、`BindingSet`、`Session.supportsWireless`）、`macos/Sources/BridgeCore/BindingStore.swift`（`FileBindingStore` v2 `device.json` 与 v1 自动迁移、同意令牌撤销不变量）。
- **通用 Android 兼容**：`macos/Android/ShellContext.java`（`prepareSharedMemory()` 容忍 API 29–35 缺失 `ApplicationSharedMemory`）、`macos/Android/tests/FrameCodecTest.java`、`macos/Sources/BridgeCore/AgentDeployment.swift`（真机 `sdk >= 29`、`supportsWireless = sdk >= 30`、无线路径校验 `sdk >= 30` + `verifyTLS`、`sanitizeLabel` 过滤控制符/bidi 并限长 64）、`macos/Sources/BridgeCore/WirelessLink.swift`。
- **多设备单活状态机**：`macos/Sources/BridgeCore/Coordinator.swift`（`bindings`、`activeDeviceID`、`addingDevice`、`switchDevice(to:)`、`beginAddingDevice(via:)`、`beginBindingUSB(_:)`、`cancelAddingDevice()`、`forget(deviceID:)`、`nextDeviceAfterForgetting(_:)`、`refreshUSBDevices()` 及 `beginReading()` 通道合规校验）。
- **macOS 菜单栏 UI 与文档**：`macos/Sources/DropBridgeMac/MenuModel.swift`、`DevicePanel.swift`、`USBConnection.swift`、`ConnectionSettings.swift`、`ConnectionSteps.swift`、`ConnectionView.swift`、`PanelStatus.swift`、`MenuController.swift`、`DESIGN.md`、`macos/README.md`。
- **测试套件**：`macos/Tests/BridgeTests/Fixtures.swift`、`CoordinatorTests.swift`、`ChannelSwitchTests.swift`、`WirelessTests.swift`、`MenuTests.swift`、`USBMenuTests.swift`。

## 验收与证据摘要

- **`TC1`（通过 · `QA-Q1 Codex gpt-6.1-terra`）**：`swift test --package-path macos`（136/136 通过）、`bash macos/scripts/test-agent.sh`（`FrameCodecTest` 431 项通过，DEX SHA-256 `4f47224fec5dc7a56b785254dabe829ecf3c22dd9ddde26512492f746245a02b`）、`cargo test --locked --manifest-path macos/QuickShare/Cargo.toml --workspace --target aarch64-apple-darwin`（22/22 通过），全部退出码 `0`。
- **`TC2`（通过 · `QA-Q1 Codex gpt-6.1-terra`）**：`bash macos/scripts/package.sh` 与 `codesign --verify --deep --strict --verbose=2 output/macos/DropBridge.app` 退出码 `0`，包内 `ClipboardAgent.jar` 摘要匹配。
- **`TC3`（通过 · `QA-Q2 Codex gpt-6.1-terra`，Attempt 2）**：基于实机打包应用完成深/浅色 324 pt 渲染、三设备下拉与重名尾号区分、Android 10 `仅 USB` 锁定（菜单及设置分段控件）与忘记非当前设备验证，并留存裁剪截图与 `recording.mp4`。
- **`TC5`（通过 · `QA-Q2 Codex gpt-6.1-terra`，Attempt 2）**：在实机 USB `Pixel 6`（`19021FDF6000FX`）在线且 `Redmi 8A` 为当前设备时，验证不静默切换、点击「切换」即时连上 Pixel 6 且界面保持 `等待复制新文本`、忘记当前 Pixel 6 后自动回退 `Redmi 8A`（维持 `同步已关闭`）并立即刷新显示 `发现新 USB 设备 Pixel 6` + `绑定…`，留存裁剪截图与 `recording.mp4`。
- **`TC4`（阻塞 · 环境）**：验收期间 `adb devices -l` 仅检测到 `Pixel 6`（`19021FDF6000FX`），未检测到目标真机 `Redmi 8A`（`21e728130807`），待插回真机后复测。

## 与原计划的偏差

- **通道合规校验收口至 `beginReading()`**：原方案计划在 `confirm()` 校验重绑通道合规，`S2` 实现中统一收口至 `beginReading()` 并与 `setConnectionMode` 共用判断，覆盖确认、重连与解锁全入口。
- **Android 10 设置分段控件**：因 macOS SwiftUI `Picker(.segmented)` 无法可靠单独禁用个别分段，`S3` 为 `!supportsWireless` 设备新增视觉与原生一致的 `LockedUSBModePicker`，Android 11+ 仍沿用原生 `Picker(.segmented)`。
- **设备型号清理**：`S1` 审阅后补充 `AdbTarget.sanitizeLabel` 过滤控制字符/bidi 字符并限长 64 字符，同时在 `FrameCodecTest` 增加宿主 JVM 下 `ShellContext.prepareSharedMemory()` 缺失类容错测试。

## 遗留问题

- **`TC4` 待补验**：物理真机 **Xiaomi Redmi 8A**（Android 10 / MIUI 12.5，`21e728130807`）当前未接入 USB；MIUI 12.5 下 `ClipboardManager.setPrimaryClip` + `readIfLabeled` 的实机剪贴板往返写入尚未实测（前置只读 Spike 已验证初始化、`unlocked()` 与 `READ_CLIPBOARD_IN_BACKGROUND` 权限）。插回真机后即可执行 `TC4` 复测并将 `000-plan.md` 标记为 `已实现`。
- **细节核验限制**：`TC3` 中忘记页「取消」默认焦点与 `TC5` 手机侧未补发旧文本已由单元测试与 UI 状态覆证，未在桌面端做实时键盘 Return 触发和手机侧剪贴板直接读取验证；`macos/Sources/DropBridgeMac/DevicePanel.swift` 使用了 `NSMenuItem` 副标题样式，在 macOS 14.0–14.3 上的视觉呈现未实机核验（当前测试机为新版 macOS）。

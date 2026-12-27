# DropBridge for Mac

面向 Apple Silicon Mac（macOS 14 起）。菜单栏里有两个独立的入口。快速分享用于和附近的 Android 设备收发文件。剪贴板同步支持运行 Android 10（API 29）及以上的真机（暂不支持模拟器），通过 USB 数据线或可信 Wi-Fi 将 Mac 新复制的单项纯文本发送到当前选中的手机，粘贴由你在手机上完成。两者都不要求安装 DropBridge APK。当前没有反向自动同步或剪贴板历史。

## 快速分享（Quick Share）

1. 让 Mac 和 Android 设备连接到同一可信局域网。在 Mac 菜单栏点 DropBridge 图标，选择「快速分享」，打开「通过 Quick Share 收发文件」。允许应用访问本地网络和下载目录。这个功能不依赖无线调试或剪贴板配对。
2. **手机发给 Mac**。在 Android 的系统分享菜单中选择「快速分享」，选择这台 Mac。在 Mac 上核对发送设备、四位验证码、文件清单和大小。两端代码相同时点「接收」。60 秒未确认会拒绝请求。弹窗被遮挡时也可以在菜单中处理。
3. **Mac 发给手机**。让手机进入 Quick Share 接收界面并允许附近设备发现。在 Mac 的「快速分享」列表中选择设备，可一次选择 1 到 100 个文件。核对两端的验证码后在手机上确认。传输时可取消。
4. 接收的文件保存在 `~/Downloads/DropBridge/`。重名会自动改名，取消或断线会清理未完成的文件，已完整保存的文件保留。收到文本或链接需确认后手动复制，应用不会打开链接或把复制结果自动转发给配对手机。

本机默认不对附近设备可见。开启后其他设备可以看到本机名称。关闭开关或退出应用会停止发现和接收，下次启动仍为关闭。一次处理一笔传输。仅使用 IPv4 局域网和 Bonjour 发现，未启用蓝牙或 Wi-Fi 直连。若设备列表为空，请检查本地网络权限、对方的接收界面和可见范围，以及路由器是否隔离客户端或阻止组播。部分手机的系统实现可能不支持这种局域网发现方式。

## 本机构建

在仓库根目录运行。需要已有的 Swift 6 与 macOS SDK、Rust 与 Cargo（Apple Silicon 目标）、protoc、JDK 17 或更高版本、Android SDK Platform 36 和 Build Tools 36.0.0。首次构建时 Cargo 会下载锁定的依赖。脚本不安装开发工具，也不连接手机。

```sh
set -eu
swift test --package-path macos
cargo test --locked --manifest-path macos/QuickShare/Cargo.toml --workspace --target aarch64-apple-darwin
bash macos/scripts/test-agent.sh
bash macos/scripts/package.sh
codesign --verify --deep --strict --verbose=2 output/macos/DropBridge.app
```

- `test-agent.sh` 在临时目录编译正式助手，用主机 JVM 和模拟设备验证协议、锁屏、心跳和写入确认，并检查 SDK 桩环境中的初始化失败输出。它不操作系统剪贴板，不能验证手机的系统服务。
- `package.sh` 构建 Swift Release、Quick Share 助手和 Android DEX，用仓库的 `resources/icon.png` 生成图标，检查入口与摘要并进行本机临时签名。成功后替换 `output/macos/DropBridge.app`。此包仅供本机验证，未经发布签名或公证。
- [Quick Share 助手](QuickShare/README.md)独立运行。包内的 `Contents/Helpers/DropBridgeQuickShare` 单独签名，`Contents/Resources/` 中附有助手的 GPL 许可和源码归档。
- 只构建剪贴板助手可用 `bash macos/scripts/build-agent.sh`，产物位于 `output/macos/agent/`。打包时会从源码重新构建。应用读取 `Contents/Resources/ClipboardAgent.jar` 和同目录的 `ClipboardAgent.jar.sha256`，摘要为单行 64 位小写十六进制，末尾有一个 LF。直接运行 SwiftPM 裸可执行文件缺少这些资源。

工具路径可按本机环境覆盖。

| 环境变量 | 默认值或查找顺序 |
| --- | --- |
| `JAVA_HOME` | 已设置的路径 → Android Studio 自带的 `/Applications/Android Studio.app/Contents/jbr/Contents/Home` → 系统 `java_home -v '17+'` |
| `ANDROID_HOME` | 已设置的路径 → `ANDROID_SDK_ROOT` → `~/Library/Android/sdk` |
| `ANDROID_PLATFORM` | `android-36`，对应 SDK 的 `platforms/` 子目录 |
| `ANDROID_BUILD_TOOLS` | `36.0.0`，对应 SDK 的 `build-tools/` 子目录，包含 `d8` 和 `dexdump` |

## 剪贴板同步的连接与暂停

1. 打开 `output/macos/DropBridge.app`，从菜单栏进入连接流程。运行时需要 Android Platform Tools，找不到时可选择已安装的 `adb`。
2. 选择一种调试方式连接。
   - **USB 调试**（Android 10 及以上）。在手机的「开发者选项」中打开「USB 调试」，用支持数据传输的线连接 Mac。解锁手机，核对并允许这台 Mac 调试。点「USB 调试 · 使用数据线」，核对设备名称及序列号尾号后选择手机。此通道无需 Wi-Fi、无线调试或配对码。
   - **无线调试**（Android 11 及以上，基于 TLS）。在同一可信 Wi-Fi 上打开手机的无线调试，允许 Mac 应用访问本地网络。通过 Bonjour 查找 `_adb-tls-connect._tcp`，也可输入手机显示的连接地址。初次配对时，在手机打开「使用配对码配对设备」，输入弹窗中的配对地址与六位码。配对端口与连接端口各自独立。Android 10 不支持 TLS 无线调试，仅使用 USB 通道。
3. 确认接收设备，选择「开启自动同步」或「仅记住设备，暂不开启」。开启后按系统提示允许剪贴板访问。等手机解锁，菜单显示「USB 已连接」或「Wi-Fi 已连接」后，再在 Mac 复制新文本。

悬停在菜单栏图标上可查看当前状态。点开后，顶部手机名称是下拉切换菜单，可切换已绑定设备或选择「绑定新设备…」。多台设备共用同一型号时，会自动附上序列号尾号（`· 尾号 XXXX`）区分。同一时刻只向当前选中的一台手机同步，切换会立即断开旧会话，不会补发切换前复制的文本。

插入其他 USB 手机时不会自动切换：已绑定的备用机会在首页提示「已接入 `<型号>`」并提供「切换」按钮；未绑定的新手机会提示「发现新 USB 设备 `<型号>`」并提供「绑定…」（未授权时为「去绑定…」）。绑定新设备时原会话暂挂，中途返回或按 Esc 会无损恢复原设备及其原有开关。

点手机状态行下方的连接方式菜单可更改偏好。Android 11 及以上设备可选「自动」「仅 USB」「仅 Wi-Fi」；Android 10 设备锁定「仅 USB」，其余两项置灰禁用并说明原因。例如，菜单显示「自动」、状态显示「USB 已连接」时，当前正通过数据线同步。从旧版单设备配置升级时，应用自动迁移已有设备记录并保留同步开关，连接方式默认为「自动」（Android 10 强制为「仅 USB」）。

首页的「剪贴板同步」开关可随时暂停或恢复当前设备的文本同步。下一行的「快速分享」独立控制文件收发。点右上角齿轮进入「连接设置」，可在「已绑定设备」列表中查看全部设备、点击非当前行切换、逐台发起「忘记…」（忘记非当前设备不中断当前同步，忘记当前设备会在确认页写明接替设备并保留其原有开关，删空后回到首次绑定页），也可查看「同步与隐私」、设置 `adb` 路径或退出 DropBridge。

- **自动**。优先使用已授权的 USB 连接。接入同一台手机时从无线切换到 USB，拔线后尝试通过无线调试重新连接。无线恢复需要手机已授权、无线调试已开启且可以在同一局域网发现。接入其他手机不会更改绑定。
- **仅 USB**。不搜索无线设备，拔线后停止同步，重新接入原手机后恢复。
- **仅 Wi-Fi**。只使用无线调试，插线不会切换。

连接方式和开关按设备保存，关闭同步后仍可改连接方式。连接恢复、解锁或切换通道后，只同步之后新复制的内容。看到「剪贴板同步」下方显示同步成功和时间后，即可在手机输入框长按粘贴。不必一直展开菜单。应用不会自行注册登录启动项。

同步会覆盖手机剪贴板。只接受非空的单项纯文本表示，保留空白与换行，UTF-8 最多 64 KiB。来源没有标记的密码和验证码也可能发送。手机助手按 [Android 的敏感预览规则](https://developer.android.com/develop/ui/views/touch-and-input/copy-paste) 设置标记，无法阻止其他获准应用读取内容。关闭同步时已在途的一条仍可能写入。调试授权范围较广，请只授权自己的 Mac。忘记设备不会撤销系统授权。如需撤销，可在手机开发者选项中撤销 USB 调试授权，或从无线调试的配对列表中移除这台 Mac。

## 常见情况

| 菜单提示或使用场景 | 处理方法 |
| --- | --- |
| 等待 USB 连接或授权 | 确认线缆可传数据，检查手机的 USB 调试开关。解锁手机并允许调试，必要时重新插拔。 |
| USB 设备不匹配 | 请核对设备或重新连接；若要绑定新设备，可使用首页设备下拉菜单或提示条里的「绑定…」。 |
| Android 10 无法选择无线调试 | Android 10 缺少 TLS 无线调试支持，DropBridge 不启用明文 `adb tcpip 5555`，请在 USB 模式下使用。 |
| Wi-Fi 找不到手机 | 检查两端是否在同一可信局域网，保持手机解锁。广播有延迟时可以重试，或在「输入地址」填写无线调试详情页当前的 IPv4 地址与连接端口。端口可能变化。 |
| Mac 未允许读取剪贴板 | 如需自动同步，在系统设置中将 DropBridge 的剪贴板访问设为「始终允许」，回到菜单重试并重新复制。 |
| 无法访问本地网络 | 在系统设置的「隐私与安全性 → 本地网络」中允许 DropBridge，再重试。 |
| 未能确认写入 | 先检查手机剪贴板，目标文本可能已经写入。恢复后如有需要请重新复制，应用不会自动重发。 |
| 临时停用、切换或忘记手机 | 关闭首页的「剪贴板同步」会保留设备。可通过首页设备菜单或「连接设置」切换设备，或在「连接设置 → 已绑定设备」中逐台「忘记…」。上述操作都不会清空手机剪贴板。 |

## 助手边界

USB 通道核对 Mac 上的物理 USB 接口与 ADB 设备列表，使用本机 5037 端口的 ADB 服务。检测到 USB 调试接口且服务未运行时会尝试启动，退出应用时保留服务。无线调试继续使用独立的 ADB 服务。两种通道共用设备序列号校验、非模拟器校验与 Android 10（API 29+）版本检查（无线路径额外要求 Android 11 / API 30+ 与 TLS），同一时刻只保持一个活跃同步会话。

Mac 核对目标和随包摘要后，通过已授权的调试连接运行只读临时 DEX。入口为无包名、无参数的 `ClipboardAgent`。标准输入输出按 [执行契约](../docs-ai/001-android-clipboard/000-plan.md#执行契约补充2026-12-23) 交换 ASCII 行。助手按秒和锁定状态变化上报状态，写入前复查屏幕与锁定状态，仅在本次随机标签和文本均匹配时确认成功。标准输入 EOF 或 `QUIT` 结束进程，远端临时目录由 Mac 端按登记记录清理。

`ShellContext.java` 依赖目标系统的内部接口，并在 Android 10 上安全跳过缺失的 `ApplicationSharedMemory`。其他初始化失败会返回 `ERROR INCOMPATIBLE`，不安装应用、不修改系统设置。构建使用 [D8](https://developer.android.com/tools/d8) 的 `--min-api 29`，支持 Android 10 及以上真机；不同厂商系统升级后仍建议重测启动、锁屏、写入、断开和清理。

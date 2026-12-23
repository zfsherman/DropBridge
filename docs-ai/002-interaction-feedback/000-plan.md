# 002 · 连接、同步与传输反馈

| 项目 | 内容 |
| --- | --- |
| 状态 | 规划中，先分析现有体验。以下为候选方案，未批准、未实施 |
| 基线 | 2026-12-23 · `main` · `e6e96c9` · Rust 应用 1.7.0 |
| 关联 | [Mac 首版场景](../001-android-clipboard/000-plan.md) · [Mac 设计规范](../../DESIGN.md) · [现有产品说明](../../README.md) |

## 取舍与目标

用户在手机上准备粘贴时，最想知道的是「刚才那条到了吗」。先让人分清当前连接、这次操作的结果和需要自己做的下一步。沿用现有 Mac → Pixel 6 的日常使用优先级。网页与 Windows / Linux 另有传文件、手动读写剪贴板和配置快捷指令的任务，分开评估。

建议保留 Mac 的设备方向图、按设备记住的单一开关、明确同意、安静同步和忘记设备前的二次确认。网页保留扫码直达、免安装传输和拖放。沿用各端已有视觉语言，优先解决反复操作、内容丢失和结果误判。

**边界**　本轮不改变业务代码和已批准的视觉规范。候选改动不增加剪贴板历史、断线补发、自动粘贴、机型支持、反向 Mac 同步或新传输协议。网页的手动操作与 Mac 的后台自动同步保持独立。

## Mac 菜单栏

| 优先级 | 场景与现状 | 建议与依据 |
| --- | --- | --- |
| P1 | **发送中断后再打开菜单**。在途写入超时后，断线页短暂显示未确认。首次计划 2 秒后重试，新端口还可能提前触发。开始重连就重置结果，恢复后与首次就绪画面完全相同 | 将「已重新连接到 Pixel 6」和「上次写入未确认，请先检查手机，如有需要再复制」分行。仅保存本次运行、同一设备的提示标志，直至下一次有效操作产生新结果或用户主动关闭、忘记或退出。禁止保留和重发正文。[状态重置](../../macos/Sources/BridgeCore/Coordinator.swift#L319) · [断线提示](../../macos/Sources/DropBridgeMac/ConnectionSteps.swift#L87) |
| P1 | **找手机时很像已经连上**。首屏称 Android，实际限 Pixel 6 / Android 17。候选统一标为 Android，部分无尾号，说明却要求核对名称，且已画出与连接成功相同的实线箭头 | 先说清兼容范围，再引导开启无线调试。保留「查找手机」，把旁路写成「首次授权？用配对码」「找不到？输入连接地址」。候选用虚线、地址和可用尾号，验证后显示型号，确认且可同步时才显示实线箭头。[发现](../../macos/Sources/BridgeCore/BonjourBrowser.swift#L53) · [机型检查](../../macos/Sources/BridgeCore/AgentDeployment.swift#L100) · [选择页](../../macos/Sources/DropBridgeMac/ConnectionSteps.swift#L30) |
| P2 | **重连时操作位置变化**。模拟未确认、连接中、恢复三个视图内容高度为 447、292、400 pt。重连中唯一的大按钮会停止重连并记住关闭 | 已绑定的面板共用一个布局。设备、结果、开关位置稳定，重试只替换状态和局部操作。在等待期显示「将自动重试」和「立即重试」，连接中给进度，始终通过原开关关闭。内容变长仍可换行和滚动。[进度页](../../macos/Sources/DropBridgeMac/ConnectionSteps.swift#L52) · [取消行为](../../macos/Sources/BridgeCore/Coordinator.swift#L142) |
| P2 | **日常结果不够突出**。「Wi-Fi 已连接」比最近一次写入更醒目。关闭时多处重复说明，设置里出现「连接方式  手机已锁定」 | 已绑定时缩小设备图，结果和时间紧跟设备名，连接用次级文字。绿色对勾留给已确认写入。关闭时保留「不会读取新内容，手机剪贴板保持原样」。把重启规则移到设置，行名改「当前状态」，无线调试单列或省略。菜单栏悬停可补充最近结果，始终不显示正文。[首页](../../macos/Sources/DropBridgeMac/ConnectionView.swift#L124) · [状态项](../../macos/Sources/DropBridgeMac/MenuController.swift#L80) · [设置](../../macos/Sources/DropBridgeMac/ConnectionSettings.swift#L18) |

首次配对时，保留现有的两个独立输入页。手动连接写「无线调试详情页的 IP 地址和端口」，配对写「配对弹窗中的地址和 6 位码」。[目前已有两段说明](../../macos/Sources/DropBridgeMac/ConnectionSettings.swift#L122)，建议把来源放进字段标题，让用户对着手机就能填。配对成功后的[重新查找](../../macos/Sources/BridgeCore/Coordinator.swift#L122)显示「授权成功，正在重新查找手机」，避免用户把再次搜索当成配对失败。保留配对码清空机制。

## 手机网页与 Windows / Linux

| 优先级 | 场景与现状 | 建议与依据 |
| --- | --- | --- |
| P1 | **桌面通知暴露正文**。开启通知时，收到的短文本会整段进入通知，长文本取前 47 个字符加省略号。通知函数还以 info 级别输出同一段消息，默认写入文件 | 通知只说「已收到文本，可以粘贴」，事件和日志都不携带正文。保留用户的通知和声音偏好。[生成摘要](../../src/server/routes_clipboard.rs#L60) · [通知调用](../../src/main.rs#L298) · [日志](../../src/notification.rs#L121) · [文件输出](../../src/main.rs#L183) |
| P1 | **网页读取覆盖草稿**。读回文本直接替换待发送内容。自动复制被拒仍只显示「已加载电脑剪贴板」。读取图片时旧草稿仍可发出 | 发送草稿与接收预览分开。维持可用时自动复制，成功才说「已复制到本机」。失败保留可选中文本并给「复制」及手动操作提示，图片只说「已载入图片」。禁用时按已有配置说明去哪里开启。[界面](../../assets/web/setup.html#L68) · [读回](../../assets/web/setup.js#L621) · [配置](../../src/server/routes_setup.rs#L366) |
| P1 | **上传进度和文件不对应**。发送 A 时仍能选 B，列表换成 B，A 成功后 B 消失。传输进度可先到 100%，服务端逐个保存，后续文件失败时整批重传可能出现同名副本 | 第一版发送中锁定选择和拖放，发送前可移除单项。显示「上传中 → 等待电脑确认 → 已接收」。失败保留清单，明确可能部分收件，提醒先核对下载目录。现有失败响应无法证明逐项结果，不自动重试整批。[前端](../../assets/web/setup.js#L299) · [逐个保存](../../src/server/routes_upload.rs#L178) |
| P1 | **临时断网变成待配对**。已保存凭据的验证遇到网络异常也会清除凭据。iPhone 首页的「已认证」只表示网页有凭据，无法说明快捷指令配置完成 | 分开「正在验证」「暂时连不上，重试」「已失效，重新扫码」。仅明确无效的设备凭据才清除，离线不放行请求。手动令牌先验证。首次配置提供「已安装，继续关联」，从快捷指令返回时保留用户所在步骤，不声称已安装或已配置。[网页](../../assets/web/setup.js#L177) · [验证结果](../../src/server/middleware.rs#L30) |
| P1 | **托盘重置影响超出名称**。「重新生成令牌」会直接撤销所有已配对设备，事后才提示 | 改为「重置令牌并撤销所有设备授权…」，确认前说明全部设备需要重新配对，默认取消。单次配对码兑换后原本会刷新，日常重新扫码无需重置授权。[菜单](../../src/tray.rs#L263) · [命令](../../src/main.rs#L449) · [影响](../../src/config.rs#L372) |
| P2 | **首屏过重**。中文网页已配对单地址样例宽 390 px，选择区起点 507 px，剪贴板输入框约 912 px。八种语言和重复版本号居前。主按钮白字对比度深色约 2.14∶1、浅色约 4.10∶1 | 首行保留目标电脑、网页配对状态、语言菜单。版本与网络地址收进「连接详情」。让「发文件、取文件、剪贴板」首屏可达，快捷指令设置独立保留。减少嵌套底色，浅色按钮用深蓝底白字，深色亮蓝底用深字。[结构](../../assets/web/setup.html#L10) · [配色](../../assets/web/setup.css#L1) · [按钮](../../assets/web/setup.css#L376) |
| P2 | **桌面共享容易被当成送达**。「发送文件到手机」只是加入共享列表，仍需手机点下载。网页刷新失败会静默保留空态或旧列表 | 桌面改「共享给手机…」，二维码旁保留数量，补「请在手机上点下载」和「停止共享」。说明停止共享不删源文件。网页分开未配对、无文件、刷新失败和已交给浏览器下载，避免承诺已保存。[桌面](../../src/main.rs#L404) · [共享语义](../../src/server/routes_share.rs#L164) · [网页](../../assets/web/setup.js#L483) |

另有两个边界情况。无二维码、无本地凭据打开网页时，隔离脚本复现了 [初始化](../../assets/web/setup.js#L255)早于[共享列表变量声明](../../assets/web/setup.js#L406)的异常。应在页面控件就绪后初始化，此证据不能推出整个页面无法使用。Linux 的[文件选择器](../../src/main.rs#L575)会在第一个工具非成功退出后尝试第二个，建议明确区分用户取消和工具缺失，取消即返回。未在 Linux 上实测。

## 设计方案与关键接口

- **原生面板**　沿用 [设计规范](../../DESIGN.md) 的 324 pt 基准、系统控件和现有颜色。保留 `LinkState`、`Delivery`、`Coordinator.retry()`、`setAutoSync(_ enabled: Bool)` 和 `MenuModel.confirm(autoSync: Bool)`。拟增只读展示标记 `Coordinator.hasUnconfirmedWrite: Bool`，与可重置的传输状态分离。用 `Activity.init(_:name:enabled:)` 的现有文字映射扩展展示。未确认时不作成功或失败推断，跳过和锁定分别给原因与恢复动作。
- **网页**　保持 `GET /api/v1/auth/verify`、`GET/POST /api/v1/clipboard`、`POST /api/v1/upload` 及共享下载接口不变。拟将 `verifyStoredToken(tok)` 的布尔结果细分为有效、明确无效和暂时无法验证。草稿只驻留当前页面。文件清单以发出时的批次为准，服务端成功响应的 `files` 用于显示实际文件名。
- **桌面**　在派发 `TrayCommand::RegenerateToken` 前确认，取消无副作用，保存失败不报成功。沿用 `TrayCommand::ShareFiles`、`ClearSharedFiles` 和现有二维码刷新机制。调整 `ServerEvent::ClipboardReceived` 与 `NotificationManager::notify_clipboard`，只向通知传递内容类型和语言。
- **操作反馈**　无需新增成功弹窗。按压约 120 ms，面板进入沿用 180 ms，立即可打断。日常结果、时间与重试状态原位更新，无位移动画。减少动态效果时只更新文字。保留 Esc 返回、键盘焦点和读屏提示，刷新不抢焦点。网页普通文字以 4.5∶1 为设计目标。

## 候选切片与验收

建议先处理 Mac 重连与桌面通知隐私，再优化网页数据保留和视觉层级。下表表示可实施的依赖关系，实施范围待讨论。共享译文集中在 S2，S3 在其基础上补齐网页文案。无中间检查点。

| 切片 | 波次 | 依赖 | 风险 | 修改文件与范围 | 定向自测 |
| --- | --- | --- | --- | --- | --- |
| S1 | W1 | 无 | 高，状态与隐私 | Mac 连接、开关与结果。相对 `macos/` 的 `Sources/BridgeCore/Coordinator.swift`、`Sources/DropBridgeMac/{MenuController,ConnectionSteps,ConnectionSettings,ConnectionView,PanelStyle,PanelStatus}.swift`、`Tests/BridgeTests/{CoordinatorTests,MenuTests}.swift` | `swift test --package-path macos --filter MenuTests` 和 `swift test --package-path macos --filter CoordinatorTests` |
| S2 | W1 | 无 | 高，隐私与撤销 | 桌面通知、共享指引、重置确认。相对 `src/` 的 `{main,tray,ui,notification,i18n}.rs`、`server/{mod,routes_clipboard}.rs` | `cargo test test_translations_coverage` 和 `cargo test test_device_token_issuance_validation_cap_and_revocation`，补通知脱敏与取消断言 |
| S3 | W2 | S2 | 高，认证与异步结果 | 网页导航、配对、剪贴板与文件操作。`assets/web/setup.{html,css,js}`、`src/server/routes_setup.rs`、`src/i18n.rs` | `node --check assets/web/setup.js` 和 `cargo test test_setup_page`，补离线、草稿与上传交错用例 |

### 冒烟与验收测试用例

| 用例 ID | 场景 | 所属端 | 关联切片 | 命令或入口 | 预期结果与证据形式 |
| --- | --- | --- | --- | --- | --- |
| TC1 | 发现到确认 | Desktop | S1 | 未绑定环境查找、配对、取消、再次确认 | 先见兼容说明，候选无已连接箭头。确认前读取次数为零，仅记住后重启仍关闭 [video] |
| TC2 | 写入未确认后重连 | Desktop | S1 | 模拟回执超时，关面板，恢复后再打开，重新复制 | 仍见上次未确认提示，开关位置稳定，旧内容发送次数不增加，新回执成功才替换结果 [video] |
| TC3 | 锁屏与解锁 | Android | S1 | 在独立 Pixel 6 锁屏前后复制不同样本，解锁后手动粘贴 | 锁屏期间不补发，解锁后新复制的文本可粘贴，菜单不泄露正文 [video] |
| TC4 | 通知、撤销与共享 | Desktop | S2 | Windows 与 Linux 各用隔离配置接收标记文本、取消重置、共享后停止 | 通知和新增日志均无标记文本，取消不影响原授权，停止共享后源文件仍在 [screenshot+video] |
| TC5 | 断网恢复与读写分离 | Web | S3 | 验证时断网再恢复，输入草稿，拒绝复制权限后读取电脑文本 | 断网不清凭据，未验证不放行。草稿保留，接收区可手动复制，设备凭据明确返回 401 后引导重配 [video] |
| TC6 | 上传与取件 | Web | S3 | 上传时另选或拖入文件，模拟后一个文件失败，刷新共享列表失败 | 已发批次不变，界面明确拒绝新选择，未确认不报成功，不自动重发，取件失败有重试 [video] |
| TC7 | 窄屏和快捷指令 | Web | S3 | 320、390 px 中文与长译文，明暗切换，iPhone 设置后返回 | 常用任务首屏可达，无横向溢出，文字对比度达标，网页授权与快捷指令进度各自明确 [screenshot+video] |

后续汇合时在独立环境运行 `swift test --package-path macos`、`bash macos/scripts/package.sh`。Windows / Linux 按 [现有构建流程](../../.github/workflows/release.yml) 分别运行 `cargo test --target <target>` 和 `cargo build --release --target <target>`，目标分别为 `x86_64-pc-windows-msvc`、`x86_64-unknown-linux-gnu`。启动对应应用按表验收。失败须非零退出，不用临时补丁、固定等待或跳过检查换取通过。

## 证据边界

本轮在当前源码上离屏渲染 Mac 视图，使用模拟连接、内存存储和模拟剪贴板。首次就绪和未确认后重连的两张图逐字节相同。现有菜单与协调器 25 项测试通过。网页取当前模板、中文资源和 CSS，用合成参数静态渲染，另用模拟请求和页面元素运行原脚本。Windows / Linux 按源码判断。以上均非本轮真机端到端验收。旧宣传截图显示 1.2.2，不作为 1.7.0 现状依据。

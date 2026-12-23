# 暂缓的网页备选方案

供 Windows 与 Linux 后续讨论。这里的切片和用例不参与 [Mac 首版](000-plan.md) 的排期与验收。

## 备选网页方案与其他产品方向

| 顺序 | 交付结果 | 范围与成本判断 |
| --- | --- | --- |
| 先做 | 安卓桌面直达、准确区分已复制与需手动复制，断网保留配对，通知和日志无正文 | 复用现有网页和接口，改动小。电脑必须在线，用户仍需在手机主动读取 |
| 接着做 | 电脑托盘「发送这段文字到…」选已配对手机，先发 A 再复制 B 仍能领 A | 中等改动。候选为每设备仅一条内存暂存，5 分钟失效，可撤回，覆盖前提示。未领取只能显示「待领取」。不推送、不落盘、不自动覆盖手机 |
| 高频使用再做 | 安卓下拉「取电脑内容」和系统分享「发到电脑」，操作结束回原应用 | 需安卓安装包、系统权限和多机型验证。按[安卓快捷设置规范](https://developer.android.com/develop/ui/views/quicksettings-tiles)锁屏先解锁。可先用 [HTTP Shortcuts](https://github.com/Waboodoo/HTTP-Shortcuts) 做[前台取回验证](https://http-shortcuts.rmy.ch/scripting#copy-to-the-clipboard)，不分发带凭据的模板 |
| 另行评估 | 手机未打开网页时接收电脑主动发送的提醒 | 需要配对设备权限、可信传输、后台存活与离线策略。先通知再点取，不默认同步所有复制内容 |

定向暂存前须区分设备。现有 `src/config.rs` 有 `DeviceToken.id` 和 `label`，但 `src/server/middleware.rs` 只判断令牌有效性，托盘支持全部重置。未来应由服务端解析身份、允许单独撤销，区分「读当前剪贴板」和「仅取发给我的条目」。即使新增定向暂存，原有读取权限也要独立说明，避免让人误以为电脑剪贴板已隔离。

## 原网页方案的设计与关键接口（暂缓）

只调整既有网页入口、反馈和桌面通知。复用现有控件及八种语言，不改页面视觉风格。iPhone 的快捷指令、URL、接口、默认标签页保持原样。定向暂存、HTTPS 部署、后台推送、新 APK、历史记录、文件传输优化均不在首期。

1. **直达与配对**。保留 `/setup#clipboard-text`，安卓已配对回访时将选定的剪贴板区域定位到可视范围，不自动 GET。首次配对不保存二维码里的临时参数。等 DOM 引用初始化完成后才执行 `bootstrapPairing()`。将 `verifyStoredToken(tok)` 的拟议返回值改为 `Promise<'valid' | 'invalid' | 'unavailable'>`，仅当前保存凭据明确收到 401 才清除，网络异常、429、5xx 保持存储、提示稍后重试，不显示已认证。配对码过期不等于已存凭据失效。旧请求不能清除新配对，手输令牌与扫码凭据分开处理。
2. **读与发分开**。拟增 `applyReceived(payload, requestId): Promise<void>` 和 `copyText(text): Promise<'copied' | 'manual'>`，为原生 JS 的契约描述。复用剪贴板区的状态行、文本框样式和图片预览，发送框只放用户草稿，取回文字用独立只读区域。上次结果在新请求、失去授权或页面离开时清除。请求互斥，忽略旧响应，草稿不入本地存储。
3. **以实际写入为准**。收到非空文本后尝试写入，成功才显示「已复制到手机」。功能不可用或写入被拒时保留完整可选中文本、提示「请长按全选复制」。图片只提示可预览，空值或错误不改手机剪贴板。读取不触发发送，发送只取草稿原文，禁止自动重发。保留文件上传、图片接口和 iOS 原有行为。
4. **隐私**。拟增 `ClipboardKind { Text, Image }`，以 `ServerEvent::ClipboardReceived { kind: ClipboardKind }` 替代含正文的摘要，`NotificationManager::notify_clipboard(kind: ClipboardKind, lang: Language)` 只显示类型。保留现有开关与提示音，不改写历史日志。新通知和日志禁止带剪贴板正文、令牌或图片数据。
5. **保持契约**。`GET /api/v1/clipboard` 继续返回 200 及 `status=success`、`type=text|image|empty`、`content`，图片保留宽高。文本 `POST` 仍接收 `{"type":"text","content":"…"}`，返回 200、类型和 UTF-8 字节数 `length`。未授权 401、同步关闭 403、限流 429 分别处理。首期不新增网络端点。

### 决策切片与检查点

下表只适用于原网页方案，不覆盖 Mac 到 Pixel 的免安装同步。S0 提供共享文案，S1 与 S2 可并行。共 3 片，合并后统一验收，无中间 C 节点。测试新增文件在执行期创建，当前不写业务代码。

| 切片 | 波次 | 依赖 | 风险 | 交付与文件清单 | 定向自测 |
| --- | --- | --- | --- | --- | --- |
| S0 | W1 | 无 | 低 | `src/i18n.rs`、`src/server/routes_setup.rs` 补齐独立文案、页面数据与多语言断言，兼容旧键 | `cargo test --locked test_translations_coverage` 和 `cargo test --locked server::routes_setup` |
| S1 | W2 | S0 | 高，鉴权与异步结果 | `assets/web/setup.html`、`assets/web/setup.js` 完成直达、配对与收发隔离，更新 `README.md`、`docs/translations/README.zh.md`，拟新增 `scripts/clipboard-web.test.cjs` 用内置测试验证 | `node --check assets/web/setup.js` 和 `node --test scripts/clipboard-web.test.cjs` |
| S2 | W2 | S0 | 高，隐私 | `src/server/mod.rs`、`src/server/routes_clipboard.rs`、`src/main.rs`、`src/notification.rs` 更新事件、通知、日志及现有测试对摘要的断言 | `cargo test --locked server::routes_clipboard` 和 `cargo test --locked notification::`，使用隔离的图形会话 |

### 冒烟与验收测试用例

| 用例 ID | 测试场景 | 所属端 | 关联切片 | 执行命令/入口 | 预期断言与证据形式 |
| --- | --- | --- | --- | --- | --- |
| TC1 | 首次配对与主屏回访 | Web / Android | S0、S1 | Chrome 扫码，保存无配对参数的地址，重开 | [video] 配对后无需再扫码，定位剪贴板，用户点击前无剪贴板请求，未配对打开无未捕获异常 |
| TC2 | 电脑 → 安卓 | Desktop / Android | S1 | 电脑复制中文、换行、表情、链接，安卓点读取后到便签粘贴 | [video] 逐字比对，若 HTTP 不可写，必须说明手动复制，长按复制后粘贴一致，拒绝和成功分支另用脚本断言 |
| TC3 | 手机回传与隐私 | Android / Desktop | S0、S1、S2 | 输入虚构标记，发到电脑，桌面粘贴，检查当次通知与增量日志 | [video] [cmd] 粘贴正文正确，通知和日志无正文或前缀，关闭通知仍能写入 |
| TC4 | 配对异常 | Web / API | S1 | `node --test scripts/clipboard-web.test.cjs`，覆盖 401、403、429、503、断网及旧响应 | [cmd] 只有当前凭据被判无效才清除。断网恢复后可再取，不重放 POST |
| TC5 | 草稿和过期结果 | Web / Android | S1 | 先写草稿，再依次读文本、图片、空值、失败，最后发送 | [video] 旧结果清除，草稿保留，最终只发草稿。图片预览不报已复制 |
| TC6 | 协议与 iPhone 回归 | API / iOS | S0、S2 | `cargo test --locked server::`，原快捷指令收发同一段测试文本 | [cmd] [video] GET、POST 精确匹配上方契约，原快捷指令无需重装、无需改 URL，双向粘贴一致 |

在与 `.github/workflows/release.yml` 相符的 Windows x64 或 Linux x64 图形测试环境中，按顺序执行 `node --test scripts/clipboard-web.test.cjs`、`cargo test --locked`、`cargo clippy --locked --all-targets -- -D warnings`、`cargo build --release --locked`，再运行生成的桌面程序完成 TC1–TC6。切片定向测试与汇合命令均应退出 0，失败必须非零退出。禁止临时补丁、固定等待或绕过检查。以上为未来验收标准，原网页方案没有构建或真机验收。

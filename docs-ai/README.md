# docs-ai — 产品与架构设计档案

记录值得保留的方案、取舍和实施结果。规划中的方案不代表已经上线或获得实施授权。

## 目录结构

- `NNN-<slug>/000-plan.md` 保存实施前的设计、范围与验收标准。
- `NNN-<slug>/001-action.md` 在实施完成后记录结果与偏差。
- `NNN-<slug>/002-<topic>.md` 及后续编号记录增补。无编号的操作手册和协议文档随产品演进更新。

## 活文档索引

暂无。

## 条目索引

| 编号 | 条目 | 日期 | 摘要 |
| --- | --- | --- | --- |
| 001 | [电脑与 Android 剪贴板互传](001-android-clipboard/000-plan.md) | 2026-12-23 | 已本地交付。Mac 菜单栏向 Pixel 6 无线同步新文本，按设备记住开关。拔线集成与正式应用均已验证，部分验收待补。[实施记录](001-android-clipboard/001-action.md) · [使用说明](../macos/README.md) · [设计规范](../DESIGN.md) · [网页备选](001-android-clipboard/web-alternative.md) |
| 002 | [连接、同步与传输反馈](002-interaction-feedback/000-plan.md) | 2026-12-23 | 规划中。现有界面分析与候选优化，覆盖 Mac 菜单栏、手机网页和 Windows / Linux 桌面端。范围待讨论。 |
| 003 | [Mac 菜单栏设备视图](003-mac-device-panel/000-plan.md) | 2026-12-23 | B 版已在本机安装验证。设备状态与连接方式集中显示，剪贴板同步和快速分享共用两行操作区。[实施记录](003-mac-device-panel/001-action.md) · [交互稿](003-mac-device-panel/ui/index.html) · [深色](003-mac-device-panel/ui/b-dark.png) · [浅色](003-mac-device-panel/ui/b-light.png) |
| 004 | [Mac 多设备单活绑定与通用 Android 兼容](004-multi-device-android-compat/000-plan.md) | 2026-12-27 | 已实现并完成 5/5 验收（含真机 Redmi 8A Android 10 / MIUI 12.5 剪贴板往返同步）。Mac 菜单栏剪贴板同步支持多设备列表与单活显式切换，放开 Android 10（API 29）起通用真机兼容。[行动日志](004-multi-device-android-compat/001-action.md) · [交互稿](004-multi-device-android-compat/ui/index.html) · [深色](004-multi-device-android-compat/ui/default-dark.png) · [浅色](004-multi-device-android-compat/ui/default-light.png) · [设置](004-multi-device-android-compat/ui/settings.png) |

# DropBridgeQuickShare

这是 Mac 版 DropBridge 的独立快速分享助手。仅在用户开启快速分享后运行，通过局域网 IPv4、mDNS 和 TCP 与兼容的设备传输。没有启用实验性蓝牙功能。用户退出或关闭开关后，助手撤销广播并退出。

## 构建与验证

需要 Rust、Cargo、protoc 和 Xcode 命令行工具。在本目录运行下列命令。Apple Silicon 的 Rust 目标为 `aarch64-apple-darwin`。

```sh
cargo build --locked --release --target aarch64-apple-darwin --bin DropBridgeQuickShare
cargo test --locked --workspace --target aarch64-apple-darwin
```

运行时只传入一个绝对路径作为保存目录。主程序通过标准输入输出交换按行分隔的 JSON，标准输入关闭会终止服务。命令包括 `send`、`accept`、`reject`、`cancel`、`announce` 和 `quit`。发送命令使用当前发现列表中的设备 ID 和本地文件路径。确认、拒绝和取消命令必须带有匹配的传输 ID。收到的文本仅在用户确认且传输完成后交给主程序。不将消息内容写到日志。

## 来源及改动

DropBridge 于 2026-12-23 从此仓库的 `de9f819df44851a83d09639e3f49b83d44aee9f1` 恢复了 `crates/rqs_lib` 和 `crates/sys_metrics`。本副本将发现服务适配至 crates.io 的 mdns-sd，改用每次传输独立的确认 ID，增加超时、取消、收件校验、临时文件和同名文件保护以及回环测试。构建时保留本目录的源码与 Cargo.lock，排除本地构建缓存。

- 本目录中新增的助手代码和修改后的 rqs_lib 按 GPL-3.0-only 提供。rqs_lib 原作者为 martichou。许可全文见 [vendor/rqs_lib/LICENSE](vendor/rqs_lib/LICENSE)。
- sys_metrics 沿用 MIT 或 Apache-2.0 双许可。协议定义保留各文件原有的版权和许可声明。

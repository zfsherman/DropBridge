import BridgeCore
import SwiftUI

extension LinkState {
    var statusTitle: String {
        switch self {
        case .unbound: "连接 Android 手机"
        case .disabled: "自动同步已关闭"
        case .searching: "正在查找手机"
        case .connecting: "正在连接"
        case .confirming: "请确认接收设备"
        case .ready: "Wi-Fi 已连接"
        case .locked: "手机已锁定"
        case .interrupted: "连接已断开"
        case .asleep: "等待 Mac 唤醒"
        case .blocked: "同步需要处理"
        }
    }

    var statusSymbol: String {
        switch self {
        case .disabled, .asleep: "pause.circle"
        case .interrupted: "wifi.slash"
        case .blocked: "exclamationmark.triangle"
        case .locked: "lock"
        case .ready: "list.clipboard.fill"
        default: "list.clipboard"
        }
    }
}

struct Recovery {
    let title: String
    let explanation: String
    let symbol: String

    init(_ problem: Problem, clipboardDenied: Bool) {
        (title, explanation, symbol) = switch problem {
        case .missingADB:
            ("找不到 adb", "请选择已安装的 Android SDK 中的 platform-tools/adb，然后重试。", "terminal")
        case .missingAgent:
            ("缺少手机助手", "请使用包含 ClipboardAgent.jar 和校验文件的完整 DropBridge 应用包。", "shippingbox")
        case .incompatible:
            ("手机或助手不兼容", "请使用运行 Android 17 的 Pixel 6，并检查应用包中的助手版本与校验文件。", "iphone.slash")
        case .permission where clipboardDenied:
            ("Mac 未允许读取剪贴板", "请在「系统设置」中将 DropBridge 的剪贴板访问设为「始终允许」，重试后重新复制。", "lock")
        case .permission:
            ("无法访问本地网络", "请在「系统设置」的「隐私与安全性」中允许 DropBridge 访问本地网络。", "wifi.exclamationmark")
        case .authorization:
            ("需要调试授权", "请在手机上打开「无线调试」，使用配对码授权这台 Mac。", "lock")
        case .identity:
            ("接收设备不匹配", "请检查原手机的连接地址。更换接收设备前，请先在连接设置中忘记原设备。", "person.crop.circle.badge.exclamationmark")
        case .invalidAddress:
            ("地址不可用", "请使用同一局域网内的 IPv4 地址和端口。连接端口和配对端口各不相同。", "wifi.exclamationmark")
        case .pairing:
            ("配对失败或配对码已过期", "请重新打开手机上的配对弹窗，使用新的配对地址和 6 位码。", "lock")
        case .notFound:
            ("找不到手机", "检查两台设备是否在同一 Wi-Fi。打开手机的「无线调试」详情页，稍等片刻后再试。", "wifi.slash")
        case .network:
            ("无法连接手机", "请检查本地网络权限，确认两台设备在同一 Wi-Fi，并打开手机的无线调试。", "wifi.slash")
        case .timeout:
            ("连接超时", "请保持手机解锁，核对无线调试地址后重试。", "clock")
        case .write:
            ("未能确认写入", "请检查手机的连接状态，恢复后重新复制。", "exclamationmark.triangle")
        case .storage:
            ("无法读取或保存设备记录", "同步已停止。请检查 Mac 的存储空间和文件权限，或清除设备记录后重新连接。", "externaldrive")
        }
    }
}

struct Activity {
    let title: String
    let detail: String
    let symbol: String
    let color: Color

    init(_ result: Delivery, name: String, enabled: Bool) {
        guard enabled else {
            (title, detail, symbol, color) = ("同步已关闭", "不会读取新复制的文本。", "pause", .detail)
            return
        }
        (title, detail, symbol, color) = switch result {
        case .waiting:
            ("等待复制新文本", "只发送纯文本，不保留历史。", "clipboard", .detail)
        case .sending:
            ("正在同步", "等待手机确认写入。", "clock", .detail)
        case .sent(let time):
            ("已同步到 " + name, time.formatted(date: .omitted, time: .standard) + " · 可以在手机上粘贴了。",
             "checkmark.circle", .success)
        case .unknown:
            ("未能确认，请重新复制", "恢复连接后不会补发。", "questionmark.circle", .caution)
        case .skipped(let reason):
            ("未同步这次复制", Self.reason(reason), reason == .sensitive ? "lock" : "info.circle", .caution)
        }
    }

    private static func reason(_ reason: SkipReason) -> String {
        switch reason {
        case .sensitive: "检测到敏感或临时内容标记。"
        case .notText: "仅同步单项纯文本，跳过图片和文件。"
        case .empty: "剪贴板为空。"
        case .tooLarge: "文本超过 64 KiB，请分段复制。"
        }
    }
}

import BridgeCore
import SwiftUI

extension SyncChannel {
    var title: String { self == .usb ? "USB" : "Wi-Fi" }
    var symbol: String { self == .usb ? "cable.connector" : "wifi" }
}

extension ConnectionMode {
    var title: String {
        switch self {
        case .automatic: "自动"
        case .usb: "仅 USB"
        case .wifi: "仅 Wi-Fi"
        }
    }

    var hint: String {
        switch self {
        case .automatic: "优先 USB，拔线后尝试用 Wi-Fi 连接原手机。"
        case .usb: "只在数据线连接时同步，拔线后暂停。"
        case .wifi: "只使用无线调试，插入数据线也不会切换。"
        }
    }
}

extension MenuModel {
    var statusTitle: String {
        let channel = coordinator.channel
        let prefix = channel.map { $0.title + " · " } ?? ""
        switch coordinator.state {
        case .unbound: return "未绑定手机"
        case .disabled: return "自动同步已关闭"
        case .searching:
            if channel == .usb {
                if coordinator.usbProblem != nil { return "USB 检测失败" }
                if usbDiscovery == .mismatch { return "等待 USB 连接" }
                return usbDiscovery.title
            }
            return prefix + "正在查找手机"
        case .connecting: return prefix + (pairing ? "正在配对" : "正在连接")
        case .confirming: return prefix + "请确认接收设备"
        case .ready: return (channel?.title ?? "手机") + " 已连接"
        case .locked: return prefix + "手机已锁定"
        case .interrupted: return (channel?.title ?? "连接") + " 已断开"
        case .asleep: return "等待 Mac 唤醒"
        case .blocked(let problem):
            let title = Recovery(problem, clipboardDenied: clipboardDenied, channel: channel).title
            return channel == .usb && title.contains("USB") ? title : prefix + title
        }
    }

    var connectionModeHint: String {
        if coordinator.binding?.supportsWireless == false {
            return "Android 10 仅支持 USB 调试。"
        }
        return coordinator.connectionMode.hint
    }

    var menuBarTitle: String {
        if coordinator.addingDevice {
            return "DropBridge，正在绑定新设备" + (quickShare.ready ? "，快速分享已开启" : "")
        }
        return "DropBridge，" + statusTitle
            + (coordinator.binding != nil ? "，连接方式为" + coordinator.connectionMode.title : "")
            + (quickShare.ready ? "，快速分享已开启" : "")
    }
}

struct Recovery {
    let title: String
    let explanation: String
    let symbol: String

    init(_ problem: Problem, clipboardDenied: Bool, channel: SyncChannel? = nil) {
        (title, explanation, symbol) = switch problem {
        case .missingADB:
            ("找不到 adb", "请选择已安装的 Android SDK 中的 platform-tools/adb，然后重试。", "terminal")
        case .missingAgent:
            ("缺少手机助手", "请使用包含 ClipboardAgent.jar 和校验文件的完整 DropBridge 应用包。", "shippingbox")
        case .incompatible:
            ("手机或助手不兼容", "请使用运行 Android 10 及以上的 Android 真机（暂不支持模拟器），并检查应用包中的助手版本与校验文件。", "iphone.slash")
        case .permission where clipboardDenied:
            ("Mac 未允许读取剪贴板", "请在「系统设置」中将 DropBridge 的剪贴板访问设为「始终允许」，重试后重新复制。", "lock")
        case .permission where channel == .usb:
            ("无法访问 USB 设备", "请解锁设备，重新插拔数据线，并在 Mac 上允许配件连接。", "lock")
        case .authorization where channel == .usb:
            (USBDiscovery.unauthorized.title, USBDiscovery.unauthorized.detail, "lock")
        case .identity where channel == .usb:
            ("USB 设备不匹配", "请核对设备序列号并重新连接目标手机。如需切换或绑定其他设备，请打开右上角「连接设置」。", "iphone.slash")
        case .notFound where channel == .usb, .network where channel == .usb, .timeout where channel == .usb:
            ("USB 连接中断", "请使用支持数据传输的线缆重新连接手机，解锁并打开「USB 调试」。", "cable.connector")
        case .permission:
            ("无法访问本地网络", "请在「系统设置」的「隐私与安全性」中允许 DropBridge 访问本地网络。", "wifi.exclamationmark")
        case .authorization:
            ("需要调试授权", "请在手机上打开「无线调试」，使用配对码授权这台 Mac。", "lock")
        case .identity:
            ("接收设备不匹配", "请核对设备序列号并重新连接目标手机。如需切换或绑定其他设备，请打开右上角「连接设置」。", "person.crop.circle.badge.exclamationmark")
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

    init(_ result: Delivery, name: String, enabled: Bool) {
        guard enabled else {
            (title, detail) = ("同步已关闭", "已停止读取剪贴板")
            return
        }
        (title, detail) = switch result {
        case .waiting:
            ("仅同步 Mac 新复制的纯文本", "等待复制新文本")
        case .sending:
            ("等待手机确认写入", "正在同步…")
        case .sent(let time):
            ("已同步到 " + name, "已同步到手机 · " + time.formatted(date: .omitted, time: .shortened))
        case .unknown:
            ("恢复连接后不会补发", "写入未确认，请检查手机")
        case .skipped(let reason):
            ("未同步这次复制", Self.reason(reason))
        }
    }

    private static func reason(_ reason: SkipReason) -> String {
        switch reason {
        case .sensitive: "已跳过敏感或临时内容"
        case .notText: "仅同步单项纯文本"
        case .empty: "已跳过空文本"
        case .tooLarge: "超过 64 KiB，请分段复制"
        }
    }
}

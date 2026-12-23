import SwiftUI

struct QuickShareLink: View {
    let model: MenuModel

    private var status: String {
        let share = model.quickShare
        if let transfer = share.transfer { return transfer.status }
        if share.errorMessage != nil { return "需要处理" }
        if !share.enabled { return "未开启" }
        return share.ready ? "可被发现" : "正在启动…"
    }

    var body: some View {
        Button { model.open(.quickShare) } label: {
            HStack(spacing: 11) {
                FeatureIcon.share
                VStack(alignment: .leading, spacing: 3.5) {
                    Text("快速分享").font(.system(size: 13.5, weight: .medium)).foregroundStyle(Color.ink)
                    Text("与附近设备收发文件").font(.system(size: 12)).foregroundStyle(Color.detail)
                }
                Spacer(minLength: 0)
                HStack(spacing: 7) {
                    Text(status).font(.system(size: 12)).foregroundStyle(Color.detail)
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.secondaryIcon).accessibilityHidden(true)
                }
                .fixedSize()
            }
            .frame(minHeight: 61)
        }
        .buttonStyle(PanelActionStyle())
        .accessibilityLabel("快速分享")
        .accessibilityValue(status)
        .accessibilityHint("与附近设备收发文件")
    }
}

struct QuickSharePage: View {
    let model: QuickShareModel
    let icon: NSImage

    var body: some View {
        PanelBody {
            HStack {
                Text("通过 Quick Share 收发文件")
                    .font(.system(size: 15, weight: .semibold)).accessibilityHidden(true)
                Spacer()
                Toggle("通过 Quick Share 收发文件", isOn: Binding(get: { model.enabled }, set: model.setEnabled))
                    .labelsHidden().toggleStyle(.switch)
                    .tint(.blue)
                    .disabled(model.transfer?.isActive == true)
            }
            Explanation("开启后，同一局域网内的附近设备可以发现这台 Mac。每次接收前都会询问。")
            if let error = model.errorMessage, model.transfer == nil {
                Text(error).foregroundStyle(Color.failure).fixedSize(horizontal: false, vertical: true)
            }
            PanelRule()
            if let transfer = model.transfer {
                ShareDetails(model: model, transfer: transfer, icon: icon)
                    .id(transfer.id)
            } else if !model.enabled {
                Label("无需先配对手机或开启调试", systemImage: "checkmark.shield")
                    .foregroundStyle(Color.detail)
            } else if model.ready {
                peers
            } else if model.errorMessage == nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在启动快速分享…")
                }
            }
        }
    }

    @ViewBuilder private var peers: some View {
        Text("发送到附近设备").font(.system(size: 14, weight: .semibold))
        if model.peers.isEmpty {
            Explanation("正在查找设备。请让对方打开「快速分享」并进入接收界面。")
        } else {
            Explanation("先选择设备，再选择一个或多个文件。")
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(model.peers) { peer in
                        Button { model.chooseFiles(for: peer) } label: {
                            HStack {
                                Image(systemName: "iphone").accessibilityHidden(true)
                                Text(peer.name).lineLimit(1).truncationMode(.middle).help(peer.name)
                                Spacer()
                                Text("选择文件…").font(.system(size: 12)).foregroundStyle(Color.action).fixedSize()
                            }
                        }
                        .buttonStyle(PanelButton(.secondary))
                        .frame(height: 39)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: CGFloat(min(model.peers.count, 4)) * 45 - 6)
        }
    }
}

/// Shared presentation keeps an incoming request actionable in the menu even
/// when the floating panel is obscured.
struct QuickShareAlert: View {
    let model: QuickShareModel
    let icon: NSImage

    var body: some View {
        if let transfer = model.transfer, transfer.incoming {
            ShareDetails(model: model, transfer: transfer, icon: icon)
                .id(transfer.id)
                .font(.system(size: 13))
                .foregroundStyle(Color.ink)
                .tint(Color.action)
                .padding(16)
                .frame(width: 348)
                .fixedSize(horizontal: false, vertical: true)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 19))
                .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(Color.rule, lineWidth: 1))
        }
    }
}

private extension QuickTransfer {
    var contentName: String {
        switch kind {
        case "text": "文本"
        case "url": "链接"
        default: "\(files.count) 个文件"
        }
    }

    var status: String {
        switch phase {
        case .offer: "等待接收"
        case .waiting: pin == nil ? "正在连接设备" : "等待对方接收"
        case .progress: incoming ? "正在接收" : "正在发送"
        case .finished: incoming ? "已接收" : "已发送"
        case .rejected: incoming ? "已拒绝接收" : "对方已拒绝"
        case .cancelled: "传输已取消"
        case .failed: incoming ? "接收失败" : "发送失败"
        }
    }

    var headline: String {
        switch phase {
        case .offer: kind == "files" ? "是否接收 \(contentName)？" : "是否接收\(contentName)？"
        case .progress, .finished: "\(status) \(contentName)"
        default: status
        }
    }
}

private struct ShareDetails: View {
    let model: QuickShareModel
    let transfer: QuickTransfer
    let icon: NSImage

    private func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            switch transfer.phase {
            case .offer, .waiting:
                if let pin = transfer.pin {
                    verification(pin)
                } else if transfer.incoming {
                    Text("没有收到验证码，请让对方重新发送。").foregroundStyle(Color.failure)
                }
                if transfer.kind == "files" {
                    fileList
                    if transfer.incoming {
                        PanelRule()
                        destination
                    }
                } else if transfer.incoming {
                    Explanation("接收后可手动复制，剪贴板不会自动更改。")
                }
            case .progress:
                progress
            case .finished:
                if transfer.incoming && transfer.kind == "files" {
                    fileList
                    destination
                }
            case .failed:
                if let message = transfer.message {
                    Text(message).foregroundStyle(Color.failure).fixedSize(horizontal: false, vertical: true)
                }
            case .rejected, .cancelled: EmptyView()
            }
            if let error = model.errorMessage {
                Text(error).foregroundStyle(Color.failure).fixedSize(horizontal: false, vertical: true)
            }
            actions
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        HStack(spacing: 11) {
            Image(nsImage: icon).resizable().frame(width: 39, height: 39)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: transfer.incoming ? "arrow.down" : "arrow.up")
                        .font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 17, height: 17).background(Color(rgb: 0x0369a1), in: Circle())
                        .offset(x: 2, y: 2)
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(transfer.headline).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                HStack(spacing: 4) {
                    Text(transfer.name).lineLimit(1).truncationMode(.middle).help(transfer.name)
                    Text("· 快速分享").fixedSize()
                    if transfer.kind == "files" && (transfer.incoming || transfer.total > 0) {
                        Text("· " + size(transfer.total)).fixedSize()
                    }
                }
                .font(.system(size: 12)).foregroundStyle(Color.detail)
            }
        }
    }

    private func verification(_ pin: String) -> some View {
        HStack {
            Label("核对对方设备上的代码", systemImage: "checkmark.shield")
                .foregroundStyle(Color.action).font(.system(size: 12))
            Spacer()
            Text(pin).font(.system(size: 20, weight: .semibold, design: .monospaced))
                .tracking(3).accessibilityLabel(pin.map(String.init).joined(separator: " "))
        }
        .padding(.horizontal, 11).frame(minHeight: 42)
        .background(Color.tone, in: RoundedRectangle(cornerRadius: 10))
    }

    private var fileList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(transfer.files.indices, id: \.self) { index in
                    let file = transfer.files[index]
                    HStack(spacing: 10) {
                        Image(systemName: "doc").font(.system(size: 17)).foregroundStyle(Color.action)
                            .frame(width: 22).accessibilityHidden(true)
                        Text(file).lineLimit(1).truncationMode(.middle).fontWeight(.medium).help(file)
                    }
                    .frame(height: 34)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: CGFloat(min(transfer.files.count, 4)) * 34)
    }

    private var destination: some View {
        Label(transfer.phase == .finished ? "已保存到「下载」中的 DropBridge" : "保存到「下载」中的 DropBridge", systemImage: "folder")
            .font(.system(size: 12)).foregroundStyle(Color.detail)
    }

    @ViewBuilder private var progress: some View {
        let fraction = transfer.total > 0 ? min(1, Double(transfer.done) / Double(transfer.total)) : nil
        ProgressView(value: fraction).progressViewStyle(.linear).accessibilityLabel(transfer.status)
        if let fraction {
            HStack {
                Text(size(transfer.done) + " / " + size(transfer.total))
                Spacer()
                Text("\(Int(fraction * 100))%")
            }
            .font(.system(size: 12)).monospacedDigit().foregroundStyle(Color.detail)
        }
    }

    // A request can expire or be replaced between mouse-down and mouse-up.
    private func forCurrentTransfer(_ action: @escaping @MainActor () -> Void) -> () -> Void {
        {
            guard model.transfer?.id == transfer.id, model.transfer?.phase == transfer.phase else { return }
            action()
        }
    }

    @ViewBuilder private var actions: some View {
        switch transfer.phase {
        case .offer:
            HStack(spacing: 9) {
                Button("拒绝", action: forCurrentTransfer(model.reject)).buttonStyle(PanelButton(.secondary))
                Button("接收", action: forCurrentTransfer(model.accept)).buttonStyle(PanelButton(.primary))
                    .disabled(transfer.pin == nil)
                    .opacity(transfer.pin == nil ? 0.5 : 1)
            }
        case .progress, .waiting:
            Button("取消传输", action: forCurrentTransfer(model.cancel)).buttonStyle(PanelButton(.secondary))
        case .finished where transfer.incoming:
            HStack(spacing: 9) {
                Button("关闭", action: forCurrentTransfer(model.dismiss)).buttonStyle(PanelButton(.secondary))
                if transfer.kind == "files" {
                    Button("打开收件夹", action: forCurrentTransfer(model.reveal)).buttonStyle(PanelButton(.primary))
                } else {
                    Button("复制" + transfer.contentName, action: forCurrentTransfer(model.copyReceivedText))
                        .buttonStyle(PanelButton(.primary))
                }
            }
        default:
            Button("完成", action: forCurrentTransfer(model.dismiss)).buttonStyle(PanelButton(.secondary))
        }
    }
}

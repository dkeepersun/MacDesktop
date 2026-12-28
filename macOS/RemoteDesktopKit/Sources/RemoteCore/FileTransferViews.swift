import AppKit
import SwiftUI

public struct FileTransferRows: View {
    private let presentation: TransferPresentation
    private let cancel: (UUID) -> Void

    public init(presentation: TransferPresentation, cancel: @escaping (UUID) -> Void) {
        self.presentation = presentation
        self.cancel = cancel
    }

    public var body: some View {
        ForEach(presentation.activeFiles) { progress in
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    let direction = progress.receiving ? "正在接收" : "正在发送"
                    let title = progress.fileName.isEmpty ? direction : "\(direction) \(progress.fileName)"
                    Text(title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(progress.fileName)
                    if progress.totalBytes > 0 {
                        ProgressView(value: Double(progress.transferredBytes), total: Double(progress.totalBytes))
                            .accessibilityLabel(Text(verbatim: title))
                            .accessibilityHidden(progress.fileName.isEmpty)
                    }
                    Text(progress.statusDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // A small icon, like the cancel buttons of Safari's downloads (DKS-545).
                Button { cancel(progress.id) } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("取消")
                .accessibilityLabel(progress.receiving ? "取消接收文件" : "取消发送文件")
            }
        }
    }
}

extension FileTransferProgress {
    /// The line under the file's name. Until the size is known it says so, not 「0 KB / 0 KB」 (DKS-545).
    var statusDetail: String {
        guard totalBytes > 0 else { return "正在准备…" }
        let sent = ByteCountFormatter.string(fromByteCount: Int64(transferredBytes), countStyle: .binary)
        let total = ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .binary)
        let remaining = remainingSeconds.map {
            Duration.seconds($0).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated,
                                                  maximumUnitCount: 2))
        }
        if let remaining { return "\(sent) / \(total) · 剩余约 \(remaining)" }
        return "\(sent) / \(total) · 正在估算剩余时间"
    }
}

@MainActor public enum FileTransferConfirmation {
    public static func ask(_ request: LargeFileConfirmation) async -> Bool {
        let prompt = Prompt()
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return false }
            return await withCheckedContinuation { prompt.show(request, completion: $0) }
        } onCancel: {
            Task { @MainActor in prompt.finish(false) }
        }
    }

    @MainActor private final class Prompt: NSObject, NSWindowDelegate {
        private var panel: NSPanel?
        private var completion: CheckedContinuation<Bool, Never>?

        func show(_ request: LargeFileConfirmation, completion: CheckedContinuation<Bool, Never>) {
            self.completion = completion
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 145),
                                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            panel.title = "文件传输"
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            panel.contentView = NSHostingView(rootView: LargeFileConfirmationView(
                request: request, cancel: { [weak self] in self?.finish(false) }, send: { [weak self] in self?.finish(true) }
            ))
            self.panel = panel
            panel.center()
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }

        func windowWillClose(_ notification: Notification) { finish(false, close: false) }

        func finish(_ confirmed: Bool, close: Bool = true) {
            guard let completion else { return }
            self.completion = nil
            panel?.delegate = nil
            if close { panel?.close() }
            panel = nil
            completion.resume(returning: confirmed)
        }
    }
}

/// What the panel asks before sending a large file. The UI snapshots render it off screen (DKS-516).
struct LargeFileConfirmationView: View {
    let request: LargeFileConfirmation
    let cancel: () -> Void
    let send: () -> Void

    var body: some View {
        let size = ByteCountFormatter.string(fromByteCount: Int64(request.byteCount), countStyle: .binary)
        let threshold = ByteCountFormatter.string(fromByteCount: Int64(request.thresholdBytes), countStyle: .binary)
        let detail = request.fileCount == 1
            ? "「\(request.fileName)」的大小为 \(size)。"
            : "有 \(request.fileCount) 个文件超过 \(threshold)，最大的文件「\(request.fileName)」为 \(size)。"
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "要发送超过 \(threshold) 的文件吗？").font(.headline)
            Text(verbatim: detail).lineLimit(3)
            HStack {
                Spacer()
                Button("取消", action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button("发送文件", action: send)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 400, alignment: .leading)
    }
}

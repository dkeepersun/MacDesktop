import Foundation
import Observation

@MainActor @Observable public final class TransferPresentation {
    public private(set) var notice: String?
    public private(set) var activeFiles: [FileTransferProgress] = []
    @ObservationIgnored private var dismissal: Task<Void, Never>?
    private let sleep: TransferSleep

    package init(sleep: @escaping TransferSleep) {
        self.sleep = sleep
    }

    deinit { dismissal?.cancel() }

    package func receive(_ event: ClipboardTransferEvent) {
        switch event {
        case .statusChanged(.enabled): break
        case .statusChanged(.unavailable): reset()
        case .statusChanged: clearNotice()
        case .clipboardTooLarge: show("剪贴板内容超过 20 MB，未同步")
        case .clipboardTooManyItems: show("剪贴板项目过多，未同步")
        case .failure(.invalidContent): show("剪贴板内容无效，未同步")
        case .failure(.clipboardWriteFailed): show("无法写入剪贴板")
        case .failure(.fileTransferFailed): show("文件传输失败")
        case .failure: break
        case let .file(event): receiveFileEvent(event)
        }
    }

    package func reset() {
        activeFiles.removeAll()
        clearNotice()
    }

    private func receiveFileEvent(_ event: FileTransferEvent) {
        switch event {
        case let .progress(progress):
            if let index = activeFiles.firstIndex(where: { $0.id == progress.id }) {
                activeFiles[index] = progress
            } else {
                activeFiles.append(progress)
            }
        case let .completed(id):
            activeFiles.removeAll { $0.id == id }
        case let .cancelled(id, savedTo):
            activeFiles.removeAll { $0.id == id }
            switch savedTo {
            case .local: show("文件已存到接收文件夹，剪贴板保留了较新的内容")
            case .remote: show("对方已将文件存到接收文件夹，剪贴板保留了较新的内容")
            case nil: break
            }
        case let .failed(id, reason):
            activeFiles.removeAll { $0.id == id }
            switch reason {
            case .invalidContent: show("文件传输内容无效")
            case .clipboardWriteFailed: show("无法写入剪贴板")
            case .sourceChanged: show("文件在传输过程中被修改，已取消")
            default: show("文件传输失败")
            }
        case let .skippedLinks(count):
            show("已跳过 \(count) 个符号链接")
        case .receivedDrop:
            break
        }
    }

    private func clearNotice() {
        dismissal?.cancel()
        dismissal = nil
        notice = nil
    }

    private func show(_ message: String) {
        dismissal?.cancel()
        notice = message
        dismissal = Task { [weak self, sleep] in
            do { try await sleep(.seconds(3)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.clearNotice()
        }
    }
}

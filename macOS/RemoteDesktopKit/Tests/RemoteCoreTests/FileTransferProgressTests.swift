import Foundation
@testable import RemoteCore
import Testing

// DKS-545: a transfer whose size is not known yet says it is getting ready, not 「Zero KB / Zero KB」.
@Test func aTransferOfUnknownSizeSaysItIsGettingReady() {
    func progress(sent: Int, total: Int, remaining: Int?) -> FileTransferProgress {
        FileTransferProgress(id: UUID(), receiving: false, fileName: "设计稿", transferredBytes: sent,
                             totalBytes: total, remainingSeconds: remaining)
    }
    #expect(progress(sent: 0, total: 0, remaining: nil).statusDetail == "正在准备…")
    #expect(progress(sent: 0, total: 0, remaining: 30).statusDetail == "正在准备…")

    let sent = ByteCountFormatter.string(fromByteCount: 1_024, countStyle: .binary)
    let total = ByteCountFormatter.string(fromByteCount: 4_096, countStyle: .binary)
    #expect(progress(sent: 1_024, total: 4_096, remaining: nil).statusDetail == "\(sent) / \(total) · 正在估算剩余时间")
    let zero = ByteCountFormatter.string(fromByteCount: 0, countStyle: .binary)
    #expect(progress(sent: 0, total: 4_096, remaining: 5).statusDetail.hasPrefix("\(zero) / \(total) · 剩余约 "))
}

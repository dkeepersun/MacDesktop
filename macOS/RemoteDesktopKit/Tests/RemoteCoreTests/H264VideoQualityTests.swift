import Foundation
@testable import RemoteCore
import Synchronization
import Testing

@Test func videoClarityIncludesTheTimeSpentWaitingForTheSameSessionToRecover() {
    let quality = H264VideoQuality()
    let start = ContinuousClock.now
    quality.connectionChanged(.connected, at: start)
    quality.submit(timestamp: 9_000, sample: .init(qp: 24, refinementAge: .zero),
                   captureAge: .milliseconds(40), at: start + .milliseconds(140))
    quality.decoded(timestamp: 9_000, at: start + .milliseconds(150))
    #expect(quality.snapshot?.clarityDuration == .milliseconds(150))

    let changed = start + .seconds(30)
    let restored = changed + .milliseconds(1_500)
    quality.connectionChanged(.disconnected, at: changed)
    quality.connectionChanged(.connected, at: restored)
    quality.submit(timestamp: 2_790_000, sample: .init(qp: 23, refinementAge: .seconds(1)),
                   captureAge: .milliseconds(600), at: restored + .milliseconds(100))
    quality.decoded(timestamp: 2_790_000, at: restored + .milliseconds(150))

    #expect(quality.snapshot?.qp == 23)
    #expect(quality.snapshot?.measuredFrom == changed)
    #expect(quality.snapshot?.clarityDuration == .milliseconds(1_650))
    #expect(quality.snapshot?.isClarityDurationEstimated == false)
}

@Test(arguments: [Duration.seconds(6), nil])
func videoClarityAccountsForAValidLongCaptureAgeAndLabelsMissingMapping(captureAge: Duration?) {
    let quality = H264VideoQuality()
    let start = ContinuousClock.now
    quality.connectionChanged(.connected, at: start)
    quality.submit(timestamp: 9_000, sample: .init(qp: 24, refinementAge: .zero),
                   captureAge: nil, at: start + .milliseconds(150))
    quality.decoded(timestamp: 9_000, at: start + .milliseconds(160))

    let changed = start + .seconds(30)
    let arrival = changed + .seconds(7)
    quality.submit(timestamp: 2_790_000, sample: .init(qp: 23, refinementAge: .seconds(1)),
                   captureAge: captureAge, at: arrival)
    quality.decoded(timestamp: 2_790_000, at: arrival + .milliseconds(50))

    #expect(quality.snapshot?.clarityDuration == captureAge.map { $0 + .milliseconds(1_050) } ?? .milliseconds(1_050))
    #expect(quality.snapshot?.isClarityDurationEstimated == (captureAge == nil))

    quality.submit(timestamp: 2_799_000, sample: .init(qp: 22, refinementAge: .milliseconds(1_100)),
                   captureAge: .seconds(6), at: arrival + .milliseconds(100))
    quality.decoded(timestamp: 2_799_000, at: arrival + .milliseconds(150))
    #expect(quality.snapshot?.clarityDuration == .milliseconds(7_050))
    #expect(quality.snapshot?.isClarityDurationEstimated == false)
}

@Test func videoClarityIgnoresUndecodedChangesAndLateCallbacksAtRTPWrapAndClose() {
    let quality = H264VideoQuality()
    let start = ContinuousClock.now
    quality.connectionChanged(.connected, at: start)
    quality.submit(timestamp: UInt32.max - 10, sample: .init(qp: 23, refinementAge: .zero),
                   captureAge: nil, at: start + .milliseconds(150))
    quality.decoded(timestamp: UInt32.max - 10, at: start + .milliseconds(160))
    let changed = start + .seconds(30)
    quality.submit(timestamp: 2_699_989, sample: .init(qp: 40, refinementAge: .zero),
                   captureAge: .zero, at: changed)
    #expect(quality.snapshot?.clarityDuration == .milliseconds(160))
    quality.submit(timestamp: 2_708_089, sample: .init(qp: 23, refinementAge: .milliseconds(90)),
                   captureAge: .milliseconds(10), at: changed + .milliseconds(100))
    quality.decoded(timestamp: 2_708_089, at: changed + .milliseconds(130))
    quality.decoded(timestamp: 2_699_989, at: changed + .milliseconds(150))
    #expect(quality.snapshot?.qp == 23)
    #expect(quality.snapshot?.clarityDuration == .milliseconds(130))

    quality.submit(timestamp: 2_716_189, sample: .init(qp: 22, refinementAge: .milliseconds(180)),
                   captureAge: .zero, at: changed + .milliseconds(180))
    quality.close()
    quality.connectionChanged(.connected, at: changed + .milliseconds(200))
    quality.decoded(timestamp: 2_716_189, at: changed + .milliseconds(210))
    #expect(quality.snapshot == nil)
}

@Test(arguments: [UInt32(0), UInt32.max, nil])
func h264CarriesQualityWithAndWithoutARefinementReceipt(id: UInt32?) throws {
    let picture = Data([0, 0, 1, 0x65, 0xff])
    let tagged = H264FrameQP.attaching(24, refinementAge: .milliseconds(600), receiptID: id, to: picture)
    let sample = try #require(H264FrameQP.read(from: tagged))
    #expect(sample.qp == 24)
    #expect(sample.refinementAge == .milliseconds(600))
    #expect(sample.receiptID == id)
    #expect(H264FrameQP.read(from: tagged.dropLast(picture.count + 1)) == nil)
    #expect(H264FrameQP.read(from: picture) == nil)
}

@Test func videoRefinementReceiptsRequireASuccessfulDecodeAndAreConsumedOnce() async throws {
    let quality = H264VideoQuality()
    let sender = VideoRefinementReceipts()
    let deliveryCount = Mutex(0)
    let delivered: @Sendable () -> Void = { deliveryCount.withLock { $0 += 1 } }
    #expect(sender.register(delivered) == nil)
    sender.setEnabled(true)
    let lost = try #require(sender.register(delivered))
    let reachedDecoder = try #require(sender.register(delivered))
    let rejected = try #require(sender.register(delivered))
    quality.connectionChanged(.connected)
    quality.submit(timestamp: 90, sample: .init(qp: 24, refinementAge: .zero, receiptID: rejected), captureAge: nil)
    quality.discard(timestamp: 90)
    quality.decoded(timestamp: 90)
    quality.submit(timestamp: 180, sample: .init(qp: 24, refinementAge: .zero, receiptID: reachedDecoder), captureAge: nil)
    quality.decoded(timestamp: 180)
    quality.close()

    var receipts = quality.refinementReceipts.stream.makeAsyncIterator()
    let id = try #require(await receipts.next())
    #expect(id == reachedDecoder)
    #expect(await receipts.next() == nil)
    sender.acknowledge(id)
    sender.acknowledge(id)
    sender.acknowledge(rejected &+ 1)
    sender.setEnabled(false)
    sender.acknowledge(lost)
    #expect(deliveryCount.withLock { $0 } == 1)
}

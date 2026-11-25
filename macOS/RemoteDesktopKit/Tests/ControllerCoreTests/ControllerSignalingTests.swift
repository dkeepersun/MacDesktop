import ControllerCore
import RemoteCore
import Testing

@Test func controllerRegistrationUsesControllerRole() {
    let message = ControllerSignaling.registration(name: "MacBook", installationID: "controller-1")
    #expect(message.payload == .registerController(name: "MacBook", installationID: "controller-1"))
}

@Test @MainActor func controllerRegistersRequestsHostAndAnswersOffer() async throws {
    let peer = AnswerPeer()
    var sent: [SignalingMessage] = []
    var hosts: [Device] = []
    let controller = ControllerSessionEngine(makePeer: { _, _ in peer }, send: { sent.append($0) },
                                             updateHosts: { hosts = $0 })
    try await controller.register(name: "MacBook", installationID: "install-1")
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    try await controller.receive(SignalingMessage(.deviceList([
        host,
        Device(role: .host, name: "Offline", installationID: "mini-2", online: false),
        Device(role: .controller, name: "MacBook", installationID: "install-1", online: true),
    ])))
    #expect(hosts == [host])
    #expect(try await controller.requestSession(with: host))
    try await controller.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    try await controller.receive(SignalingMessage(.offer(sessionID: "session-1", sdp: "remote-offer")))
    try await controller.receive(SignalingMessage(.offer(sessionID: "session-1", sdp: "remote-offer")))
    let otherHost = Device(role: .host, name: "Other", installationID: "mini-3", online: true)
    #expect(try await !controller.requestSession(with: otherHost))
    #expect(try await controller.requestSession(with: host))

    #expect(peer.steps == ["remote-offer", "answer"])
    #expect(sent == [
        SignalingMessage(.registerController(name: "MacBook", installationID: "install-1")),
        SignalingMessage(.sessionRequest(hostInstallationID: "mini-1")),
        SignalingMessage(.answer(sessionID: "session-1", sdp: "local-answer")),
    ])
}

@MainActor private final class AnswerPeer: SessionPeer {
    var steps: [String] = []
    let localCandidates = AsyncStream<ICECandidate> { $0.finish() }

    func addScreenTrack() throws -> any ScreenVideoSink { throw UnexpectedCall.addScreenTrack }
    func createDataChannel(label: String) throws { throw UnexpectedCall.createDataChannel }
    func makeOffer() async throws -> String { throw UnexpectedCall.makeOffer }
    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {
        #expect(type == .offer)
        steps.append(sdp)
    }

    func makeAnswer() async throws -> String {
        steps.append("answer")
        return "local-answer"
    }

    func addRemoteCandidate(_ candidate: ICECandidate) async throws {}
    func close() {}

    private enum UnexpectedCall: Error {
        case addScreenTrack, createDataChannel, makeOffer
    }
}

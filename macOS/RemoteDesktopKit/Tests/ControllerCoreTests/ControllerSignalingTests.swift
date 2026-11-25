import ControllerCore
import RemoteCore
import Testing

@Test func controllerRegistrationUsesControllerRole() {
    let message = ControllerSignaling.registration(name: "MacBook", installationID: "controller-1")
    #expect(message.payload == .registerController(name: "MacBook", installationID: "controller-1"))
}

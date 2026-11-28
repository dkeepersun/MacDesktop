import RemoteCore

public enum ControllerSignaling {
    public static func registration(
        name: String, installationID: String, accessKey: String? = nil,
        order: SignalingMessage.RegistrationOrder? = nil
    ) -> SignalingMessage {
        SignalingMessage(.registerController(
            name: name, installationID: installationID, accessKey: accessKey, registrationOrder: order
        ))
    }
}

import RemoteCore

public enum ControllerSignaling {
    public static func registration(name: String, installationID: String) -> SignalingMessage {
        SignalingMessage(.registerController(name: name, installationID: installationID))
    }
}

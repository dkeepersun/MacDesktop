import RemoteCore

public enum HostSignaling {
    public static func registration(name: String, installationID: String) -> SignalingMessage {
        SignalingMessage(.registerHost(name: name, installationID: installationID))
    }
}

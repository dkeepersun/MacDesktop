import RemoteCore

/// What the top of a host card shows (DKS-515): the host's latest screen thumbnail, or a placeholder with the
/// first letter of its name when it has none (not sent yet, or turned off on the host). A locked host shows the
/// lock instead of the screen it had before; an offline host shows its placeholder dimmed. A stale list shows
/// plain placeholders.
public enum HostCardPreview: Equatable, Sendable {
    case thumbnail(HostThumbnail)
    case placeholder(initial: String)
    case screenLocked
    case offline(initial: String)

    init(host: Device, thumbnail: HostThumbnail?, isStale: Bool) {
        let initial = host.name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "?"
        if isStale {
            self = .placeholder(initial: initial)
        } else if !host.online {
            self = .offline(initial: initial)
        } else if host.status.contains(.screenLocked) {
            self = .screenLocked
        } else if let thumbnail {
            self = .thumbnail(thumbnail)
        } else {
            self = .placeholder(initial: initial)
        }
    }
}

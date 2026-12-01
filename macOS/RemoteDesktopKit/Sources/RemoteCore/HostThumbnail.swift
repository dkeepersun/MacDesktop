import Foundation

/// A host's small JPEG of its main display, for the controllers' host cards (DKS-515). The host sends one about
/// once a minute while no session runs; the Go service passes it on to the controllers that see the host.
public struct HostThumbnail: Equatable, Sendable {
    public let jpeg: Data
    public let capturedAt: Date
    public let width: Int
    public let height: Int

    public init(jpeg: Data, capturedAt: Date, width: Int, height: Int) {
        self.jpeg = jpeg
        self.capturedAt = capturedAt
        self.width = width
        self.height = height
    }
}

/// What a host says about its thumbnail: a new one, or that it shows none (its user turned thumbnails off).
public enum HostThumbnailUpdate: Equatable, Sendable {
    case image(HostThumbnail)
    case cleared
}

/// What a host sends in `hostThumbnail`: a thumbnail update, and whether its user lets share code users see it
/// too (「也给分享码使用者看缩略图」; DKS-515 人工裁定). Without an update, only the setting changed. The Go service
/// takes a missing `showToShareCodeUsers` as off, so every `hostThumbnail` must carry it, including any added later:
/// one without it would take the thumbnail back from share code users.
public struct HostThumbnailReport: Equatable, Sendable {
    public let update: HostThumbnailUpdate?
    public let showToShareCodeUsers: Bool

    public init(_ update: HostThumbnailUpdate?, showToShareCodeUsers: Bool) {
        self.update = update
        self.showToShareCodeUsers = showToShareCodeUsers
    }
}

/// One host's thumbnail update, as a controller gets it in `hostThumbnails`.
public struct HostThumbnailNotice: Equatable, Sendable {
    public let hostInstallationID: String
    public let update: HostThumbnailUpdate

    public init(hostInstallationID: String, update: HostThumbnailUpdate) {
        self.hostInstallationID = hostInstallationID
        self.update = update
    }
}

extension HostThumbnailUpdate {
    private enum CodingKeys: String, CodingKey {
        case imageBase64, capturedAt, width, height, cleared
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        if try fields.decodeIfPresent(Bool.self, forKey: .cleared) == true {
            self = .cleared
            return
        }
        guard let jpeg = Data(base64Encoded: try fields.decode(String.self, forKey: .imageBase64)) else {
            throw DecodingError.dataCorruptedError(forKey: .imageBase64, in: fields, debugDescription: "not base64")
        }
        let text = try fields.decode(String.self, forKey: .capturedAt)
        guard let capturedAt = Self.date(text) else {
            throw DecodingError.dataCorruptedError(forKey: .capturedAt, in: fields, debugDescription: "not RFC 3339")
        }
        self = .image(HostThumbnail(
            jpeg: jpeg, capturedAt: capturedAt,
            width: try fields.decode(Int.self, forKey: .width), height: try fields.decode(Int.self, forKey: .height)
        ))
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .cleared:
            try fields.encode(true, forKey: .cleared)
        case let .image(thumbnail):
            try fields.encode(thumbnail.jpeg.base64EncodedString(), forKey: .imageBase64)
            // Whole seconds, as the Go service checks it: RFC 3339.
            try fields.encode(thumbnail.capturedAt.formatted(.iso8601), forKey: .capturedAt)
            try fields.encode(thumbnail.width, forKey: .width)
            try fields.encode(thumbnail.height, forKey: .height)
        }
    }

    private static func date(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601))
            ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}

extension HostThumbnailReport {
    private enum CodingKeys: String, CodingKey {
        case imageBase64, cleared, showToShareCodeUsers
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let cleared = try fields.decodeIfPresent(Bool.self, forKey: .cleared) ?? false
        update = cleared || fields.contains(.imageBase64) ? try HostThumbnailUpdate(from: decoder) : nil
        showToShareCodeUsers = try fields.decodeIfPresent(Bool.self, forKey: .showToShareCodeUsers) ?? false
    }

    func encode(to encoder: Encoder) throws {
        try update?.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(showToShareCodeUsers, forKey: .showToShareCodeUsers)
    }
}

extension HostThumbnailNotice: Codable {
    private enum CodingKeys: String, CodingKey {
        case hostInstallationID = "hostInstallationId"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        hostInstallationID = try fields.decode(String.self, forKey: .hostInstallationID)
        update = try HostThumbnailUpdate(from: decoder)
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(hostInstallationID, forKey: .hostInstallationID)
        try update.encode(to: encoder)
    }
}

/// Decodes a list of thumbnail notices, leaving out the ones it cannot read: thumbnails are only a hint.
struct LenientThumbnailNotices: Decodable {
    let notices: [HostThumbnailNotice]

    private struct Entry: Decodable {
        let notice: HostThumbnailNotice?
        init(from decoder: Decoder) throws { notice = try? HostThumbnailNotice(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        notices = try [Entry](from: decoder).compactMap(\.notice)
    }
}

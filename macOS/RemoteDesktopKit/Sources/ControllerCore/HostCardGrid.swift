import CoreGraphics
import RemoteCore

/// Where the main window puts its host cards (DKS-544): as many equal columns as fit the width, each at least
/// `minimumColumnWidth` and at most `maximumColumnWidth`, centred. Every card in a row is as tall as the tallest one
/// and starts at the row's top, so the rows line up.
public struct HostCardGrid: Equatable, Sendable {
    public static let minimumColumnWidth: CGFloat = 290
    /// A card wider than this only stretches its thumbnail; a short list stays together in the middle instead.
    public static let maximumColumnWidth: CGFloat = 400
    public static let spacing: CGFloat = 12

    public let columns: Int
    public let columnWidth: CGFloat
    /// Where the first column starts: the columns are centred in the width.
    public let leading: CGFloat

    /// No more columns than cards: one or two hosts sit in the middle of a wide window, not in its left corner.
    /// An unbounded width, as SwiftUI proposes to measure the largest size, puts every card in one row.
    public init(width: CGFloat, cardCount: Int) {
        let width = width.isFinite ? max(width, 0) : Self.width(columns: max(cardCount, 1),
                                                                 columnWidth: Self.maximumColumnWidth)
        let fitting = Int((width + Self.spacing) / (Self.minimumColumnWidth + Self.spacing))
        let columns = max(1, min(fitting, max(cardCount, 1)))
        let columnWidth = min(Self.maximumColumnWidth,
                              max(0, (width - Self.spacing * CGFloat(columns - 1)) / CGFloat(columns)))
        self.columns = columns
        self.columnWidth = columnWidth
        leading = max(0, (width - Self.width(columns: columns, columnWidth: columnWidth)) / 2)
    }

    /// The width the columns take, without the margins either side.
    public var contentWidth: CGFloat { Self.width(columns: columns, columnWidth: columnWidth) }

    /// The frame of each card, given how tall each one wants to be at `columnWidth`: the rows top to bottom,
    /// each card as tall as the tallest in its row.
    public func frames(heights: [CGFloat]) -> [CGRect] {
        var frames: [CGRect] = []
        var top: CGFloat = 0
        for rowStart in stride(from: 0, to: heights.count, by: columns) {
            let row = heights[rowStart..<min(rowStart + columns, heights.count)]
            let rowHeight = row.max() ?? 0
            for column in 0..<row.count {
                let x = leading + CGFloat(column) * (columnWidth + Self.spacing)
                frames.append(CGRect(x: x, y: top, width: columnWidth, height: rowHeight))
            }
            top += rowHeight + Self.spacing
        }
        return frames
    }

    /// How tall the whole grid is: the rows and the spacing between them.
    public func height(heights: [CGFloat]) -> CGFloat {
        frames(heights: heights).last?.maxY ?? 0
    }

    private static func width(columns: Int, columnWidth: CGFloat) -> CGFloat {
        CGFloat(columns) * columnWidth + CGFloat(columns - 1) * spacing
    }
}

/// The 「连接」 button of a host card (DKS-544).
public enum HostCardConnectButton: Equatable, Sendable {
    /// The prominent button: connecting works now.
    case enabled
    /// A plain, disabled button: the host is there, but connecting has to wait, for the Go service, an update or
    /// the session with another host.
    case disabled
    /// No button: the host is offline, and the card already says so.
    case hidden
}

extension ControllerSessionEngine {
    /// What the host's card offers to connect. A card kept from a lost connection keeps a disabled button even for
    /// a host that was offline then: whether it is offline now is unknown (DKS-543).
    public func connectButton(for host: Device) -> HostCardConnectButton {
        if !listedHostsAreStale, !host.online { return .hidden }
        let otherSession = state.active && sessionHostID != host.installationID
        guard case .connected = serverStatus, !listedHostsAreStale, state != .reconnecting, !otherSession,
              !removingSharedHostIDs.contains(host.installationID),
              !hostCardStatus(for: host).contains(where: \.blocksConnecting)
        else { return .disabled }
        return .enabled
    }
}

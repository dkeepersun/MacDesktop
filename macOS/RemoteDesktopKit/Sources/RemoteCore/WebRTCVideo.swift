import SwiftUI
@preconcurrency import WebRTC

@MainActor @Observable public final class WebRTCVideo {
    fileprivate var aspectRatio: CGFloat = 16.0 / 9.0
    @ObservationIgnored private var track: RTCVideoTrack?
    @ObservationIgnored private weak var renderer: RTCMTLNSVideoView?
    @ObservationIgnored private lazy var sizeObserver = VideoSizeObserver { [weak self] size in
        self?.aspectRatio = size.width / size.height
    }

    public init() {}

    func setTrack(_ track: RTCVideoTrack?) {
        if let renderer {
            self.track?.remove(renderer)
            track?.add(renderer)
        }
        self.track = track
    }

    fileprivate func attach(_ renderer: RTCMTLNSVideoView) {
        if let previous = self.renderer { detach(previous) }
        self.renderer = renderer
        renderer.delegate = sizeObserver
        track?.add(renderer)
    }

    fileprivate func detach(_ renderer: RTCMTLNSVideoView) {
        guard self.renderer === renderer else { return }
        track?.remove(renderer)
        renderer.delegate = nil
        self.renderer = nil
    }
}

@MainActor private final class VideoSizeObserver: NSObject, RTCVideoViewDelegate {
    private let sizeChanged: @MainActor (CGSize) -> Void

    init(sizeChanged: @escaping @MainActor (CGSize) -> Void) {
        self.sizeChanged = sizeChanged
    }

    nonisolated func videoView(_ videoView: any RTCVideoRenderer, didChangeVideoSize size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        Task { @MainActor in sizeChanged(size) }
    }
}

public struct WebRTCVideoView: View {
    private let video: WebRTCVideo

    private let cursor: NSCursor?
    private let pointerInside: (Bool) -> Void

    public init(video: WebRTCVideo, cursor: NSCursor? = nil, pointerInside: @escaping (Bool) -> Void = { _ in }) {
        self.cursor = cursor
        self.pointerInside = pointerInside
        self.video = video
    }

    public var body: some View {
        ZStack {
            Color.black
            Renderer(video: video, cursor: cursor)
                .aspectRatio(video.aspectRatio, contentMode: .fit)
                .onHover(perform: pointerInside)
                .onDisappear { pointerInside(false) }
        }
    }

    private struct Renderer: NSViewRepresentable {
        let video: WebRTCVideo
        let cursor: NSCursor?

        func makeCoordinator() -> WebRTCVideo { video }

        func makeNSView(context: Context) -> CursorRenderer {
            let renderer = CursorRenderer(frame: .zero)
            video.attach(renderer)
            return renderer
        }

        func updateNSView(_ nsView: CursorRenderer, context: Context) {
            guard nsView.videoCursor !== cursor else { return }
            nsView.videoCursor = cursor
            nsView.window?.invalidateCursorRects(for: nsView)
        }

        static func dismantleNSView(_ nsView: CursorRenderer, coordinator: WebRTCVideo) {
            coordinator.detach(nsView)
        }
    }
}

private final class CursorRenderer: RTCMTLNSVideoView {
    var videoCursor: NSCursor?

    override func resetCursorRects() {
        super.resetCursorRects()
        if let videoCursor { addCursorRect(visibleRect, cursor: videoCursor) }
    }
}

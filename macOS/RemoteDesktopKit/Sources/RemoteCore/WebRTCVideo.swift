import SwiftUI
@preconcurrency import WebRTC

@MainActor @Observable public final class WebRTCVideo {
    public private(set) var frameAspectRatio: CGFloat?
    public var aspectRatio: CGFloat { frameAspectRatio ?? 16.0 / 9.0 }
    @ObservationIgnored private var track: RTCVideoTrack?
    @ObservationIgnored private weak var renderer: RTCMTLNSVideoView?
    @ObservationIgnored private lazy var sizeObserver = VideoSizeObserver { [weak self] size in
        guard let self, track != nil else { return }
        frameAspectRatio = size.width / size.height
    }

    public init() {}

    func setTrack(_ track: RTCVideoTrack?) {
        guard self.track !== track else { return }
        frameAspectRatio = nil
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

    public init(video: WebRTCVideo) {
        self.video = video
    }

    public var body: some View {
        ZStack {
            Color.black
            Renderer(video: video)
                .aspectRatio(video.aspectRatio, contentMode: .fit)
        }
    }

    private struct Renderer: NSViewRepresentable {
        let video: WebRTCVideo

        func makeCoordinator() -> WebRTCVideo { video }

        func makeNSView(context: Context) -> RTCMTLNSVideoView {
            let renderer = RTCMTLNSVideoView(frame: .zero)
            video.attach(renderer)
            return renderer
        }

        func updateNSView(_ nsView: RTCMTLNSVideoView, context: Context) {}

        static func dismantleNSView(_ nsView: RTCMTLNSVideoView, coordinator: WebRTCVideo) {
            coordinator.detach(nsView)
        }
    }
}

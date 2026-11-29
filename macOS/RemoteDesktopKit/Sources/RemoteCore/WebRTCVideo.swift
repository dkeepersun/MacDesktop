import MetalKit
import SwiftUI
import Synchronization
@preconcurrency import WebRTC

@MainActor @Observable public final class WebRTCVideo {
    public private(set) var frameSize: CGSize? {
        didSet {
            let ready = frameSize != nil
            if ready != (oldValue != nil) { onPictureReadyChanged?(ready) }
        }
    }
    public var frameAspectRatio: CGFloat? { frameSize.map { $0.width / $0.height } }
    public var aspectRatio: CGFloat { frameAspectRatio ?? 16.0 / 9.0 }
    public var renderIntervalSeconds: Double? {
        // RTCMTLNSVideoView configures drawing on its embedded MetalKit view.
        guard frameAspectRatio != nil, let renderer, renderer.window != nil,
              let metalView = renderer.drawingView,
              metalView.device != nil, !metalView.isPaused, !metalView.enableSetNeedsDisplay,
              metalView.preferredFramesPerSecond > 0 else { return nil }
        return 1.0 / Double(metalView.preferredFramesPerSecond)
    }
    @ObservationIgnored public var onPictureReadyChanged: ((Bool) -> Void)?
    /// Stops drawing decoded frames while the session window is hidden. The picture size keeps updating.
    @ObservationIgnored public var pausesRendering = false {
        didSet {
            guard pausesRendering != oldValue, let renderer else { return }
            if pausesRendering { track?.remove(renderer) } else { track?.add(renderer) }
        }
    }
    @ObservationIgnored package nonisolated let stalls = VideoStallMonitor()
    @ObservationIgnored private var track: RTCVideoTrack?
    @ObservationIgnored private weak var renderer: SharedDisplayRenderer?
    @ObservationIgnored private var frameObserver: VideoFrameObserver?

    public init() {}

    func setTrack(_ track: RTCVideoTrack?) {
        guard self.track?.trackId != track?.trackId else { return }
        if let frameObserver { self.track?.remove(frameObserver) }
        if let renderer { self.track?.remove(renderer) }
        self.track = track
        frameSize = nil
        stalls.reset()
        frameObserver = track.map { track in
            let observer = VideoFrameObserver(stalls: stalls) { [weak self] observer, size in
                guard let self, frameObserver === observer else { return }
                frameSize = size
            }
            track.add(observer)
            return observer
        }
        if let renderer, !pausesRendering { track?.add(renderer) }
    }

    fileprivate func attach(_ renderer: SharedDisplayRenderer) {
        if let previous = self.renderer { detach(previous) }
        self.renderer = renderer
        if !pausesRendering { track?.add(renderer) }
    }

    fileprivate func detach(_ renderer: SharedDisplayRenderer) {
        guard self.renderer === renderer else { return }
        track?.remove(renderer)
        self.renderer = nil
    }
}

@MainActor package final class SharedDisplayRenderer: RTCMTLNSVideoView {
    package var drawingView: MTKView? { subviews.lazy.compactMap { $0 as? MTKView }.first }

    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
        center.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(updateRefreshRate(_:)),
                               name: NSWindow.didChangeScreenNotification, object: window)
            center.addObserver(self, selector: #selector(updateRefreshRate(_:)),
                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        updateRefreshRate(nil)
    }

    @objc private func updateRefreshRate(_ notification: Notification?) {
        let refreshRate = window?.screen?.maximumFramesPerSecond ?? 60
        drawingView?.preferredFramesPerSecond = refreshRate > 0 ? refreshRate : 60
    }
}

@MainActor private final class VideoFrameObserver: NSObject, RTCVideoRenderer {
    private let latestSize = Mutex<CGSize?>(nil)
    private let stalls: VideoStallMonitor
    private let sizeChanged: @MainActor (VideoFrameObserver, CGSize) -> Void

    init(stalls: VideoStallMonitor, sizeChanged: @escaping @MainActor (VideoFrameObserver, CGSize) -> Void) {
        self.stalls = stalls
        self.sizeChanged = sizeChanged
    }

    nonisolated func setSize(_ size: CGSize) {}

    nonisolated func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame, frame.width > 0, frame.height > 0 else { return }
        stalls.frame(rtpTimestamp: UInt32(bitPattern: frame.timeStamp), at: .now)
        let rotated = frame.rotation == ._90 || frame.rotation == ._270
        let size = CGSize(width: Int(rotated ? frame.height : frame.width),
                          height: Int(rotated ? frame.width : frame.height))
        latestSize.withLock { previous in
            guard previous != size else { return }
            previous = size
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                sizeChanged(self, size)
            }
        }
    }
}

public struct WebRTCVideoView: View {
    private let video: WebRTCVideo

    public init(video: WebRTCVideo) {
        self.video = video
    }

    public var body: some View {
        Renderer(video: video)
    }

    private struct Renderer: NSViewRepresentable {
        let video: WebRTCVideo

        func makeCoordinator() -> WebRTCVideo { video }

        func makeNSView(context: Context) -> SharedDisplayRenderer {
            let renderer = SharedDisplayRenderer(frame: .zero)
            video.attach(renderer)
            return renderer
        }

        func updateNSView(_ nsView: SharedDisplayRenderer, context: Context) {}

        static func dismantleNSView(_ nsView: SharedDisplayRenderer, coordinator: WebRTCVideo) {
            coordinator.detach(nsView)
        }
    }
}

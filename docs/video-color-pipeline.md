# 画面色彩链路

记录主机采集到控制端显示的每一段使用的像素格式、色彩范围和色彩空间，以及两端颜色对不上的地方。来源是 [DKS-275](https://linear.app/dksun/issue/DKS-275)。

核对基线：`main` 的 `c48db95`，stasel/WebRTC `158.0.0`。libwebrtc 源码对照 [`b2b37fe094`](https://webrtc.googlesource.com/src/+/b2b37fe094)（2026-11-28 的 main）。「探针」指一次性的 Swift 程序，直接链接仓库 `.build` 里的 `WebRTC.framework`，没有提交。它用 `RTCVideoEncoderH264` 编一帧已知色块，解析 SPS 的 VUI，再用 `RTCVideoDecoderH264` 解码，读出解码后的像素值和附件。这台机器没有屏幕录制权限，所以探针没有跑真实的 ScreenCaptureKit 采集。

DKS-268 正在改下面几个文件，行号可能会变。

## 修复后（DKS-275）

下面的「总表」到「建议改法」记录的是修复前的状态，留作对照。按建议改完后，各段如下：

| 段 | 现在 | 位置 | 测试 |
| --- | --- | --- | --- |
| 1. 采集 | `420v`，`colorSpaceName = sRGB`，`colorMatrix = ITU_R_709_2`，不再跟随主机显示器 | `ScreenCaptureKitDisplay.streamConfiguration` | `captureUsesSRGBWithTheBT709MatrixWhateverTheDisplay` |
| 2. 交给 WebRTC | 未改：同一个 `CVPixelBuffer` 原样交给 `RTCVideoSource`，`RTCVideoFrame` 仍不带色彩空间；颜色信息改由第 3 段写进码流 | `WebRTCSession`、`VideoEncoderLog` | 由第 3、4 段的测试覆盖 |
| 3. 编码 | 关键帧的 SPS 由 `H264ColorVUI` 重写：`video_signal_type_present_flag=1`；`video_full_range_flag` 沿用 VideoToolbox 写的值，没写时为 0（`420v`）；primaries 1（BT.709）、transfer 13（sRGB）、matrix 1（BT.709）。libwebrtc 的 `SpsVuiRewriter` 会原样保留这些值（据源码） | `ObservedH264Encoder` 的回调 | `hostEncoderDescribesVideoRangeCaptureAsBT709`、`rewriting…` |
| 4. 解码 | 附件来自码流：matrix 和 primaries 是 BT.709，transfer 是 sRGB | libwebrtc，未改 | `controllerDecodesTheHostStreamWithBT709Attachments`；走真实 RTP 环回的 `theColourDescriptionSurvivesTheRTPLoopback`（`420v` 和 `420f` 两种），确认 libwebrtc 两端的 `SpsVuiRewriter` 都保留颜色字段 |
| 5. 渲染 | 自己写的 `SharedDisplayRenderer`（`MTKView`）：直接用解码出的 NV12 缓冲（IOSurface 纹理，不再在 CPU 上转 I420），按缓冲的矩阵附件（709 或 601）和像素格式（full 或 video）换算，色度中心取 128/255。`CAMetalLayer` 色彩空间为 sRGB | `RemoteCore/SharedDisplayRenderer.swift` | `rendererDrawsDecodedBT709ColoursCorrectly`（Metal 离屏，8 个测试色在两种范围下误差都不超过 2）、`conversion…` |

取舍：主机接 Display P3 等广色域显示器时，超出 sRGB 的颜色会被裁到 sRGB（比如 P3 里最纯的红，在控制端显示成 sRGB 最纯的红）。远程桌面看的是界面和文字，两端一致比保留广色域更重要。控制端显示器即使支持广色域，按 sRGB 显示也是正确的。以后要支持广色域，需要采集用 P3，码流 primaries 写 12（P3-D65），控制端图层设成对应的色彩空间。

渲染只用双线性采样，没有 mipmap。会话窗口按「适应窗口」大幅缩小时，小字可能出现锯齿或闪烁，见人工清单。

发现 1（矩阵）、2（色彩空间）、3（VUI）都已解决。发现 4 中，原先着色器把色度中心当作 0.5 而造成的 ±1 误差，也一并消除了。真实采集（需要屏幕录制权限）和两端对比，仍按下面的「人工测试图」进行。

## 总表

| 段 | 像素格式 | 色彩范围 | primaries / transfer / matrix | 决定位置 | 依据 |
| --- | --- | --- | --- | --- | --- |
| 1. 采集 | `420v` | video（limited） | 色彩空间跟随主机显示器（没设 `colorSpaceName`）；matrix 由 SCK 默认决定（没设 `colorMatrix`） | [ScreenCaptureKitDisplay.swift:56-62](../macOS/RemoteDesktopKit/Sources/HostCore/ScreenCaptureKitDisplay.swift#L56-L62) | 源码 + SDK 头文件；SCK 实际附件未验证 |
| 2. 交给 WebRTC | 不变，同一个 `CVPixelBuffer` | 不变 | 不变，也不设 `RTCVideoFrame` 的色彩空间 | [WebRTCSession.swift:702-705](../macOS/RemoteDesktopKit/Sources/RemoteCore/WebRTCSession.swift#L702-L705)、[VideoEncoderLog.swift:68-78](../macOS/RemoteDesktopKit/Sources/RemoteCore/VideoEncoderLog.swift#L68-L78) | 源码 |
| 3. 编码 | 会话按首帧格式建（`420v`） | VUI 不写 `video_signal_type`，按 H.264 默认就是 limited | 全部未写（默认 2/2/2，unspecified） | libwebrtc `RTCVideoEncoderH264.mm`，不设任何色彩属性 | 探针 + 源码 + 二进制导入符号 |
| 4. 解码 | `420f` | full，VideoToolbox 做了 limited→full 的拉伸 | 附件 709 / 709 / 709，是 VideoToolbox 的假定，不来自码流 | libwebrtc `RTCVideoDecoderH264.mm:261` | 探针 |
| 5. 渲染 | 先在 CPU 上转成 I420，再上传三张 `R8Unorm` 纹理 | 当作 full | 着色器写死 BT.601 系数；`CAMetalLayer` 色彩空间是 sRGB；不读缓冲附件 | libwebrtc `RTCMTLNSVideoView.m:67`、`RTCMTLI420Renderer.mm:62-66`，本仓库 [WebRTCVideo.swift:60](../macOS/RemoteDesktopKit/Sources/RemoteCore/WebRTCVideo.swift#L60) | 探针 + 源码 + 二进制里的着色器字符串 |

## 各段

### 1. 采集：ScreenCaptureKit

- [ScreenCaptureKitDisplay.swift:60](../macOS/RemoteDesktopKit/Sources/HostCore/ScreenCaptureKitDisplay.swift#L60) 把 `pixelFormat` 设为 `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`（`420v`）。`colorSpaceName`、`colorMatrix` 和 `captureDynamicRange` 都没有设。探针读到 `SCStreamConfiguration()` 这三项的默认值分别是空字符串、空字符串和 SDR。
- SDK 头文件 `SCStream.h` 写明，没设 `colorSpaceName` 时，输出缓冲使用显示器自己的色彩空间。开发机主显示器是 `kCGColorSpaceDisplayP3`，Mac mini 接的显示器要另行确认。
- 没设 `colorMatrix` 时用哪个 YCbCr 矩阵，文档没有写。真实采集的 `CVPixelBuffer` 上带什么附件（`kCVImageBufferYCbCrMatrixKey`、`ColorPrimaries`、`TransferFunction`、`CGColorSpace`）还没验证，要有屏幕录制权限的主机才能读到。
- 权限检查用的那条流（[第 77-81 行](../macOS/RemoteDesktopKit/Sources/HostCore/ScreenCaptureKitDisplay.swift#L77-L81)）是默认的 BGRA 格式，不出画面，与颜色无关。

### 2. 交给 WebRTC

- 采集回调把 SCK 的缓冲原样包进 `RTCCVPixelBuffer`，或者包进裁剪参数等于全尺寸的 `RefreshVideoBuffer`，再交给 `forScreenCast: true` 的 `RTCVideoSource`。不做格式转换。
- 源适配器不缩放时直接透传，见 libwebrtc [`objc_video_track_source.mm:100`](https://webrtc.googlesource.com/src/+/b2b37fe094/sdk/objc/native/src/objc_video_track_source.mm#100)。要缩放时，编码器在 `420v` 池缓冲上做 NV12 缩放，范围不变，附件丢失（附件本来就不影响编码，见下一段）。采集尺寸已经按 1920×1080 上限算好，也设了 `maintainResolution`，正常不会缩放。
- `RTCVideoFrame` 的 ObjC 接口不能设置 `ColorSpace`，所以发出去的帧没有色彩空间。RTP 的 color-space 扩展头也不会带。

### 3. 编码：`RTCVideoEncoderH264`（VideoToolbox）

- 压缩会话的源属性只设 `kCVPixelBufferPixelFormatTypeKey = 首帧像素格式`，见 [`RTCVideoEncoderH264.mm:690-700`](https://webrtc.googlesource.com/src/+/b2b37fe094/sdk/objc/components/video_codec/RTCVideoEncoderH264.mm#690)。`configureCompressionSession` 只设实时、档次、码率、关键帧间隔，留着 `TODO(tkchin): Look at entropy mode and colorspace matrices.`。stasel 的二进制也没有导入 `kVTCompressionPropertyKey_ColorPrimaries / TransferFunction / YCbCrMatrix`。
- 探针结果：

  | 输入 | 输入附件 | SPS VUI |
  | --- | --- | --- |
  | `420v` | 无 | 没有 VUI |
  | `420v` | 709 / 709 / 709 | 没有 VUI |
  | `420v` | matrix 709、P3 primaries、sRGB transfer | 没有 VUI |
  | `420v` | matrix 601 | 没有 VUI |
  | `420f` | 709 / 709 / 709 | `video_full_range_flag=1`，primaries / transfer / matrix 都是 2 |

  结论：VideoToolbox 只按像素格式写 `video_full_range_flag`，不读 `CVPixelBuffer` 的色彩附件。`420v` 和 H.264 默认值一致，所以干脆不写 VUI。
- 发送前 libwebrtc 会对关键帧调用 `SpsVuiRewriter`，见 [`frame_encode_metadata_writer.cc:288`](https://webrtc.googlesource.com/src/+/b2b37fe094/video/frame_encode_metadata_writer.cc#288)。帧没有色彩空间时，重写器补一个不带 `video_signal_type` 的 VUI，已有的 `video_signal_type` 原样拷贝，见 [`sps_vui_rewriter.cc:305`](https://webrtc.googlesource.com/src/+/b2b37fe094/common_video/h264/sps_vui_rewriter.cc#305) 和第 531 行。所以线上的 SPS 是「limited，颜色未指定」。这一步只看了源码，探针没走到。

### 4. 解码：`RTCVideoDecoderH264`

- 解码会话固定要求输出 `kCVPixelFormatType_420YpCbCr8BiPlanarFullRange`（`420f`），见 [`RTCVideoDecoderH264.mm:261`](https://webrtc.googlesource.com/src/+/b2b37fe094/sdk/objc/components/video_codec/RTCVideoDecoderH264.mm#261)。
- 探针结果：码流是 limited 时，VideoToolbox 会正确拉伸到 full（Y 16→0、235→254、Cb/Cr 102→98、240→255）。码流是 full 时原样输出。
- 输出缓冲的附件总是 `YCbCrMatrix = ITU_R_709_2`、`ColorPrimaries = ITU_R_709_2`、`TransferFunction = ITU_R_709_2`、`ChromaLocation = Left`，没有 `CGColorSpace`。码流里根本没有这些信息，这是 VideoToolbox 对未指定高清码流的假定。

### 5. 渲染：`RTCMTLNSVideoView`

- 控制端的 [`SharedDisplayRenderer`](../macOS/RemoteDesktopKit/Sources/RemoteCore/WebRTCVideo.swift#L60) 继承 `RTCMTLNSVideoView`，由 [ControllerApp.swift:49](../macOS/Controller/ControllerApp.swift#L49) 的 `WebRTCVideoView` 放进窗口。
- macOS 上的 `RTCMTLNSVideoView` 只用 `RTCMTLI420Renderer`（探针读到的 `_renderer` 类就是它），见 [`RTCMTLNSVideoView.m:67`](https://webrtc.googlesource.com/src/+/b2b37fe094/sdk/objc/components/renderer/metal/RTCMTLNSVideoView.m#67)。每帧先 `newI420VideoFrame`（第 120 行），在 CPU 上把 NV12 拷成 I420，不改范围。
- 着色器（[`RTCMTLI420Renderer.mm:62-66`](https://webrtc.googlesource.com/src/+/b2b37fe094/sdk/objc/components/renderer/metal/RTCMTLI420Renderer.mm#62)，二进制里是同一段字符串）：

  ```
  u = u - 0.5; v = v - 0.5;
  r = y + 1.403 * v;  g = y - 0.344 * u - 0.714 * v;  b = y + 1.770 * u;
  ```

  这是 full range 的 BT.601 系数。Y 不减 16，所以它假定输入是 full range。它不读缓冲附件。
- `MTKView` 的 `colorPixelFormat` 是 `bgra8Unorm`，`CAMetalLayer.colorspace` 是 sRGB（探针读到的，视图没有放进窗口）。系统把着色器输出当作 sRGB，再匹配到控制端显示器。

## 发现

| # | 不一致 | 看起来会怎样 | 把握 |
| --- | --- | --- | --- |
| 1 | **矩阵：渲染用 BT.601，解码附件标 BT.709。** 主机用 709 编码时（SCK 默认矩阵未验证，但 709 是最可能的），控制端按 601 还原。 | 灰阶不受影响。饱和色偏色：探针算出 sRGB 纯红显示为 (233, 0, 2)，纯绿显示为 (20, 255, 9)，偏黄；纯蓝显示为 (3, 0, 244)。红绿色块并排比较能看出来。 | 渲染与解码一段由探针验证，SCK 矩阵一段是推断 |
| 2 | **色彩空间：主机按显示器色彩空间采集，控制端按 sRGB 显示。** 码流不带 primaries，渲染器也不看附件。 | 主机显示器是 sRGB 时基本没差别。主机是 Display P3 时，主机上的 sRGB 纯红采到的是 P3 数值 ≈ (234, 51, 35)，控制端把它当 sRGB 显示，变成偏橙、偏淡的红。所有饱和色都变淡。灰阶不受影响。会和第 1 条叠加。 | 头文件说明加探针读到的图层色彩空间；Mac mini 显示器的色彩空间和实际效果都未验证 |
| 3 | **VUI 不写颜色信息。** 编码器忽略缓冲附件，`420v` 时不写 VUI，primaries / transfer / matrix 都是 unspecified。解码端的 709 附件是 VideoToolbox 的假定。按 H.264 的惯例，标清尺寸的未指定码流常被当作 601，那时假定会变（推断）。 | 目前没有可见影响，因为渲染器不看附件。验收里「解码后像素缓冲带有正确的色彩空间附件」现在只是碰巧对。 | 探针 |
| 4 | **范围是一致的。** `420v` 采集 → 码流 limited → 解码拉伸成 `420f` → 渲染当 full。 | 没有发灰或死黑。剩下的误差：白色解出 254，着色器把色度中心当成 0.5 而不是 128/255，所以纯黑显示为 (1, 0, 1)、纯白显示为 (255, 253, 255)。都在 ±2 以内。 | 探针（`SpsVuiRewriter` 一段看的是源码） |

## 建议改法

按这个顺序做。前两步都在适配器层，第三步换控制端渲染。

1. **主机采集固定色彩空间和矩阵**：在 [ScreenCaptureKitDisplay.swift:56-62](../macOS/RemoteDesktopKit/Sources/HostCore/ScreenCaptureKitDisplay.swift#L56-L62) 加 `colorSpaceName = CGColorSpace.sRGB` 和 `colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2`，保留 `420v`。这样采集结果不再随显示器变化，和控制端 sRGB 图层一致，解决第 2 条。代价是广色域内容会被裁到 sRGB，远程桌面可以接受。
2. **编码器写出明确的 VUI**：在 `ObservedH264Encoder` 的回调里（[VideoEncoderLog.swift:93-111](../macOS/RemoteDesktopKit/Sources/RemoteCore/VideoEncoderLog.swift#L93-L111)）重写关键帧 SPS，写入 `video_signal_type_present_flag=1`。`video_full_range_flag` 按采集像素格式写（`420v` 写 0，`420f` 写 1），primaries 写 1（BT.709，和 sRGB 相同），transfer 写 13（sRGB），matrix 写 1（BT.709）。后面 libwebrtc 的 `SpsVuiRewriter` 会原样保留这些值。`RTCVideoEncoderH264` 没有暴露压缩会话，设 VideoToolbox 属性这条路走不通。注意：`SharedDisplayEncoderFactory` 只在有 `encoderLog` 时才用 `ObservedH264Encoder`（[WebRTCSession.swift:44-48](../macOS/RemoteDesktopKit/Sources/RemoteCore/WebRTCSession.swift#L44-L48)、[第 75-78 行](../macOS/RemoteDesktopKit/Sources/RemoteCore/WebRTCSession.swift#L75-L78)），所有主机路径都要经过它。改完后，验收里的两条测试都能照探针的做法写：用 `RTCVideoEncoderH264` 编一帧，解析 SPS；再用 `RTCVideoDecoderH264` 解码，检查附件。这一步解决第 3 条。
3. **控制端按缓冲附件渲染**：把 [WebRTCVideo.swift:60](../macOS/RemoteDesktopKit/Sources/RemoteCore/WebRTCVideo.swift#L60) 的 `RTCMTLNSVideoView` 换成自己的渲染器，直接画解码出的 `CVPixelBuffer`。最省事的是 `AVSampleBufferDisplayLayer`，系统按附件处理矩阵、范围和色彩匹配。也可以自己写 MTKView 的 NV12 着色器，用 BT.709 full range 系数（`r = y + 1.5748 v`，`g = y − 0.1873 u − 0.4681 v`，`b = y + 1.8556 u`，色度中心 128/255）。这一步解决第 1 条，还能省掉每帧在 CPU 上做的 NV12→I420 拷贝。`renderIntervalSeconds` 和 `drawingView` 依赖 `MTKView`，要一起调整。

   只想先止血的话，可以在第 1 步把 `colorMatrix` 改成 `ITU_R_601_4` 去迁就着色器，一行就能消除偏色。但这样码流和解码附件标的 709 是错的，不符合工单「控制端按码流标记解码和渲染」的要求，不推荐长期使用。

## 人工测试图

1. 在主机上把下面的内容存成 `color-test.html`，用 Safari 打开，按 `Ctrl+Cmd+F` 全屏，把鼠标移到画面外。CSS 颜色是 sRGB，Safari 会按显示器做色彩管理。

   ```html
   <!doctype html><meta charset="utf-8"><title>color-test</title>
   <style>
   body{margin:0;background:#808080;display:grid;grid-template-columns:repeat(6,1fr);grid-auto-rows:22vh}
   div{display:flex;align-items:end;padding:4px;font:12px monospace;color:#888}
   .g{grid-column:1/-1;background:linear-gradient(to right,#000,#fff)}
   </style>
   <div style="background:#000">000</div><div style="background:#fff">fff</div>
   <div style="background:#767676">767676 18%</div><div style="background:#f00">f00</div>
   <div style="background:#0f0">0f0</div><div style="background:#00f">00f</div>
   <div style="background:#040404">040404</div><div style="background:#080808">080808</div>
   <div style="background:#101010">101010</div><div style="background:#efefef">efefef</div>
   <div style="background:#f7f7f7">f7f7f7</div><div style="background:#fbfbfb">fbfbfb</div>
   <div class="g"></div>
   ```

   第二行的近黑、近白色块用来看暗部有没有被压死、亮部有没有被截断。最后一行是渐变，用来看有没有色带或断层。
2. 控制端连上主机，会话窗口切到「按解码帧的原始像素大小显示」，避免缩放把相邻色块混在一起。关掉统计浮层。
3. 两端各用「数码测色计」（应用程序 › 实用工具），显示方式选「以 sRGB 显示」，读出每个色块中心的数值。两端都换算成 sRGB 后再比，显示器不同也能直接比较。
4. 两端各截一张图存档：主机 `screencapture -x host.png`，控制端 `screencapture -x -o -w controller.png`，然后点会话窗口。截图带显示器的 ICC，要比数值时先转成 sRGB：`sips -m "/System/Library/ColorSync/Profiles/sRGB Profile.icc" host.png --out host-srgb.png`。
5. 通过标准：纯黑和纯白每个通道差不超过 2；近黑、近白色块都能和相邻色块分开；灰阶和红绿蓝色块肉眼没有明显偏色。另外记下主机显示器的色彩空间（系统设置 › 显示器 › 颜色描述文件），第 2 条是否出现取决于它。

按上面的分析，改之前的预期是：纯黑和纯白通过；18% 灰基本一致；红偏暗，绿偏黄，蓝略暗（第 1 条）。主机接的是 P3 显示器时，所有饱和色还会再变淡（第 2 条）。

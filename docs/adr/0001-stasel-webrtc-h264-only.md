# 主机端用 stasel/WebRTC，只协商 H.264 硬件编码

主机端的 WebRTC 用 [stasel/WebRTC](https://github.com/stasel/WebRTC)，它是原版 libwebrtc 的预编译 SPM 包，没有改动。没有选 LiveKit 的 webrtc-xcframework：一对一 1080p 推流用不到它加的同播、桌面采集等补丁，它的类名全部带 `LK` 前缀，安装包有 687MB，而 stasel 只有 46MB。WebRTC 包在 `RemoteCore` 的适配器接口后面，主机和控制端共用（见 ADR 0002），需要时可以换成 LiveKit 的版本，只需改适配器这一层。

视频只协商 H.264，用 VideoToolbox 硬件编码，配置为 Constrained High，不行时回退 Constrained Baseline。视频源用 `videoSourceForScreenCast:` 创建，降级偏好设为优先保持分辨率。控制端是原生 App，但阶段 3 的访客观看页面要在浏览器里解码，而 Safari 和 Chrome 都确定能解码的格式只有 H.264：Safari 对 VP9 的支持各方资料说法不一，AV1 又取决于芯片。远程桌面上文字清晰比帧率重要，所以网络变差时先降帧率，不降分辨率。

### Constrained profile 的实际含义（2026-11-26，DKS-98）

「Constrained High，回退 Constrained Baseline」指的是 SDP 协商：offer 和 answer 依次通告 `profile-level-id` 为 `640c2a`（Constrained High）和 `42e02a`（Constrained Baseline），级别都是 4.2。stasel/WebRTC 默认只通告 Level 3.1，容纳不了 1080p，所以 `RemoteCore` 的适配器把级别改成了 4.2。

编码器不强制使用 VideoToolbox 的 Constrained 配置值。stasel/WebRTC 自带的编码器把这两个 profile 映射成 `kVTProfileLevel_H264_High_4_2` 和 `kVTProfileLevel_H264_Baseline_4_2`，这是上游 libwebrtc 在 macOS 上的标准行为。上游编码器关闭了帧重排，不产生 B 帧，所以码流在实际效果上符合 Constrained 的约束，差别最多在 SPS 的约束标志位。控制端的 VideoToolbox 和浏览器里的 High/Baseline 解码器都能解这种码流。自己写一个强制 Constrained 的编码器工厂，就得绕开 stasel 的实现，不值得。两台 Mac 实测时会核对实际码流的 profile、约束标志和有没有 B 帧（记录在 DKS-109）。如果发现兼容问题，再在适配器里改。

## Consequences

- stasel/WebRTC 有一个 2022 年的未关闭问题报告（#38），说 macOS 版开始发送画面几秒后会崩溃。阶段 1 的第一张工单要用它跑通端到端推流来验证。如果问题复现，就换成 LiveKit 的版本，并把这份 ADR 标记为已被取代。

## 2026-11-27 修订（DKS-221）

共享显示器使用 WebRTC 的 `maintainFramerate`。带宽不足时，原生质量缩放优先降低分辨率，保持滚动和拖动窗口时的画面更新。分辨率恢复遵循原生适配的滞回机制。应用将 RTP 的 `scaleResolutionDownBy` 固定为 1。

4 Mb/s 视频码率下限仅用于选中 ICE 候选对的两端均为 `host`，且两端地址都在指定的范围内。IPv4 包括 RFC 1918 的 `10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16` 及链路本地的 `169.254.0.0/16`。IPv6 包括 `fc00::/7` 和 `fe80::/10`。其他直连和中继由 WebRTC 的拥塞控制调节码率。主机继续使用 stasel/WebRTC 和 H.264 VideoToolbox。

## 2026-11-28 再次修订（DKS-251）

共享显示器恢复使用 `maintainResolution`。低起始码率会让 `maintainFramerate` 的质量缩放先将 1080p 降到 640×360。静止时，ScreenCaptureKit 很少交付新帧，原生适配缺少足够的编码样本来升回原分辨率。远程桌面优先保证文字清楚，带宽不足时降低帧率。

H.264 SDP 用 `x-google-start-bitrate=4000` 将起始码率设为 4 Mb/s。主机也在交给本地 WebRTC 的 answer 中设置这个值，以兼容省略该参数的控制端。拥塞控制随后根据链路调整码率，4 Mb/s 下限仍只用于上一节定义的私有 `host` 候选对。

主机提交带有效像素和时间戳的采集帧，包括 ScreenCaptureKit 标记为 `.started` 的首帧。如果画面在 WebRTC 连接前已静止，主机在连接就绪后提交最后一张有效采集帧。画面静止约一秒后，主机用新的时间戳再次提交最后一帧，让编码器细化静止画面。连接仍可用时，WebRTC 也可能因拥塞暂停编码并丢弃采集帧。主机复用 H.264 编码完成回调确认补帧，每隔约一秒重试，直到该帧编码完成、采集内容更新或会话结束。stasel/WebRTC M158 的公开 ObjC sender 和视频源接口没有关键帧请求入口，也无法设置原生静止帧重送所需的最低零帧率约束。

## 2026-11-29 修订（DKS-267）：降级偏好由控制端选择

降级偏好改由控制端选择。控制端设置的「画面」一栏和菜单栏「会话」菜单提供二选一：「画质优先」（默认，`maintainResolution`，网络变差时先降帧率）和「流畅优先」（`maintainFramerate`，先降分辨率）。不暴露编码器选项。

控制端在输入通道打开时，以及每次切换后，在输入通道上发送 `sessionVideo` 消息（夹具见 `protocol/input/sessionVideo.json`）。主机直接修改 RTP sender 的参数，不重新协商，也不重建会话。主机自己的默认值仍是 `maintainResolution`：旧版控制端不发这条消息，旧版主机把它当作未知的输入通道消息丢弃，两种情况都沿用上一节 DKS-251 的结论。

同一条消息的 `paused` 字段在会话窗口最小化或被完全遮挡时为 `true`（控制端设置可关闭）。控制端停止绘制画面，主机把编码层设为不活动，停止编码和发送。窗口恢复可见后控制端发送 `paused: false`，主机重新启用编码层，libwebrtc 重启视频流时先发关键帧。画面在暂停期间静止时，上一节的补帧重试会在约一秒内把最后一帧重新交给编码器。

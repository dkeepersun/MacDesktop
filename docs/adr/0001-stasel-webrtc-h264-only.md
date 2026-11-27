# 主机端用 stasel/WebRTC，只协商 H.264 硬件编码

主机端的 WebRTC 用 [stasel/WebRTC](https://github.com/stasel/WebRTC)，它是原版 libwebrtc 的预编译 SPM 包，没有改动。没有选 LiveKit 的 webrtc-xcframework：一对一 1080p 推流用不到它加的同播、桌面采集等补丁，它的类名全部带 `LK` 前缀，安装包有 687MB，而 stasel 只有 46MB。WebRTC 包在 `RemoteCore` 的适配器接口后面，主机和控制端共用（见 ADR 0002），需要时可以换成 LiveKit 的版本，只需改适配器这一层。

视频只协商 H.264，用 VideoToolbox 硬件编码，配置为 Constrained High，不行时回退 Constrained Baseline。视频源用 `videoSourceForScreenCast:` 创建，降级偏好设为优先保持分辨率。控制端是原生 App，但阶段 3 的访客观看页面要在浏览器里解码，而 Safari 和 Chrome 都确定能解码的格式只有 H.264：Safari 对 VP9 的支持各方资料说法不一，AV1 又取决于芯片。远程桌面上文字清晰比帧率重要，所以网络变差时先降帧率，不降分辨率。

### Constrained profile 的实际含义（2026-11-26，DKS-98）

「Constrained High，回退 Constrained Baseline」指的是 SDP 协商：offer 和 answer 依次通告 `profile-level-id` 为 `640c2a`（Constrained High）和 `42e02a`（Constrained Baseline），级别都是 4.2。stasel/WebRTC 默认只通告 Level 3.1，容纳不了 1080p，所以 `RemoteCore` 的适配器把级别改成了 4.2。

编码器不强制使用 VideoToolbox 的 Constrained 配置值。stasel/WebRTC 自带的编码器把这两个 profile 映射成 `kVTProfileLevel_H264_High_4_2` 和 `kVTProfileLevel_H264_Baseline_4_2`，这是上游 libwebrtc 在 macOS 上的标准行为。上游编码器关闭了帧重排，不产生 B 帧，所以码流在实际效果上符合 Constrained 的约束，差别最多在 SPS 的约束标志位。控制端的 VideoToolbox 和浏览器里的 High/Baseline 解码器都能解这种码流。自己写一个强制 Constrained 的编码器工厂，就得绕开 stasel 的实现，不值得。两台 Mac 实测时会核对实际码流的 profile、约束标志和有没有 B 帧（记录在 DKS-109）。如果发现兼容问题，再在适配器里改。

## Consequences

- stasel/WebRTC 有一个 2022 年的未关闭问题报告（#38），说 macOS 版开始发送画面几秒后会崩溃。阶段 1 的第一张工单要用它跑通端到端推流来验证。如果问题复现，就换成 LiveKit 的版本，并把这份 ADR 标记为已被取代。

## 2026-11-27 修订（DKS-221）

带宽不足时，先降低共享显示器画面的分辨率，优先保住帧率。滚动网页和拖动窗口时，连续的画面更新能让控制端更快看到操作结果。4 Mb/s 视频码率下限仅用于选中的 ICE 候选两端均为 `host`，且两端地址都属于以下范围时：IPv4 的 RFC 1918（`10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`）和 `169.254.0.0/16`，或 IPv6 的 `fc00::/7` 和 `fe80::/10`。其他直连和中继按 WebRTC 的带宽估计降低分辨率，带宽持续恢复后再逐级升档，减少画质反复变化。主机仍使用 stasel/WebRTC 和 H.264 VideoToolbox。

应用通过 RTP sender 控制各档分辨率。WebRTC 使用 `maintainFramerateAndResolution` 关闭独立的 CPU 和 QP 缩放，避免画面内容变简单时在带宽仍不足的路径上提前升档。WebRTC 的拥塞控速和编码器码率限制继续生效。

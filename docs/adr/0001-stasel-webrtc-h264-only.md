# 主机端用 stasel/WebRTC，只协商 H.264 硬件编码

主机端的 WebRTC 用 [stasel/WebRTC](https://github.com/stasel/WebRTC)，它是原版 libwebrtc 的预编译 SPM 包，没有改动。没有选 LiveKit 的 webrtc-xcframework：一对一 1080p 推流用不到它加的同播、桌面采集等补丁，它的类名全部带 `LK` 前缀，安装包有 687MB，而 stasel 只有 46MB。WebRTC 包在 `RemoteCore` 的适配器接口后面，主机和控制端共用（见 ADR 0002），需要时可以换成 LiveKit 的版本，只需改适配器这一层。

视频只协商 H.264，用 VideoToolbox 硬件编码，配置为 Constrained High，不行时回退 Constrained Baseline。视频源用 `videoSourceForScreenCast:` 创建，降级偏好设为优先保持分辨率。控制端是原生 App，但阶段 3 的访客观看页面要在浏览器里解码，而 Safari 和 Chrome 都确定能解码的格式只有 H.264：Safari 对 VP9 的支持各方资料说法不一，AV1 又取决于芯片。远程桌面上文字清晰比帧率重要，所以网络变差时先降帧率，不降分辨率。

## Consequences

- stasel/WebRTC 有一个 2022 年的未关闭问题报告（#38），说 macOS 版开始发送画面几秒后会崩溃。阶段 1 的第一张工单要用它跑通端到端推流来验证。如果问题复现，就换成 LiveKit 的版本，并把这份 ADR 标记为已被取代。

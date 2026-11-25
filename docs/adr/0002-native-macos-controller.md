# 控制端做成原生 macOS App，浏览器只用于管理台和访客观看页面

ARCHITECTURE.md 最初的方案是用浏览器做首版控制端，MacBook 免安装。现在改为在 MacBook 上做一个原生的 Swift 控制端 App，因为首要需求是键盘和鼠标的体验要好，而浏览器拿不到 `Cmd+Tab`、`Cmd+Space`、`Cmd+Q`、`Cmd+W`、`Ctrl+Space` 这类按键：它们会先被 MacBook 本机的系统或浏览器处理掉。Chrome 只能在全屏时用 Keyboard Lock API 截获一部分，Safari 不支持这个 API。原生控制端用 `CGEventTap` 在本机处理之前截获全部按键再转发，按 `Ctrl+Option+Cmd+Esc` 释放捕获。它还能在本地绘制主机同步过来的光标形状，光标移动没有延迟。代价是要多写一个原生 App，控制端也要授权一次辅助功能。

浏览器保留两个用途：Go 服务提供的**管理台**，以及阶段 3 和邀请功能一起做的访客观看页面。被邀请的人临时使用，不用装软件，接受浏览器的快捷键限制。

## Consequences

- 两个 App 在同一个 Xcode 工程里，共用一个本地 Swift Package，分成 `RemoteCore`、`HostCore`、`ControllerCore` 三个库。协议消息、WebRTC 适配器和键码映射放在 `RemoteCore`，两端共用。
- 访客观看页面仍然要靠浏览器解码画面，所以 ADR 0001 只协商 H.264 的理由依然成立。

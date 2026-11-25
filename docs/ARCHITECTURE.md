# Mac Desktop 远程桌面方案

## 目标

从不同网络上的 MacBook 查看和操控 Mac mini。机主可以登记自己的设备以便长期连接，也可以临时邀请别人观看或操作，并随时收回权限。

第一版由 Mac mini 上的原生主机 App、浏览器控制端及 Go 服务组成。浏览器是首版控制端，MacBook 不需要额外安装控制软件。首版目标是验证跨网访问和会话授权。系统音频、剪贴板、文件传输、多屏、虚拟显示器和原生控制客户端留待后续验证。

## 系统组成

| 组件 | 职责 | 首版实现 |
| --- | --- | --- |
| macOS 主机 | 显示本机状态，采集单个显示器的画面，执行已授权的键鼠操作 | Swift、SwiftUI 菜单栏 App、ScreenCaptureKit、Core Graphics `CGEvent`、原生 WebRTC 库 |
| 浏览器控制端 | 设备列表、发起连接、播放视频、捕获远程窗口内的键鼠操作 | TypeScript、`RTCPeerConnection`、`RTCDataChannel`。优先验证 MacBook 上的 Safari 和 Chrome |
| Go 服务 | 设备登记、配对、授权、在线状态、邀请、会话管理与信令 | HTTPS + WebSocket、单实例 Go 服务、SQLite 保存设备、授权和审计事件 |
| STUN/TURN | 辅助两端建立直连，无法直连时转发加密流量 | coturn，连接时签发短期 TURN 凭证 |

画面从主机经 WebRTC 发到浏览器，键鼠事件走反向的数据通道。Go 服务传递会话协商信息。TURN 中继转发已加密的 WebRTC 流量。会话的对端身份由应用的设备配对和信令认证流程确认。首版将 Go 信令服务作为可信组件。

```mermaid
flowchart LR
    V[MacBook 浏览器] <-->|认证与信令| G[Go 服务]
    G <-->|登记与信令| H[Mac mini 主机]
    V <-->|WebRTC 直连| H
    V <-->|加密流量| T[TURN 中继]
    T <-->|加密流量| H
```

### macOS 主机端

- 首次在 Mac mini 上启动时，由机主按系统提示授予屏幕录制和辅助功能权限。界面分别显示权限状态以及正在连接的会话，并提供本机断开操作。
- 采集当前用户会话中选定的显示器。先使用原生 WebRTC 库完成端到端串流，再测量帧率、键鼠延迟和 CPU 占用。需要优化编码时评估 VideoToolbox 硬件编码。
- 浏览器把鼠标坐标按视频可视区域归一化，主机换算回所共享显示器的坐标。优先打通单击、右键、拖拽、滚动、常见组合键。断开、撤权或窗口失焦时释放仍按下的按键和鼠标按钮，避免按键卡住。
- 使用 `SMAppService` 配置登录后启动。锁屏、注销、重启后的登录窗口、FileVault 启动解锁、休眠和拔掉显示器分开验证。首版无人值守的定义是用户已登录、主机在线且机主已预先授权。启动前的磁盘解锁单独处理。

## 设备、授权与会话

| 使用方式 | 创建授权 | 主机执行 |
| --- | --- | --- |
| 自己的 MacBook | 登录机主账号后配对，由机主批准该控制端。浏览器配置文件清除后重新配对 | 已批准的设备可在用户会话在线时连接。机主可撤销设备授权 |
| 别人临时观看 | 生成一次性、限时的观看邀请，绑定指定 Mac mini | 传送画面，主机拒绝键鼠事件 |
| 别人临时操作 | 生成一次性、限时的控制邀请，绑定指定 Mac mini | 主机验证会话和控制权限后才处理键鼠，机主可以立即结束会话 |

- 主机安装实例的凭证保存在 macOS Keychain。配对码和邀请链接具有独立的用途与有效期。邀请兑换后绑定到独立会话，服务端以原子操作处理兑换，避免并发重复使用。
- 连接时由 Go 服务检查设备、目标主机和权限并下发会话授权。主机校验签发者、目标、权限、期限和会话 ID。首版每台主机只允许一个控制会话，以免多个控制者争用键鼠。
- 撤权时，服务端立即拒绝新连接，并通知主机关闭已有会话。会话授权定期续期。主机收不到撤权消息时，在短期授权到期后主动断开，防止 WebRTC 直连在信令断开后长期保留权限。
- 审计记录包含谁、从哪台设备、何时、访问哪台主机、权限级别与断开原因。屏幕画面和实际键鼠内容不写入审计日志。

## 跨网连接与部署

1. Mac mini 启动后主动连到 Go 服务并登记在线。MacBook 登录后选择 Mac mini，Go 服务检查权限并创建会话。
2. 两端通过 Go 服务交换 WebRTC SDP 和 ICE 候选。ICE 尝试建立直连。直连不可用时，通过 TURN 中继连接。
3. 连接中断时重新协商或结束会话，重连前重新检查授权。浏览器和主机显示「连接中、直连、中继、已断开」状态，方便定位网络问题。

首版可以在一台公网 VPS 上部署 Go 服务、HTTPS 入口和 coturn。Mac mini 主动发起网络连接，家里的路由器无需开放屏幕共享端口。对 TURN 配置短期凭证、配额和流量监控。中继承载实际画面流量，带宽和出站流量是部署时要单独核算的部分。

Tailscale + 系统屏幕共享可以保留为个人远程访问的备用方式。自研公网模式通过 WebRTC 和 TURN 建连。Mac mini 上第三方 VPN 的全局隧道、网络过滤、UDP 限制以及 VPN 启停可能影响两种建连路径，将实际在用的 VPN 纳入验收。

## 开发顺序与验收

| 阶段 | 交付 | 通过条件 |
| --- | --- | --- |
| 1. 原生主机与画面 | Mac mini 采集单屏，MacBook 浏览器显示，能执行基本键鼠 | 两台 Mac 上能连续操作编辑器，验证缩放后的点击位置、拖拽及常见组合键 |
| 2. 跨公网 | Go 信令和 coturn，显示直连与中继状态 | MacBook 切到手机热点能连接；强制仅用 TURN 时也能操作；分别测试 mini 上第三方 VPN 开与关 |
| 3. 授权 | 自用设备配对、限时邀请、会话撤销、审计 | 未配对设备被拒；观看者无法发送有效控制指令；过期或已兑换邀请不能再次使用；撤权后当前会话断开且无法重连 |
| 4. 主机运行 | 登录后启动、权限状态、断线恢复与退出 | 记录锁屏、注销、正常重启、FileVault、休眠和外接显示器断开的实测结果，明确哪些状态可远程恢复 |

首轮以单屏 1080p、30 fps 为测试档位。在两台实际设备上分别记录直连与中继的帧率、延迟、带宽和断线恢复时间，再据实确定性能目标。计划对外分发时补上 Developer ID 签名和 Apple 公证。

## 参考文档

- [Apple ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit)
- [Apple Core Graphics 事件发送](https://developer.apple.com/documentation/coregraphics/cgevent/post(tap:))
- [Apple Service Management](https://developer.apple.com/documentation/servicemanagement)
- [Apple FileVault 管理](https://support.apple.com/en-ph/guide/security/sec8447f5049/web)
- [Apple macOS 应用公证](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)
- [WebRTC 对等连接与信令](https://webrtc.org/getting-started/peer-connections)
- [WebRTC 安全架构](https://www.rfc-editor.org/rfc/rfc8827.html)
- [coturn](https://github.com/coturn/coturn)

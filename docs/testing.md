# 人工测试用的开关

这里记录不在界面上出现、只给人工测试用的开关。自动测试的入口仍是 `scripts/verify.sh`（见 `AGENTS.md`）。

## 强制走中继：`ForceTURNRelay`（DKS-595）

控制端的偏好键。打开后，控制端新建的每个会话都把 ICE 限定为只用中继候选（WebRTC 的 `iceTransportPolicy = .relay`），画面和输入一定经过 Go 服务下发的 TURN 中继。主机不用改：控制端只给出中继候选，选中的路径就一定经过中继。

控制端的 bundle id 是 `com.dkeepersun.macdesktop.controller`。

```sh
# 打开
defaults write com.dkeepersun.macdesktop.controller ForceTURNRelay -bool YES

# 查看当前的值（没设过时报 does not exist，等于关）
defaults read com.dkeepersun.macdesktop.controller ForceTURNRelay

# 关掉：删掉这个键
defaults delete com.dkeepersun.macdesktop.controller ForceTURNRelay
```

- **什么时候生效**：控制端每建一个会话时读一次，所以改完后下一次连接就生效，不用重启控制端；正在进行的会话不受影响，自动重连新建的会话会用新的值。如果拿不准，退出控制端再打开。
- **怎么确认已经打开**：
  - 「导出诊断信息…」导出的压缩包里，`app.txt` 有一行 `ForceTURNRelay：开（ICE 只走 TURN 中继）`；关着时是 `ForceTURNRelay：关`。
  - 会话窗口统计浮层的「连接路径」是「中继」；管理台「当前会话」的路径一列是「中继（本地 relay，远端 …）」。
  - 控制端的系统日志和诊断包里的 `unified.log` 都有 `ICE uses relayed candidates only (ForceTURNRelay)`。
- **中继不通时**：不会退回直连。Go 服务没配 TURN 时，会话显示「已断开（无法建立连接：直连不通，Go 服务没有配置 TURN 中继）」；配了但连不上时显示「已断开（无法建立连接：直连不通，也连不上 TURN 中继）」。
- 测完记得关掉，否则这台控制端以后的会话都走中继，既慢又占 EC2 的出站流量。

### 查询 ICE 和画面渲染日志

主机和控制端各自导出的 `unified.log` 包含该 App 的 `ICE state=` 日志。控制端的渲染错误也会写入它的诊断包。可以直接查询本机的系统日志。

```sh
# 主机 ICE 状态
log show --last 10m --predicate 'subsystem == "com.dkeepersun.macdesktop.host" AND category == "ICE"'

# 控制端 ICE 状态和 ForceTURNRelay
log show --last 10m --predicate 'subsystem == "com.dkeepersun.macdesktop.controller" AND category == "ICE"'

# 控制端画面渲染错误
log show --last 10m --predicate 'subsystem == "com.dkeepersun.macdesktop.controller" AND category == "video"'
```

### 用它验证管理台的中继流量（DKS-514）

管理台怎么统计中继流量，见 `docs/deploy.md` 的「管理台的中继流量」。验证步骤：

1. 在控制端所在的 Mac 上打开 `ForceTURNRelay`（见上），再导出一次诊断信息，确认 `app.txt` 里是「开」。
2. 连接一台主机，让画面持续变化几分钟（比如播放视频），统计浮层的「连接路径」应是「中继」。
3. 管理台「当前会话」里这次会话的路径是「中继（本地 relay，远端 …）」，「中继流量」一列随时间增长。Go 服务每 10 秒读一次 coturn 的日志，coturn 每个中继分配每累计 4096 个包才写一行，所以数字是一段一段涨的，不是连续涨。
4. 断开会话。「最近会话」里这次会话带「中继流量」；会话结束后约 10 分钟内，coturn 关闭中继分配时写的最后一行还会算进来。总览的「本月中继流量」增加，流量最大的前 5 台设备里能看到这台控制端（中继分配是控制端的，流量记在它名下；主机只连到中继，不一定有自己的流量）。
5. 粗略对一下 EC2 网卡同一时段的「进 + 出」：管理台显示的是 coturn 收加发的字节数，两者应在同一个量级。
6. 关掉 `ForceTURNRelay`，再连一次：统计浮层的「连接路径」回到「直连」（同一局域网时），这次会话的「中继流量」不再增长。

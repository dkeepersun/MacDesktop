# 调研：在现有 EC2 上运行 Go 服务和 coturn 的可行性与成本

- Linear：DKS-139（父票 DKS-137）
- 调研日期：2026-11-26
- 方法：只读登录现有 EC2（ssh 别名 self）查元数据和资源使用；价格取自 AWS 官方 Price List API 和官方定价页、文档；coturn 取自其仓库内的示例配置和 README。没有在机器上安装或修改任何东西。

## 结论

1. **可行，不必为第一阶段另买机器。** 现有 EC2 在首尔区域（ap-northeast-2），实例类型 t3.medium。Go 服务、SQLite 和 coturn 加起来只要几十 MB 内存和很少的 CPU；中继几路 5–10 Mbps 的视频，远低于 t3.medium 0.256 Gbps 的网络基线带宽。
2. **主要成本是出站流量。** 首尔出站单价 0.126 USD/GB，每个账号每月全球共享 100 GB 免费额度。按每天中继 2 小时、每月 30 天计算：5 Mbps 每月约 135 GB，10 Mbps 每月约 270 GB；扣掉这台机器现有的约 17 GB/月出站流量之后，每月增加约 **6.6–23.6 USD**。如果免费额度已被账号里的其他资源用完，则为 17–34 USD。只有走 TURN 中继的会话才产生这笔流量，P2P 直连的会话不经过服务器。
3. **端口不冲突，但有两个限制。** coturn 用的 3478/UDP+TCP、5349/TCP 和中继端口段，都不和 xray（TCP 443、8443）或 openvpn（UDP 1194）冲突。限制一：TURN over TLS 不能占用 443 端口（xray 已占用）。限制二：Go 服务的 HTTPS 也需要另外选一个端口，或者经由 xray 和 nginx 转发。安全组需要放通 3478、5349 和一小段中继端口；中继端口段建议选在 Linux 临时端口范围（32768–60999）之外，例如 61000–61099。
4. **CPU 有一个风险需要先确认。** sysstat 历史显示，10 月 28 日到 11 月 21 日这台机器两个 vCPU 的平均占用约 80–98%，远高于 t3.medium 20%/vCPU 的基线；11 月 22 日以后基本空闲。T3 默认是 Unlimited 模式，长期超过基线会按 0.05 USD/vCPU·小时 额外收费，按那段时间的负载推算约 47 USD/月。如果实例是 Standard 模式，超过基线就会被限速，coturn 和 Go 服务会跟着变慢。在选择这台机器之前，请先在控制台查看它的 CPU credit 模式，以及 CloudWatch 指标 `CPUSurplusCreditsCharged`，并确认那个高负载任务以后是否还会运行。
5. **到大陆的线路质量没有一手公开数据，需要实测。** AWS 不发布首尔、东京、香港到中国大陆运营商的延迟数据，下文给出测量方法。价格方面，东京、香港的 AWS 出站单价和首尔接近（0.114、0.12 USD/GB）；Lightsail 套餐自带 1 TB 以上的流量，是流量变大以后最省钱的 AWS 选项。大陆云服务器按流量计费约 0.8 元/GB（阿里云杭州示例价），但只要域名解析到大陆服务器就必须做 ICP 备案（备案与域名用途和端口无关），管局审核需要 1–20 个工作日。
6. **建议**：第一阶段把 Go 服务和 coturn 放在现有 EC2 上，同时完成第 4 条的 CPU 检查和第 5 条的线路实测。如果实测发现大陆到首尔的丢包或抖动不能接受，再评估东京或香港 Lightsail、或者大陆 VPS 加 ICP 备案。

## 1. 机器现状（只读查询，2026-11-26）

| 项目 | 值 | 来源 |
| --- | --- | --- |
| 区域 / 可用区 | ap-northeast-2（首尔）/ ap-northeast-2c | IMDSv2 `placement/region`、`placement/availability-zone` |
| 实例类型 | t3.medium，按需（on-demand） | IMDSv2 `instance-type`、`instance-life-cycle` |
| CPU | 2 vCPU，Intel Xeon Platinum 8259CL | `/proc/cpuinfo` |
| 内存 | 共 3835 MiB，可用约 3.0 GiB；swap 6 GiB，已用 69 MiB | `free -m` |
| 磁盘 | 根分区 50 G，已用 37 G，剩余 14 G（73%） | `df -h /` |
| 系统 / 软件 | Amazon Linux 2023；Docker 25.0.14；nginx 1.30.4（目前没有监听端口） | `os-release`、`docker --version`、`nginx -v` |
| 监听端口 | TCP 22、443、8443；UDP 1194；只在本机监听的 TCP 38969、UDP 323 | `ss -tuln` |
| 临时端口范围 | 32768–60999 | `sysctl net.ipv4.ip_local_port_range` |
| 已运行 48 天，期间网卡出站累计 | 约 26.8 GB，折合约 17 GB/月 | `ip -s link`（ens5） |
| 当前负载 | load average 0.01；今天 CPU 平均空闲 96% | `uptime`、`sar -u` |

`sar` 每日 CPU 平均值（%user + %system）：10 月 28 日到 11 月 11 日约 78–88%；11 月 12 日到 16 日约 98%，空闲不到 1%；11 月 17 日到 21 日约 55–77%，iowait 13–30%；11 月 22 日到 26 日约 0.5–3.6%。那段时间 steal 一直低于 1.3%，说明实例没有被降到基线，因此推测它工作在 Unlimited 模式。这只是推测，需要按结论第 4 条在控制台确认。

## 2. 实例类型的突发限制

- **CPU**：t3.medium 每小时获得 24 个 CPU credit，最多累积 576 个，基线为每个 vCPU 20%。T3 默认以 `unlimited` 模式启动。在 Unlimited 模式下，如果 24 小时平均 CPU 超过基线，超出部分按固定费率额外收费。[AWS：Key concepts for burstable performance instances](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/burstable-credits-baseline-concepts.html)
- Linux 实例的 Unlimited 超额费率是 **0.05 USD/vCPU·小时**。[AWS EC2 On-Demand 定价页，T 系列 Unlimited 部分](https://aws.amazon.com/ec2/pricing/on-demand/)
- **网络**：t3.medium 的网络带宽是基线 0.256 Gbps、突发 5.0 Gbps。突发依赖 network I/O credit，AWS 的说法是"尽力而为"（best effort）。[AWS：General purpose instance specifications，Network specifications 表](https://docs.aws.amazon.com/ec2/latest/instancetypes/gp.html)
- **对本项目的影响**：一路 10 Mbps 只占网络基线的 4%，几路并发也远在基线以内，网络突发限制不影响本项目。coturn 自称每个 CPU 能处理数千路 TURN 通话（[coturn README](https://github.com/coturn/coturn)），几路中继的 CPU 开销远低于 20% 基线。真正的 CPU 风险来自机器上其他高负载任务，见第 1 节。

## 3. 出站流量价格（首尔）

数据取自 AWS Price List API：`AWSDataTransfer/current/ap-northeast-2/index.json`，版本 20261119105841（[接口地址](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AWSDataTransfer/current/ap-northeast-2/index.json)）。

| 方向 | 单价 |
| --- | --- |
| 互联网入站 | 0 USD/GB |
| 互联网出站，每月前 10 TB（超出免费额度后） | 0.126 USD/GB |
| 下一档 40 TB / 100 TB / 150 TB 以上 | 0.122 / 0.117 / 0.108 USD/GB |
| 同区域内经公网 IP、弹性 IP 或跨可用区传输 | 每个方向 0.01 USD/GB |

- **免费额度**：每月 100 GB 互联网出站免费，按账号在所有服务和区域（不含中国区、GovCloud）合计。[AWS EC2 On-Demand 定价页](https://aws.amazon.com/ec2/pricing/on-demand/)
- **公网 IPv4**：在用的公网 IPv4 每小时 0.005 USD，约 3.65 USD/月。现有机器已经在付这笔钱，部署新服务不会增加。[AWS VPC 定价页](https://aws.amazon.com/vpc/pricing/)
- **实例费用**：首尔 t3.medium 按需价 0.052 USD/小时，约 37.96 USD/月（按 730 小时计）。这也是已有支出，部署新服务不会增加。来源：AWS 定价页使用的官方价格数据 [ec2-ondemand Linux（首尔）](https://b0.p.awsstatic.com/pricing/2.0/meteredUnitMaps/ec2/USD/current/ec2-ondemand-without-sec-sel/Asia%20Pacific%20(Seoul)/Linux/index.json)

## 4. TURN 中继流量和费用估算

**计费模型**：视频从主机 App 发往服务器，这段是入站，不收费；服务器再把视频转发给控制端 App，这段是出站，要收费。所以每个中继会话的出站流量约等于视频码率，再加上 RTP/SRTP/UDP/IP 头和 TURN ChannelData 的 4 字节头（[RFC 8656 §12](https://datatracker.ietf.org/doc/html/rfc8656#section-12)），合计多出几个百分点。控制端发回的输入事件和 RTCP 流量很小，忽略不计。只有 ICE 选中 relay 候选的会话才经过 TURN，P2P 直连成功的会话不产生服务器流量（[webrtc.org：TURN server](https://webrtc.org/getting-started/turn-server)）。

| 码率 | 每小时出站 | 每月（2 小时/天 × 30 天） | 首尔费用：扣除现有约 17 GB 后再扣 100 GB 免费额度 | 首尔费用：没有免费额度 |
| --- | --- | --- | --- | --- |
| 5 Mbps | 2.25 GB | 135 GB | 约 6.55 USD | 约 17.01 USD |
| 10 Mbps | 4.5 GB | 270 GB | 约 23.56 USD | 约 34.02 USD |

计算方法：Mbps × 3600 ÷ 8 ÷ 1000 = GB/小时。这里按十进制 GB 计算；如果 AWS 按 GiB 计费，数字会小约 7%，量级不变。按比例，每天 4 小时、10 Mbps 约 540 GB/月，费用约 57.6 USD。

**注意（未验证）**：如果主机和控制端都选中了同一台 coturn 的 relay 候选（relay–relay），coturn 会把数据发往本机的公网 IP。AWS 文档说明，经公网 NAT IP 访问实例的流量要按区域内或互联网流量计费（[AWS：EC2 instance IP addressing](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/using-instance-addressing.html)）。这种情况下可能多出每个方向 0.01 USD/GB 的费用，是否会发生需要上线后看账单确认。正常情况下只需要一侧走 relay，ICE 也会优先选择 relay–srflx 候选对。

## 5. coturn 端口、冲突和安全组

coturn 默认值，来自 [coturn 示例配置 turnserver.conf](https://raw.githubusercontent.com/coturn/coturn/master/examples/etc/turnserver.conf)：

- `listening-port`：3478，同时监听 UDP 和 TCP。
- `tls-listening-port`：5349，用于 TLS；需要 `cert` 和 `pkey`（PEM 格式）。
- `alt-listening-port`：默认是 listening-port + 1，即 3479，只在需要 RFC 5780 时使用。
- `min-port` / `max-port`：UDP 中继端口段，默认 49152–65535。
- `external-ip`：服务器在 NAT 后面时必须设置，配置文件专门提到了 Amazon EC2。要求 NAT 对端口一对一转发。EC2 的公网 IPv4 是 1:1 NAT 映射到私网 IP 的，满足这个要求。
- 默认允许 TCP 中继（RFC 6062）；配额（`user-quota`、`total-quota`）和带宽上限（`max-bps`、`bps-capacity`）默认都不限制。

冲突检查：

| 端口 | 现在占用 | 是否冲突 |
| --- | --- | --- |
| 3478 UDP/TCP | 无 | 不冲突 |
| 5349 TCP（TLS） | 无 | 不冲突 |
| 443 TCP（常用来让 TURN-TLS 穿过严格防火墙） | xray | **冲突**，TURN-TLS 不能使用 443 |
| UDP 中继段 49152–65535 | 无（openvpn 用的是 UDP 1194） | 不冲突，但和临时端口范围 32768–60999 重叠 |
| Go 服务的 HTTPS 端口 | 443 和 8443 已被 xray 占用 | 需要另选端口，或经 xray/nginx 转发 |

建议：

- **中继端口段**：设为 61000–61099 之类的小段。这样可以避开临时端口范围，因为本机发起的出站连接可能占用这个范围内的端口；也方便在安全组里只开很窄的一段。一个分配大约占一个中继端口，100 个端口足够个人使用。
- **Docker**：如果用 Docker 运行 coturn，官方推荐 `--network=host`，因为 Docker 映射大段端口时性能很差（[coturn Docker README](https://raw.githubusercontent.com/coturn/coturn/master/docker/coturn/README.md)）。
- **安全组需要新增的入站规则**：
  - UDP 3478
  - TCP 3478
  - TCP 5349
  - UDP 61000–61099（或者最终选定的中继段）
  - Go 服务的 TCP 端口

  出站规则保持默认的全部放行即可。
- **公网 IP**：机器停止再启动后，自动分配的公网 IP 会变化，只有弹性 IP 不变（见上面的 IP addressing 文档）。这台机器要作为 App 的固定入口，需要先在控制台确认它绑定的是弹性 IP。这一点和「App 怎么得到地址」那张票有关。

## 6. 资源余量（Go + SQLite + coturn）

- **内存**：可用约 3.0 GiB。目前占用最多的进程是 containerd（约 108 MiB）、node（约 95 MiB）和 dockerd（约 87 MiB），xray 只有约 17 MiB。Go 服务加 SQLite 预计几十 MB，coturn 在几路会话时也是几十 MB 级别。这两个数字是经验估计，coturn 文档没有给出内存需求。余量充足。
- **CPU**：在机器空闲时余量充足。如果第 1 节那种 80–98% 的负载再次出现，就会和 coturn 抢 CPU；在 Unlimited 模式下还会额外收费，见结论第 4 条。
- **磁盘**：剩余 14 GB，对 SQLite 足够。需要给 coturn 和 Go 服务的日志配置轮转。
- **网络**：见第 2 节，不构成限制。

## 7. 备选方案对比

| 方案 | 计算资源费用 | 流量计费方式 | 每月 135 / 270 GB 的流量费 | 备注 |
| --- | --- | --- | --- | --- |
| 现有 EC2（首尔） | 0（已经在付） | 出站 0.126 USD/GB，100 GB 免费额度全账号共享 | 约 6.6 / 23.6 USD | 不需要备案 |
| 新建 EC2 东京（ap-northeast-1） | t3.small 0.0272 USD/小时，约 19.9 USD/月；另加公网 IPv4 3.65 USD/月 | 出站 0.114 USD/GB | 约 5.9 / 21.3 USD（假设免费额度没有被其他资源用掉） | 默认已启用的区域 |
| 新建 EC2 香港（ap-east-1） | t3.small 0.0292 USD/小时，约 21.3 USD/月；另加公网 IPv4 | 出站 0.12 USD/GB | 约 6.2 / 22.4 USD | **需要先手动启用该区域** |
| Lightsail 东京或首尔 | 5 / 7 / 12 / 24 USD/月（0.5 / 1 / 2 / 4 GB 内存） | 套餐内含 1 / 2 / 3 / 4 TB 流量，入站和出站都计入；超出部分只对出站收费 | 套餐内为 0 | 流量多时最省钱 |
| Lightsail 香港 | 同上 | 套餐内流量减半 | 套餐内为 0 | |
| 大陆云服务器（阿里云 ECS 等） | 视配置而定 | 按固定带宽计费（示例：杭州 10 Mbps 525 元/月），或按出站流量计费（示例：0.8 元/GB），入站不收费 | 示例价约 108 / 216 元 | 域名解析到大陆服务器就必须 ICP 备案 |
| 阿里云香港 BGP（多线）精品线路 | 视配置而定 | 只能按固定带宽计费，232 元/Mbps/月；不支持按流量计费 | 10 Mbps 约 2320 元/月 | 价格高，专门优化到大陆的访问 |

各行来源：

- AWS 东京、香港出站单价：Price List API 的 [ap-northeast-1](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AWSDataTransfer/current/ap-northeast-1/index.json) 和 [ap-east-1](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AWSDataTransfer/current/ap-east-1/index.json)。
- t3 实例价格：AWS 定价页数据，[东京](https://b0.p.awsstatic.com/pricing/2.0/meteredUnitMaps/ec2/USD/current/ec2-ondemand-without-sec-sel/Asia%20Pacific%20(Tokyo)/Linux/index.json)、[香港](https://b0.p.awsstatic.com/pricing/2.0/meteredUnitMaps/ec2/USD/current/ec2-ondemand-without-sec-sel/Asia%20Pacific%20(Hong%20Kong)/Linux/index.json)。
- 香港区域需要手动启用：[AWS Regions 文档](https://docs.aws.amazon.com/global-infrastructure/latest/regions/aws-regions.html)。
- Lightsail 套餐：[Lightsail 定价页](https://aws.amazon.com/lightsail/pricing/)。该页没有列出东京或首尔实例的超额单价，只在美国东部（俄亥俄）的示例里写了 0.09 USD/GB。
- 阿里云带宽计费方式和示例价格：[阿里云：公网带宽计费](https://help.aliyun.com/zh/ecs/product-overview/public-bandwidth)。文中价格都标注为示例，实际以 ECS 定价页为准，所以这里只能当作参考价，不是报价。
- 备案：[阿里云：ICP 备案流程](https://help.aliyun.com/zh/icp-filing/new-website-process)。原文要点是备案要求以域名是否解析到中国内地服务器为准，与域名的具体用途和端口无关；香港和海外服务器不需要备案；阿里云初审 1–2 个工作日，管局审核 1–20 个工作日，不能加急。
- 腾讯云轻量应用服务器：没有取到官方价格页（价格页需要 JS 渲染），这里不列数字。官方文档只确认了"锐驰型"套餐标注为不限流量、峰值带宽 200 Mbps（[腾讯云国际站文档](https://www.tencentcloud.com/zh/document/product/1103/68774)）。超额流量单价只找到第三方转述，没有核实，不采用。

关于大陆方案：Go 服务要提供 HTTPS，TURN-TLS 也需要证书。这两者实际上都需要域名，而域名一旦解析到大陆服务器就要备案。只用 IP 访问是否可以不备案，阿里云文档没有说明，不建议依赖这种做法。

## 8. 到中国大陆的延迟和线路质量

没有找到 AWS 公开的首尔、东京、香港到中国电信、联通、移动家宽或手机网络的延迟和丢包数据。第三方测速网站的数据不算一手来源，本文不采用。所以只能自己测。

建议的测量方法，不需要改动服务器：

1. 分别在大陆家宽和手机热点（最好覆盖电信、联通、移动三家）下，从 MacBook 运行下面的命令。在晚高峰（20:00–23:00）和白天各测一次：
   ```sh
   ping -c 200 -i 0.2 <现有 EC2 地址>
   mtr -rwzbc 200 <现有 EC2 地址>          # ICMP
   mtr -rwzbc 200 -T -P 22 <现有 EC2 地址>  # 用 TCP 22 测，避免 ICMP 被限速
   ```
   记录平均和 P95 的 RTT、丢包率，以及路由在哪个运营商出境。
2. 第 1 步只能看出延迟和丢包。要知道 10 Mbps UDP 下的真实丢包和抖动，需要在服务器上临时运行 iperf3，然后执行 `iperf3 -u -b 10M -t 60 -R`。这一步要在服务器上装东西，超出本票范围，需要另外获得同意后再做。
3. 对比东京或香港时，可以临时开一台 5 USD 的 Lightsail 用同样方法测，测完就删。
4. 参考门槛（经验值）：对远程桌面体验，RTT 低于 80 ms 且晚高峰丢包低于 1% 可以接受；丢包超过 2–3% 时，1080p60 会明显卡顿或降码率。

## 9. 待确认事项（需要在控制台操作，本票没有做）

- 实例的 CPU credit 模式（Standard 还是 Unlimited），以及 CloudWatch 中 10 月底到 11 月 21 日的 `CPUSurplusCreditsCharged`。
- 那段 80–98% 负载的任务以后是否还会运行。
- 机器是否绑定了弹性 IP。
- 账号的 100 GB 免费出站额度是否已被其他资源占用。

# 没有域名时，App 怎么安全地连到固定 IP 上的 Go 服务

调研票：DKS-138（上级：DKS-137）。调研日期：2026-11-26。只查了一手资料（Let's Encrypt、RFC、Apple 开发者文档和 DTS 回复、certbot/lego/Go/nginx/Xray 官方文档、ICANN/Verisign、工信部），每条结论后都附了链接。没有登录或改动 EC2 机器，下文说到的端口占用情况都取自票面描述。

## 结论

1. **Let's Encrypt 的 IP 地址证书已经正式可用（2026-01-15 GA），首选这一方案。** 证书只能走 `shortlived` profile，有效期 160 小时（约 6 天）。校验只能用 http-01（固定 80 端口）或 tls-alpn-01（固定 443 端口），不能用 DNS-01。443 已被 xray 占用，实际可用的只有 http-01，所以前提是 **EC2 的 TCP 80 空闲，并且对全网开放**。certbot ≥ 5.4（webroot）和 lego（`--profile shortlived`）都能签发和续期 IP 证书。证书由公共 CA 签发，**主机**、**控制端**和浏览器里的**管理台**都直接信任，App 不用加任何信任代码。
2. **Go 服务另开一个空闲端口（例如 `https://<EIP>:9443`），不和 xray 抢 443。** 按 SNI 分流对本场景几乎没有帮助：客户端用 IP 连接时，按 RFC 6066 不发送 SNI，分流器只能把「没有 SNI」的连接全部扔给默认后端。而且这需要在 xray 前面插一层 nginx `stream`，会改动现在能用的代理链路。
3. **备选：私有 CA 加 App 内固定，适用于 80 端口没法对外开放的情况。** 现有信令用的是 Network framework 的 `NWConnection`，ATS 不管它，在 TLS 选项的校验回调里只认自带的 CA 就行。代价是 App 要写并测试校验代码，浏览器访问**管理台**会报证书不受信任。私有 CA 签的证书不受 398 天上限约束。
4. **买域名是最省心的长期方案，但现在不是必需。** `.com` 的注册局批发价从 2026-11-01 起是每年 $10.97，按成本价卖的注册商（例如 Cloudflare Registrar）大约就是这个数，Route 53 托管区每月另收 $0.50。有了域名就能用 DNS-01，不需要开任何入站端口，证书有效期也长（45 或 90 天）。服务器在境外（AWS 海外区域），**不需要 ICP 备案**。
5. **落地前先做一次真机验证。** 用一张真实的 LE IP 证书，确认 `NWConnection`（`.tls`、IP 地址主机）在 macOS 15 上能通过默认信任评估。Apple 承认证书的 SAN 里可以放 IP，但 DTS 也说这是「much less well-trodden path」。

## 1. CA 签发的 IP 地址证书（Let's Encrypt）

### 是否正式可用、有效期

- Let's Encrypt 2026-01-15 宣布 6 天证书和 IP 地址证书**正式可用**（GA）。IPv4 和 IPv6 都支持，并且「IP address certificates must be short-lived certificates」。
  来源：<https://letsencrypt.org/2026/01/15/6day-and-ip-general-availability>
- profile 对照：`classic` 有效期 90 天，`tlsserver` 45 天，`shortlived` 160 小时。**只有 `shortlived` 支持 IP 标识**。不再支持 OCSP，只提供 CRL。另据 Baseline Requirements，证书有效期上限 2027-03-15 降到 100 天，2029-03-15 降到 47 天。
  来源：<https://letsencrypt.org/docs/profiles/>
- 2025-07 签出第一张 IP 证书时的说明：客户端要支持 ACME Profiles 草案并请求 `shortlived` profile；IP 证书不能用 DNS 校验。
  来源：<https://letsencrypt.org/2025/07/01/issuing-our-first-ip-address-certificate>
- 当前签发用的中间证书是 YE1/YE2（ECDSA）和 YR1/YR2（RSA）。默认链经过交叉签名回到 ISRG Root X1，例如 `EE ← YR ← Root YR ← ISRG Root X1`，所以在已经信任 ISRG Root X1 的系统上可用。备用中间证书「may begin」签发「at any time, without warning」，因此**不要固定 LE 的中间证书**。
  来源：<https://letsencrypt.org/certificates/>

### ACME 校验方式和端口

- RFC 8738：IP 标识可以用 `http-01` 和 `tls-alpn-01`，「The existing "dns-01" challenge MUST NOT be used to validate IP identifiers」。http-01 的 Host 头是 IP 本身；tls-alpn-01 的 SNI 用 `in-addr.arpa` / `ip6.arpa` 反向名。
  来源：<https://www.rfc-editor.org/rfc/rfc8738.html>
- Let's Encrypt 规定：http-01「can only be done on port 80」，不允许其他端口；重定向只跟随到 80 或 443。tls-alpn-01 只走 443。
  来源：<https://letsencrypt.org/docs/challenge-types/>
- Let's Encrypt 从多个 IP 发起校验，并且「We don't publish a list of IP addresses we use to validate」，所以安全组没法按来源 IP 收窄，**80 端口要对 0.0.0.0/0 开放**（至少在续期时开放）。
  来源：<https://letsencrypt.org/docs/faq/>
- 本机的情况：443 被 xray 占用，tls-alpn-01 用不了（除非在 443 前面按 ALPN `acme-tls/1` 分流，太复杂）。**只能用 http-01，前提是 80 端口空闲。** 80 现在是否被占用需要上机确认，本次没有登录 EC2。

### 签发和续期工具

- **certbot**：`--ip-address` 从 5.3 开始支持，IP 证书配合 webroot 需要 5.4 及以上，`--preferred-profile` 从 4.0 开始支持。nginx/apache 插件还不支持 IP，certbot 只负责「获取」证书，不负责安装，要自己指向 `/etc/letsencrypt/live/<ip>/fullchain.pem` 和 `privkey.pem`，并用 `--deploy-hook` 通知服务重新加载。示例：
  `certbot certonly --preferred-profile shortlived --webroot --webroot-path <dir> --ip-address <ip>`（先加 `--staging` 试）。
  来源：<https://letsencrypt.org/2026/03/11/shorter-certs-certbot>
- certbot 续期时机：从 4.0.0 起，剩余寿命不到 1/3 时续期；**有效期 ≤ 10 天的证书在剩一半时续期**，也就是 6 天证书大约每 3 天续一次。自带的定时任务一天跑两次 `certbot renew`。
  来源：<https://eff-certbot.readthedocs.io/en/stable/using.html>
- **lego**（Go 写的 ACME 客户端，也能当库嵌进 Go 服务）：RFC 8738 IP SAN 支持在 PR #1838 合入（2023-05）。CLI 有 `--profile`、`--http.address`（默认 `:80`）和 `--http.webroot`，并支持 ARI。`--renew-days` 默认动态计算，短期证书在剩约一半寿命时续期。最新版 v5.7.0（2026-11-21）。
  来源：<https://github.com/go-acme/lego/pull/1838>，<https://github.com/go-acme/lego/blob/master/docs/data/zz_cli_help.toml>，<https://github.com/go-acme/lego/releases>
- **Go 标准库 `autocert` 不能用**：客户端用 IP 连接时不带 SNI，`GetCertificate` 里遇到 `name == ""` 直接返回 `acme/autocert: missing server name`。
  来源：<https://github.com/golang/crypto/blob/master/acme/autocert/autocert.go>
- Go 服务热加载证书：`tls.Config.GetCertificate`「will only be called if the client supplies SNI information or if Certificates is empty」。所以要让 `Certificates` 留空，在 `GetCertificate` 里返回最近一次从磁盘读到的证书，这样续期后不用重启。
  来源：<https://pkg.go.dev/crypto/tls#Config>
- 速率限制：每个 IPv4 地址 7 天内最多 50 张，同一组标识 7 天内最多 5 张重复证书；**通过 ARI 协调的续期不受任何速率限制**。约 3 天续一次远低于这些上限。
  来源：<https://letsencrypt.org/docs/rate-limits/>

### macOS 是否接受（ATS / URLSession / Network framework）

- **现有代码用的不是 URLSession。** 信令连接在 `macOS/RemoteDesktopKit/Sources/RemoteCore/SignalingSocket.swift` 里，用的是 `NWConnection`。地址写成 `https://…` 或 `wss://…` 时，会自动换成 `wss` 并使用 `NWParameters.tls`。Apple 文档写明「ATS doesn't apply to calls your app makes to lower-level networking interfaces like the Network framework」，但默认的 TLS 信任评估照样执行（签名、有效期、名称匹配、链到受信任根）。
  来源：<https://developer.apple.com/documentation/security/preventing-insecure-network-connections>
- **IP 放在 SAN 里**：Apple DTS 的《TLS for App Developers》说 SAN「can also contain IP addresses, although that's a much less well-trodden path」，并说 Apple 平台已经不再接受写在 CN 里的名字。LE 的 `shortlived` profile 本来就不填 CN，IP 只放在 SAN 里，符合这个要求。
  来源：<https://developer.apple.com/forums/thread/67493>，<https://letsencrypt.org/docs/profiles/>
- Apple 对 TLS 服务器证书的要求：RSA ≥ 2048、SHA-2、名称在 SAN 里、EKU 含 serverAuth、有效期 ≤ 825 天；链到系统内置根的证书有效期 ≤ 398 天。LE 证书都满足。
  来源：<https://support.apple.com/en-us/103769>，<https://support.apple.com/en-us/102028>
- **以后如果改用 URLSession（例如 HTTPS 的 REST 请求）**：从 macOS 14 起，「ATS no longer allows connections to IP addresses by default」，需要在 `NSExceptionDomains` 里按 IP 或 CIDR 加条目。只有 iOS 17 / macOS 14 及以上支持 IP 键，项目的部署目标是 macOS 15.0，可以用。对受 ATS 保护的域，URLSession 的委托「cannot loosen server trust requirements … but you can tighten them」。由此推断（文档没有直接这么写）：用 LE 证书时，只要按 IP 加一个空的例外条目（不放宽任何检查），并且服务端满足 ATS 的要求（TLS ≥ 1.2、ECDHE 前向保密、AES），就能用。现在两个 Info.plist 里只有 `NSAllowsLocalNetworking`。
  来源：<https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity/nsallowslocalnetworking>，<https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity/nsexceptiondomains>，<https://developer.apple.com/documentation/foundation/performing-manual-server-trust-authentication>，<https://developer.apple.com/forums/thread/747421>
- **还没验证的点**：Apple 文档里没有找到一句话明确写「Network framework 用 IP 主机连接时，会拿 IP 去匹配 SAN 里的 iPAddress」。按 RFC 6066，客户端对 IP 地址不发 SNI，见下文第 4 节。建议签出第一张正式 IP 证书后，在 macOS 15 上用现有 `SignalingSocket` 连一次确认，作为方案落地的第一步。

### 安全性和运维影响

- 安全性：公共 CA 签发，证书透明（CT）可查，有效期只有 6 天，IP 换手后旧证书很快失效。Let's Encrypt 自己也说过，IP 的「所有权」不如域名稳定，所以 IP 证书只做短期证书。来源同上（2025-07 公告）。
- 运维：80 端口要长期对全网开放（只用于 ACME，可以用 certbot standalone 或 Go 服务自己在 80 上只响应 `/.well-known/acme-challenge/`）。每 3 天左右续期一次，续期失败的话 3 天左右证书就过期、服务就断。需要给续期失败加告警。Elastic IP 一旦释放或更换，App 里内置的地址和证书都要跟着换。
- 对 App 代码的影响：基本为零。内置地址写成 `https://<EIP>:<端口>`，现有 `SignalingSocket` 已经支持。

## 2. 自签名证书 / 私有 CA + App 内固定（pinning）

- 做法：自己生成一个私有 CA，用它给 Go 服务签一张 SAN 是 `IP:<EIP>` 的服务器证书，CA 证书（或者 CA 公钥哈希）打包进**主机**和**控制端**。Apple DTS 在《TLS For Accessory Developers》里推荐「Create a custom certificate authority」，App 里用 `SecTrustSetAnchorCertificates` 加 `SecTrustSetAnchorCertificatesOnly(true)` 只信任自己的 CA，并提醒不要拿 DNS 名或 IP 当身份标识。
  来源：<https://developer.apple.com/forums/thread/703234>
- Apple 关于手动信任评估的建议：固定**公钥**而不是整张证书；固定**CA 的公钥**而不是叶子证书的；准备一组备用密钥，方便轮换。
  来源：<https://developer.apple.com/documentation/foundation/performing-manual-server-trust-authentication>
- 对现有代码的影响：`NWConnection` 不受 ATS 约束，需要在 `NWProtocolTLS.Options` 上用 `sec_protocol_options_set_verify_block` 做校验（换锚点、只信任自己的 CA、校验 IP），大约几十行，外加测试。如果将来改用 URLSession，按 Apple 的说法，「If you leave ATS enabled, it requires that the default server trust evaluation succeeds regardless of any customisations」，必须给这个 IP 加 `NSExceptionAllowsInsecureHTTPLoads = YES` 才能放宽信任评估，而这个键上架 App Store 时要说明理由（自用分发可以忽略）。
  来源：<https://developer.apple.com/forums/thread/67493>，<https://developer.apple.com/documentation/bundleresources/information-property-list/nsexceptionallowsinsecurehttploads>，<https://developer.apple.com/documentation/network/nwprotocoltls/options>
- 有效期：398 天上限「will not affect certificates issued from user-added or administrator-added Root CAs」，私有 CA 签的证书可以签长一些。不过如果走系统的 SSL 策略评估，仍然要满足 825 天、EKU serverAuth、SAN 这些要求，所以叶子证书建议 ≤ 825 天。
  来源：<https://support.apple.com/en-us/102028>，<https://support.apple.com/en-us/103769>
- 安全性：不依赖任何公共 CA，杜绝了 CA 误签的风险，比公共证书更「窄」。风险集中在私有 CA 私钥的保管上（应该离线保存，不放在 EC2 上）。
- 运维：不需要 80 端口，也不需要自动续期。代价是**管理台**在浏览器里会报证书不受信任，要在 MacBook 钥匙串里手动信任这个 CA；换叶子证书不用发新版 App，但换 CA 要发。

## 3. 买一个域名

- 价格：Verisign 从 2026-11-01 起，`.com` 的新注册和续费都是每年 **$10.97**（注册局批发价）。
  来源：<https://itp.cdn.icann.org/en/files/registry-agreements/com/com-fees-01-11-2026-en.pdf>
  Cloudflare Registrar 声明「does not mark up domain prices at all」，所以实际年费接近这个数。其他注册商的零售价通常更高，本次没有逐家核实。
  来源：<https://www.cloudflare.com/products/registrar/>
  如果 DNS 放在 Route 53，托管区每月 $0.50，标准查询每百万次 $0.40。
  来源：<https://aws.amazon.com/route53/pricing/>
- 备案：《非经营性互联网信息服务备案管理办法》第二条和第五条约束的是「在中华人民共和国境内提供非经营性互联网信息服务」，第五条还明确包括「仅能通过互联网IP地址访问的网站」，所以用不用域名不影响是否需要备案。第十八条通过境内接入服务提供者执行这一要求。
  来源：<https://www.miit.gov.cn/gyhxxhb/jgsj/cyzcyfgs/bmgz/xxtxl/art/2024/art_84a0cfa0ebd049bbbe751dca9a008e56.html>
  接入商的解释是「备案要求以域名是否解析到中国内地服务器为准」，香港和海外服务器「无需备案」。同一页还说，如果网站在内地可以访问，要在 30 天内做公安联网备案，但这是接入商的说法，不是法规原文。本服务不是对外公开的网站，只给机主自己的两台**设备**做信令。
  来源：<https://help.aliyun.com/zh/icp-filing/new-website-process>
  **结论：EC2 在 AWS 海外区域，不需要 ICP 备案。**
- 好处：可以用 DNS-01 校验（不需要开 80 或 443 入站端口），可以签 45 或 90 天的证书，可以换 IP 而不用改 App。客户端会发 SNI，443 能按 SNI 和 xray 共用（见第 4 节）。
- 注意：SNI 和 DNS 查询都是明文，域名会被路径上的设备看到。在中国大陆网络环境下，按域名过滤的风险和按 IP 过滤的风险是什么关系，本次**没有找到一手资料**，不作结论。

## 4. 443 被 xray 占用时的端口安排

- **方案 A：Go 服务换一个端口（推荐）。** 例如 `:9443`，打开对应的安全组规则，App 内置 `https://<EIP>:9443`。HTTPS 和 WSS 用任何端口都可以，只有 ACME 校验对端口有要求（http-01 固定 80）。不用动 xray。
- **方案 B：在 443 上按 SNI 分流。**
  - 用 IP 连接时**根本没有 SNI**：RFC 6066 第 3 节「Literal IPv4 and IPv6 addresses are not permitted in "HostName"」，Go 这边对应的是 `ClientHelloInfo.ServerName`「is only set if the client is using SNI」。
    来源：<https://www.rfc-editor.org/rfc/rfc6066.html>，<https://pkg.go.dev/crypto/tls#ClientHelloInfo>
  - nginx `stream` 加 `ssl_preread` 可以在**不终止 TLS** 的情况下读出 `$ssl_preread_server_name`，再用 `map` 选上游。没有 SNI 的连接会落到 `default`。也就是说，可以把 xray 用的 SNI 指给 xray，`default` 指给 Go 服务。但这要把 xray 挪到内部端口，由 nginx 接管 443。
    来源：<https://nginx.org/en/docs/stream/ngx_stream_ssl_preread_module.html>
  - Xray 自带的 fallbacks 只能用在 VLESS/Trojan 的 TCP+TLS 上，并且是**先由 xray 终止 TLS**，再把解密后的流量转给 `dest`。这样 Go 服务的证书就得交给 xray，Go 服务收到的是明文，等于由 xray 代管 TLS。按 `name`（SNI）匹配，对用 IP 连接的客户端也没有用。
    来源：<https://xtls.github.io/en/config/features/fallback.html>
  - 结论：没有域名时，SNI 分流只能做成「无 SNI 的连接都给 Go 服务」，收益只是省一个端口，代价是改动现在能用的代理链路，还会把所有无 SNI 的扫描流量引到 Go 服务。**不推荐。** 等以后买了域名，客户端会发 SNI，再考虑 nginx `ssl_preread` 分流才有意义。

## 推荐

| 做法 | 安全性 | 续期运维 | App 代码影响 | 结论 |
| --- | --- | --- | --- | --- |
| LE IP 证书 + Go 换端口 | 公共信任，6 天短证书 | 80 对外开放，约 3 天自动续期，要加告警 | 几乎没有 | **首选** |
| 私有 CA + 固定 | 最窄，不依赖公共 CA | 不需要开端口，手动签发和轮换 | 要写校验回调，管理台浏览器要信任 CA | 80 开不了时的备选 |
| 买域名 | 公共信任 | DNS-01，不需要入站端口，45 或 90 天 | 没有 | 长期最省心，每年约 $11，不需要备案 |
| 443 上按 SNI 分流 | 和证书方案一样 | 要改 xray 部署 | 没有 | 没有域名时不推荐 |

给「Go 服务部署在哪、App 怎么得到地址」那张票的建议：

1. Go 服务在 EC2 上监听一个空闲端口（不动 xray 的 443、8443 和 openvpn 的 1194/udp）。App 在构建时内置 `https://<EIP>:<端口>`。
2. 上机确认 80/tcp 空闲后，用 certbot ≥ 5.4（webroot 或 standalone）或 lego 签 `shortlived` IP 证书，配好 deploy hook 和失败告警。Go 服务通过 `GetCertificate` 热加载证书。
3. 签出第一张正式证书后，先用现有 `SignalingSocket` 在 macOS 15 上验证连接，再写进 App。
4. 如果 80 不能对外开放，或者验证不通过，就改用私有 CA + `sec_protocol_options_set_verify_block` 固定 CA 公钥。如果愿意每年花约 $11，直接买域名加 DNS-01 更省事，也不需要备案。

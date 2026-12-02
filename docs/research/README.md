# 调研文档

这里的文档是 2026-11-26 做决定之前的调研记录，内容停在调研当天，不随代码更新。其中一些前提后来变了（例如仓库已经公开、Go 服务已经有域名），现在的做法以 `docs/adr/` 里的决定为准。

| 调研 | 工单 | 后来的决定 |
| --- | --- | --- |
| [在现有 EC2 上运行 Go 服务和 coturn 的可行性与成本](ec2-go-coturn-cost.md) | DKS-139 | [ADR 0003](../adr/0003-public-go-service-with-builtin-domain.md) |
| [没有域名时 App 如何安全连接固定 IP 上的 Go 服务](ip-tls-without-domain.md) | DKS-138 | [ADR 0003](../adr/0003-public-go-service-with-builtin-domain.md)：改用域名 |
| [macOS App 自动更新方案](macos-auto-update.md) | DKS-141 | [ADR 0007](../adr/0007-sparkle-updates-on-github-releases.md)：更新包放 GitHub Releases |
| [对外分发 macOS App 的签名、公证与打包](macos-distribution.md) | DKS-140 | [ADR 0007](../adr/0007-sparkle-updates-on-github-releases.md)：先用 Apple Development 签名，Developer ID 见 DKS-523 |

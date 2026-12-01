# App 图标

- `Host.svg`、`Controller.svg`：两个 App 图标的母版，1024×1024 画布，按 macOS 模板留出透明边缘（主体 824×824）。
- `Host-16.svg`、`Host-32.svg`、`Controller-16.svg`、`Controller-32.svg`：16 px 和 32 px 两个尺寸的逐像素微调版，边缘都对齐整像素。生成脚本在这两个尺寸优先用它们，其余尺寸用母版。`Controller-32.svg` 里的光标是逐像素画的（白色箭头加深色描边），母版里的光标缩到 32 px 只剩几个像素，认不出来。
- `HostMenuBar.svg`：主机菜单栏的模板图标，18 pt，单色（只看透明度）。`HostMenuBar-18.svg` 是 @1x 的逐像素微调版。连接中、会话中、出错这几种状态的彩色小标记由 `macOS/Host/HostMenuBarImage.swift` 里的代码叠加，不另外出图；标记的边缘都在整点上，@1x 和 @2x 都清楚，每种状态的图只生成一次（DKS-529）。

改了任何一个 SVG 以后，在仓库根目录运行 `python3 scripts/generate_app_icons.py`，同时提交 SVG 和对应的 `Assets.xcassets` 改动。改母版时，记得一起检查 16 px 和 32 px 的微调版是否需要跟着改。

脚本首次运行时会下载固定版本的 resvg 并核对 SHA-256，保存在 `.cache/downloads/`（设了 `MAC_DESKTOP_DOWNLOAD_CACHE` 就放在那个目录，CI 用的是 runner 的 `_tool` 目录）。缓存里已有且校验和对得上时不再联网；下载失败会隔几秒重试 3 次。运行 `python3 scripts/generate_app_icons.py --check` 可比对重新生成的文件与仓库里的资源。

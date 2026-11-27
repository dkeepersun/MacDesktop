# App 图标

修改 `Host.svg` 或 `Controller.svg`，保留正方形画布和透明边缘。在仓库根目录运行 `python3 scripts/generate_app_icons.py`，同时提交 SVG 和对应的 `Assets.xcassets` 改动。

脚本首次运行时会下载并校验固定版本的 resvg，保存在 `.cache/app-icons/`。运行 `python3 scripts/generate_app_icons.py --check` 可比对重新生成的文件与仓库里的资源。

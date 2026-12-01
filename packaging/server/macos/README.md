# MacDesktop Go 服务（macOS 通用版）

这个包里是 MacDesktop 的 Go 服务，Apple 芯片和 Intel 的 Mac 都能用。它负责信令和管理台，适合在局域网的 Mac mini 上自己跑一个。正式的 Go 服务和 coturn 部署在 Linux 上，见 linux 包。

```text
bin/mac-desktop-server   Go 服务（arm64 + x86_64 通用二进制）
install.sh               安装或升级成当前账号的 LaunchAgent，登录后自动启动
uninstall.sh             停止并移除 LaunchAgent 和二进制，保留数据和日志
VERSION                  版本号和构建号
LICENSE
```

## 直接运行

```bash
bin/mac-desktop-server --version
bin/mac-desktop-server --help
MAC_DESKTOP_DATA_DIR="$PWD/data" bin/mac-desktop-server -listen :8080
```

不设 `MAC_DESKTOP_DATA_DIR` 时，账号和设备只存在内存里，退出就没了。浏览器打开 `http://<这台 Mac 的局域网地址>:8080/` 进入管理台。

从浏览器下载的包，第一次运行二进制时 macOS 可能拦下它。在「系统设置 › 隐私与安全性」里点「仍要打开」，或者先运行 `xattr -dr com.apple.quarantine .`。

## 安装（开机自启）

登录到要运行 Go 服务的 macOS 账号，在解压出的目录里运行：

```bash
./install.sh
launchctl print "gui/$(id -u)/com.dkeepersun.macdesktop.server"
```

- 二进制装到 `~/Library/Application Support/mac-desktop-server/`，由 LaunchAgent `com.dkeepersun.macdesktop.server` 在登录时启动并保持运行。
- 默认监听 TCP 8080。日志写到 `~/Library/Logs/mac-desktop-server.log`。
- 安装脚本最后显示管理台的地址。用用户名 `admin`、初始密码 `123qwe` 登录，先改密码，再给每个使用者建账号。

## 数据目录

管理员、账号、设备凭证和设备登记保存在 `~/Library/Application Support/mac-desktop-server/data/`（LaunchAgent 的环境变量 `MAC_DESKTOP_DATA_DIR`，权限 `0700`）。管理台「事件」页的事件日志在它下面的 `events/`，每天一个文件，Go 服务只留今天和之前 29 天的，每个文件最多 50 MB，其中登录失败最多占 20 MB。升级、卸载都不动这个目录。

## 升级

解压新版的包，在新目录里再运行一次 `./install.sh`。脚本替换二进制、重启服务，保留原来的启动参数和环境变量。新版起不来时，脚本自动恢复旧版。

## 回滚

保留上一版解压出的目录。要回到上一版时，在那个目录里运行 `./install.sh`。数据目录不会被改回去。

## 卸载

```bash
./uninstall.sh
```

停止并移除 LaunchAgent 和二进制，保留日志和数据目录。以后再安装时沿用原来的账号和设备。

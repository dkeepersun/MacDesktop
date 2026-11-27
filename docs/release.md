# 打包发布主机和控制端

`scripts/package.sh` 把主机和控制端分别打成 DMG。DMG 用 Developer ID 签名，经过 Apple 公证并装订公证票据。用户下载后双击 DMG，把 App 拖进「应用程序」就能打开，不会出现「无法验证开发者」的提示，也不需要自己签名。

服务器端（Go 服务和 coturn）跑在 Linux 上，不需要 Apple 签名，部署方法见 [deploy.md](deploy.md)。

## 产物

```text
dist/<版本>/MacDesktop-Host-<版本>.dmg        主机，装在被控的 Mac 上
dist/<版本>/MacDesktop-Controller-<版本>.dmg  控制端，装在操作的 Mac 上
dist/<版本>/SHA256SUMS
```

版本号取自 Xcode 工程的 `MARKETING_VERSION`。两个 App 版本必须一致。`dist/` 不进 Git。

## 一次性准备

以下几步只能由机主在 Apple 的网站和 Xcode 里完成。

1. **Apple Developer Program 付费会员**：团队 `Z55NXGS5PM` 需要是付费团队，每年 99 美元。免费的个人团队申请不到 Developer ID 证书。
2. **Developer ID Application 证书**：打开 Xcode > Settings > Accounts，选中团队，点 Manage Certificates，点 + 选择 Developer ID Application。需要 Account Holder 或 Admin 角色。证书会存进登录钥匙串。
3. **公证凭证**：先在 [account.apple.com](https://account.apple.com) 的「登录与安全」中创建一个 App 专用密码，然后在终端运行下面的命令，按提示粘贴这个密码。凭证存进钥匙串的 `mac-desktop-notary` 配置，以后不用再输。

```bash
xcrun notarytool store-credentials mac-desktop-notary --apple-id <你的 Apple ID> --team-id Z55NXGS5PM
```

如果要用别的配置名，运行脚本时设置 `NOTARY_PROFILE=<配置名>`。

## 发布一个版本

1. 在 Xcode 工程中把项目级的 `MARKETING_VERSION` 改成新版本号，同时把 `CURRENT_PROJECT_VERSION` 加一。脚本不会覆盖 `dist/` 下已经存在的同版本 DMG。
2. 在仓库根目录、Codex 沙盒以外运行：

```bash
scripts/package.sh
```

脚本先检查证书和公证凭证。缺哪一项，它会在开始构建之前报错，并给出补齐的办法。接着按顺序：

- 用 Release 配置归档两个 App，用 Developer ID 导出；
- 校验签名：团队、Developer ID 证书、Hardened Runtime，以及内嵌的 WebRTC.framework 已用本团队重新签名；
- 生成带「应用程序」快捷方式的 DMG，给 DMG 签名，提交公证并等待结果，然后装订票据；
- 用 Gatekeeper（`spctl`）检查 DMG 和其中的 App，结果都要显示 `source=Notarized Developer ID`。

公证一般需要几分钟。公证被拒时，脚本会打印 Apple 返回的日志，不产出任何 DMG。

不运行任何工具、只查看步骤：

```bash
scripts/package.sh --dry-run
```

## 本机试打包

没有 Developer ID 证书时，可以先用开发证书把整套流程跑一遍：

```bash
scripts/package.sh --development
```

产物在 `dist/<版本>-dev/`，用 Apple Development 签名，不提交公证。这种 DMG 只能用来检查打包流程，发到别的 Mac 下载后会被 Gatekeeper 拦下。

## 安装后用户仍要做的事

签名和公证解决的是「能不能打开」。屏幕录制、辅助功能和本地网络这些系统权限，任何安装包都无法预先授予，用户首次启动时仍要授权一次：

- 主机：屏幕录制、辅助功能、本地网络；
- 控制端：辅助功能（截获键盘）、本地网络。

两个 App 都有一键打开系统设置对应页面的按钮，并会检测授权结果。以后的版本只要继续用同一个团队的 Developer ID 签名、Bundle ID 不变，升级后已经授予的权限会保留。

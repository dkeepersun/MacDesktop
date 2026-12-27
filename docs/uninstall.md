# 卸载主机和控制端

两个 App 都能卸载自己（DKS-594）：

- 主机：菜单栏面板里的「卸载 MacDesktop Host…」。
- 控制端：App 菜单（「MacDesktop Controller」）里的「卸载 MacDesktop Controller…」。

先弹确认框，「取消」是默认按钮，回车和 Esc 都是取消，「卸载」是红字。确认后 App 依次：

1. 关掉自己的窗口，免得退出登录时窗口里闪一下登录界面；停掉已下载、等着安装的更新，免得 Sparkle 为了装它来退出 App（主机不再等「空闲 5 分钟」，控制端不再重启）。
2. 退出登录。主机走「退出登录」的同一流程：通知 Go 服务删掉分享码，然后断开，主机离线。控制端结束当前会话，忘掉别人分享的主机，然后断开。连不上 Go 服务时也照样卸载，主机的确认框会提前说明：这时分享码要等管理员在管理台移除这台主机后才失效。主机本来就没登录时，确认框说「这台 Mac 没有登录，跳过退出登录」。
3. 删掉下面清单里属于自己的每一项；某一项删不掉也继续删别的。
4. 最后把 App 自己移到废纸篓，然后直接退出，不再写诊断记录或偏好设置。

第 3、4 步的先后不能换：缓存文件夹里有 Sparkle 下载好的更新，Sparkle 的安装程序会在 App 退出后把它装到 App 原来的位置。先删缓存、再移走 App，就没有东西可以装回来（`AppUninstallTests` 锁住了这个顺序）。

有删不掉的东西时，退出前弹出提示，直接列出没删掉的每一项：文件和文件夹写完整路径，钥匙串条目和偏好设置写删除命令，都可以选中复制；「在访达中显示」会在访达里选中这些文件。提示关掉后，App 会把清单再删一遍，因为提示开着时系统可能又写出了窗口状态和网络缓存。

每个 App 只删自己的东西：卸载主机不碰控制端的钥匙串条目和偏好设置，反过来也一样。

## 清单

下面两张表是清理清单，和代码里的 `AppUninstall.items(for:)` 一一对应、顺序相同；`AppUninstallTests` 会比对两边，任何一边多一项或少一项测试都会失败。改清单时两边一起改。

`~` 是当前用户的个人文件夹。两个 App 都没有开沙盒，文件都直接在 `~/Library` 下。

### 主机（MacDesktop Host）

<!-- uninstall-items:host -->
| 位置 | 是什么 | 手动删除 |
| --- | --- | --- |
| `SMAppService.mainApp` | 开机自动启动的登录项 | 系统设置 › 通用 › 登录项与扩展，在「登录时打开」里移除 MacDesktop Host |
| `com.dkeepersun.macdesktop.host / deviceCredential` | 钥匙串：设备凭证 | `security delete-generic-password -s com.dkeepersun.macdesktop.host -a deviceCredential` |
| `com.dkeepersun.macdesktop.host / shareCode` | 钥匙串：主机自己的分享码 | `security delete-generic-password -s com.dkeepersun.macdesktop.host -a shareCode` |
| `~/Library/Preferences/com.dkeepersun.macdesktop.host.plist` | 偏好设置：安装 ID、主机名、Go 服务地址、登录项记录、Sparkle 的设置等 | `defaults delete com.dkeepersun.macdesktop.host` |
| `~/Library/Caches/com.dkeepersun.macdesktop.host` | 缓存：诊断用的输入日志和上次运行的 checkpoint（`DiagnosticDebugLog/`）、Sparkle 下载的更新、网络缓存 | `rm -rf ~/Library/Caches/com.dkeepersun.macdesktop.host` |
| `~/Library/HTTPStorages/com.dkeepersun.macdesktop.host` | 系统替 App 存的网络数据（HSTS 等） | `rm -rf ~/Library/HTTPStorages/com.dkeepersun.macdesktop.host` |
| `~/Library/HTTPStorages/com.dkeepersun.macdesktop.host.binarycookies` | 系统替 App 存的 Cookie | `rm -f ~/Library/HTTPStorages/com.dkeepersun.macdesktop.host.binarycookies` |
| `~/Library/Saved Application State/com.dkeepersun.macdesktop.host.savedState` | 系统保存的窗口状态 | `rm -rf ~/Library/Saved\ Application\ State/com.dkeepersun.macdesktop.host.savedState` |
| `~/Library/Application Support/com.dkeepersun.macdesktop.host` | 等待恢复的显示器分辨率（`DisplayModeRestore.json`）、等待补报的 Go 服务超时原因（`GoServiceTimeout.json`） | `rm -rf ~/Library/Application\ Support/com.dkeepersun.macdesktop.host` |
<!-- /uninstall-items:host -->

### 控制端（MacDesktop Controller）

<!-- uninstall-items:controller -->
| 位置 | 是什么 | 手动删除 |
| --- | --- | --- |
| `com.dkeepersun.macdesktop.controller / deviceCredential` | 钥匙串：设备凭证 | `security delete-generic-password -s com.dkeepersun.macdesktop.controller -a deviceCredential` |
| `com.dkeepersun.macdesktop.controller / shareCode` | 钥匙串：用分享码添加的别人的主机 | `security delete-generic-password -s com.dkeepersun.macdesktop.controller -a shareCode` |
| `~/Library/Preferences/com.dkeepersun.macdesktop.controller.plist` | 偏好设置：安装 ID、控制端名称、Go 服务地址、会话和键盘设置、连过的主机、窗口位置、Sparkle 的设置等 | `defaults delete com.dkeepersun.macdesktop.controller` |
| `~/Library/Caches/com.dkeepersun.macdesktop.controller` | 缓存：诊断用的输入日志和上次运行的 checkpoint（`DiagnosticDebugLog/`）、Sparkle 下载的更新、网络缓存 | `rm -rf ~/Library/Caches/com.dkeepersun.macdesktop.controller` |
| `~/Library/HTTPStorages/com.dkeepersun.macdesktop.controller` | 系统替 App 存的网络数据（HSTS 等） | `rm -rf ~/Library/HTTPStorages/com.dkeepersun.macdesktop.controller` |
| `~/Library/HTTPStorages/com.dkeepersun.macdesktop.controller.binarycookies` | 系统替 App 存的 Cookie | `rm -f ~/Library/HTTPStorages/com.dkeepersun.macdesktop.controller.binarycookies` |
| `~/Library/Saved Application State/com.dkeepersun.macdesktop.controller.savedState` | 系统保存的窗口状态 | `rm -rf ~/Library/Saved\ Application\ State/com.dkeepersun.macdesktop.controller.savedState` |
<!-- /uninstall-items:controller -->

## 不删的东西

- 收到的文件：默认在 `~/Downloads/远程桌面`，控制端可以在设置里换成别的文件夹。这些是用户的文件。
- 导出到桌面的诊断信息（`主机-…zip`、`控制端-…zip`）。
- 系统授权：屏幕录制、辅助功能（主机）和辅助功能（控制端），以及主机的通知设置。App 删不掉它们；确认框里有按钮直接打开「屏幕录制」和「辅助功能」设置页，在列表里选中 App 再点「−」。也可以在终端里运行 `tccutil reset All com.dkeepersun.macdesktop.host`（控制端换成 `com.dkeepersun.macdesktop.controller`）。
- 用 `.pkg` 安装时系统记下的安装收据。要删就运行 `sudo pkgutil --forget com.dkeepersun.macdesktop.host.pkg`（控制端是 `com.dkeepersun.macdesktop.controller.pkg`）。
- `~/Library/Logs`：两个 App 都不往这里写，日志在系统的统一日志里，由系统清理。崩溃报告（`~/Library/Logs/DiagnosticReports/MacDesktop *`）是系统写的，也留给系统。
- 系统的临时缓存（`getconf DARWIN_USER_CACHE_DIR` 下以 bundle ID 命名的文件夹，比如 Metal 着色器缓存），由系统清理。
- 访问密钥时代（DKS-266 之前）留下的钥匙串条目（账户 `accessKey`）：App 不再清理它（DKS-593），卸载也不处理；按 DKS-255 的人工项用 `security delete-generic-password -s com.dkeepersun.macdesktop.host -a accessKey`（控制端换成 `.controller`）手动删除。

## 手动卸载（App 打不开时）

1. 退出 App：主机在菜单栏面板里点「退出 MacDesktop Host」，控制端按 ⌘Q。
2. 主机：如果能在另一台设备上登录管理台，请管理员移除这台主机，让它的分享码失效。
3. 按上面两张表最后一列，逐项删除。偏好设置一定用 `defaults delete`，不要直接删 plist：系统的 `cfprefsd` 还缓存着它。
4. 把 `/Applications` 里的 `MacDesktop Host.app` 或 `MacDesktop Controller.app` 拖到废纸篓。
5. 在系统设置 › 隐私与安全性里，从「屏幕录制」和「辅助功能」的列表里移除 App。

## 检查有没有残留

```bash
defaults read com.dkeepersun.macdesktop.host                                     # 应该报 Domain … does not exist
security find-generic-password -s com.dkeepersun.macdesktop.host -a deviceCredential  # 应该报 could not be found
security find-generic-password -s com.dkeepersun.macdesktop.host -a shareCode         # 同上
ls -d ~/Library/{Caches,HTTPStorages,Application\ Support}/com.dkeepersun.macdesktop.host* \
      ~/Library/Saved\ Application\ State/com.dkeepersun.macdesktop.host*         # 应该都不存在
sudo sfltool dumpbtm | grep -i macdesktop                                         # 登录项里应该没有 MacDesktop Host
```

控制端把命令里的 `host` 换成 `controller`，最后一行不用查。

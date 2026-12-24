# iPad & iPhone Use

[English](README.md) · **简体中文**

https://github.com/user-attachments/assets/99855ebb-68da-4279-8422-30d2bf1a9a5f

让 Codex、Claude 等 AI 客户端通过 Mac 查看和操作 iPad、iPhone，你也可以在 Mac 上直接上手操作。移动设备无需安装 App，也无需开启开发者模式。

**[下载 Mac 安装包](https://github.com/qianfengXY/ipad-iphone-use/releases/download/v0.1.0-beta.6/iPad-iPhone-Use-arm64.dmg)** · [版本说明](https://github.com/qianfengXY/ipad-iphone-use/releases/tag/v0.1.0-beta.6)

需要 Apple 芯片 Mac、macOS 26 或更高版本和一条 USB 数据线。无需开发者账号或证书。

## 开始使用

App 默认跟随 Mac 的语言：Mac 设为中文时显示中文，其他情况显示英文。首次设置时可以切换中文或英文，之后也能在 App 的菜单栏菜单「语言」里更改。

1. **安装**　打开下载的 DMG，把 App 拖入 `Applications`，再从「应用程序」打开。
2. **连接设备**　用数据线把 iPad 或 iPhone 接到 Mac，解锁设备并点「信任」。iPhone 还需在「设置 → 辅助功能 → 触控」里开启「辅助触控」。
3. **授权**　在 Mac 上点「启用设备服务」，在系统弹窗里允许蓝牙和摄像头。
4. **配对**　点「开始配对」，在设备的「设置 → 蓝牙」里选择这台 Mac，核对两边显示的配对码。之后点「登记并标定」，保持设备解锁，等预览画面出现。如果一直没有画面，退出 App 再打开一次。
5. **接入 AI**　在 Mac 菜单栏点 App 图标，选「接入 AI 客户端」，选择 Codex 或 Claude Desktop，确认后重启该客户端。其他支持 MCP 的客户端可从同一菜单复制配置。
6. **试一下**　在 AI 客户端新建对话，输入 **「请用 deviceuse 列出已连接的设备」**。

只向可信的客户端开放画面和控制权限。

> 试用版未获 Apple 公证。若 Mac 提示无法验证开发者，确认来源可信后，按 [Apple 说明](https://support.apple.com/zh-cn/102445) 在「系统设置 → 隐私与安全性」选择「仍要打开」。若提示有害或已损坏，请停止安装。

## 能做什么

- **AI 操作设备**　截图、识别文字、点按、拖动、滚动、输入文字、打开 App，可同时接入多台 iPad 和 iPhone。
- **控制台**　从菜单栏打开「控制台」，在 Mac 上实时查看设备画面，并显示每台设备当前由谁在操作。
- **直接操作**　在控制台打开「直接操作」，用 Mac 的鼠标和键盘操作设备。从画面四周的操作区向内拖动，可以回主屏幕、打开多任务、返回上一页和下拉通知中心。
- **录屏**　录制设备画面为 MP4，可选同时录下设备播放的声音。

旧服务名和命令 `ipaduse` 仍可用。

[安装说明](Resources/QuickStart.txt) · [MIT 许可证](LICENSE) · 源码构建需 Xcode 命令行工具，运行 `./scripts/package-mac.sh`。

内置的 Python 和 Expat 保留各自的许可证。iPad、iPhone、Mac 和 macOS 是 Apple Inc. 的商标。本项目由第三方独立开发。

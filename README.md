# iPad & iPhone Use

让 Codex 或 Claude Desktop 通过 Mac 查看和操作 iPad、iPhone。移动设备无需安装 App 或开启开发者模式。

**[下载 Mac 安装包](https://github.com/qianfengXY/ipad-iphone-use/releases/download/v0.1.0-beta.4/iPad-iPhone-Use-arm64.dmg)** · [版本说明](https://github.com/qianfengXY/ipad-iphone-use/releases/tag/v0.1.0-beta.4)

需要 Apple 芯片 Mac、macOS 26 或更高版本和一条 USB 数据线。无需开发者账号或证书。

## 开始使用

1. **安装**　打开 DMG，把 App 拖入 `Applications`，再从「应用程序」打开。
2. **连接**　接线并解锁设备，点「信任」。iPhone 还需在「设置 → 辅助功能 → 触控」开启「辅助触控」。在 Mac 上点「启用设备服务」，允许蓝牙和摄像头，按引导完成配对与标定。
3. **接入 AI**　在 Mac 菜单栏选「接入 AI 客户端」，选择 Codex 或 Claude Desktop，确认后重启客户端。其他 MCP 客户端可从同一菜单复制配置。

在新对话里输入 **「请用 ipaduse 列出已连接的设备」**。只向可信的客户端开放画面和控制权限。

> 试用版未获 Apple 公证。若 Mac 无法验证开发者，确认来源可信后，按 [Apple 说明](https://support.apple.com/zh-cn/102445) 在「系统设置 → 隐私与安全性」选择「仍要打开」。若提示有害或已损坏，请停止安装。

[安装说明](Resources/QuickStart.txt) · [MIT 许可证](LICENSE) · 源码构建需 Xcode 命令行工具，运行 `./scripts/package-mac.sh`。

内置的 Python 和 Expat 保留各自的许可证。iPad、iPhone、Mac 和 macOS 是 Apple Inc. 的商标。本项目由第三方独立开发。

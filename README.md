# iPad & iPhone Use

**English** · [简体中文](README.zh-CN.md)

https://github.com/user-attachments/assets/99855ebb-68da-4279-8422-30d2bf1a9a5f

Let Codex, Claude and other AI clients see and operate your iPad and iPhone from a Mac. You can also control them yourself, right from the Mac. Nothing to install on the device, and no Developer Mode needed.

**[Download for Mac](https://github.com/qianfengXY/ipad-iphone-use/releases/download/v0.1.0-beta.6/iPad-iPhone-Use-arm64.dmg)** · [Release notes](https://github.com/qianfengXY/ipad-iphone-use/releases/tag/v0.1.0-beta.6)

Requires a Mac with Apple silicon, macOS 26 or later, and a USB data cable. No developer account or certificate needed.

## Getting started

The app follows your Mac's language: Chinese if your Mac is set to Chinese, English otherwise. You can switch between English and Chinese on the first setup screen, or later from **Language** in the app's menu bar menu.

1. **Install.** Open the DMG, drag the app into `Applications`, then open it from there.
2. **Connect your device.** Plug the iPad or iPhone into the Mac with the data cable, unlock it and tap **Trust**. On iPhone, also turn on **Settings → Accessibility → Touch → AssistiveTouch**.
3. **Grant access.** On the Mac, click **Enable Device Service**, then allow Bluetooth and Camera when macOS asks.
4. **Pair.** Click **Start Pairing**. On the device, go to **Settings → Bluetooth**, choose this Mac, and check that the pairing code matches on both screens. Then click **Register and Calibrate** and keep the device unlocked until the preview appears. If it never does, quit the app and open it again.
5. **Connect your AI.** Click the app icon in the Mac menu bar, open **Connect AI Client**, choose Codex or Claude Desktop, confirm, then restart that client. For other MCP clients, copy the configuration from the same menu.
6. **Try it.** Start a new chat in your AI client and type **"Use deviceuse to list the connected devices."**

Only give screen and control access to clients you trust.

> This is a beta and is not notarized by Apple. If macOS says it cannot verify the developer, first make sure you trust the source, then follow [Apple's instructions](https://support.apple.com/en-us/102445) and choose **Open Anyway** in **System Settings → Privacy & Security**. If macOS says the app is damaged or will harm your computer, stop the installation.

## What it can do

- **AI control.** Take screenshots, read on-screen text, tap, drag, scroll, type and open apps. Several iPads and iPhones can be connected at once.
- **Console.** Choose **Console** from the menu bar to watch your devices live on the Mac and see who is controlling each one.
- **Direct control.** Turn on **Direct Control** in the Console to use your Mac's mouse and keyboard on the device. Drag inward from the area around the picture to go Home, open the App Switcher, go back or pull down Notification Center.
- **Screen recording.** Record the device screen as MP4, with the option to include the sound the device is playing.

The older service name and command, `ipaduse`, still work.

[Quick start](Resources/QuickStart.en.txt) · [MIT License](LICENSE) · To build from source, install the Xcode Command Line Tools and run `./scripts/package-mac.sh`.

The bundled Python and Expat keep their own licenses. iPad, iPhone, Mac and macOS are trademarks of Apple Inc. This is an independent third-party project.

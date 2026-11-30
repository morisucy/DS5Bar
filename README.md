# DS5Bar

DS5Bar 是 macOS 菜单栏里的 DualSense 工具，提供手柄电量、无线空置自动断开、灯效控制和硬件测试。

## 构建

安装 Xcode Command Line Tools（`xcode-select --install`），运行 `bash build.sh`。
将生成的 `dist/DS5Bar.app` 移到常用安装目录后打开。构建产物使用本地 ad-hoc 签名。
自动断开无线连接需要蓝牙权限。重新生成图标时，使用安装了 Pillow 的 Python 运行 `python3 make_icons.py`。

## 功能

- 菜单栏显示手柄电量和充电状态。
- 连接时显示浮窗。断开、非充电时电量降到 20% 或以下、以及从充电变为充满时发送 macOS 系统通知。首次运行请允许通知。
- 无线手柄空置达到设定时间后可自动断开。
- 调节灯条和静音键指示灯，在硬件测试窗口检查按键、摇杆和扳机输入。

## 平台

- **macOS** — 当前实现。应用声明最低支持 macOS 13。
- **Windows** — `windows/` 预留目录，待开发。

## 许可证

本项目采用 [MIT License](LICENSE)。

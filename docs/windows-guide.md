# Windows 原生桌面版指南（伢记 · `yaji-meeting`）

Windows 版原生桌面端（`windows-widget/`）基于 **.NET 8 WPF + Edge WebView2 + NAudio (WASAPI)** 构建，与 macOS 版保持一致的产品体验：

- **常驻桌面小组件卡片（248×138）**：自动适配 Windows 浅/深色主题，支持贴在桌面（不挡窗口）与悬浮置顶一键切换、状态呼吸灯、系统托盘图标与开机自启（写入当前用户 `HKCU\...\Run`，无需管理员权限）。
- **无边框融合顶栏主窗口**：支持右侧 396px 伴生窄栏 ↔ 1220×820 宽屏复盘一键切换、窗口置顶、顶栏拖拽与原生最小化/最大化/关闭按钮。
- **WASAPI 原生双路系统内录**：直接采集 **系统播放声音（腾讯会议/飞书对方）+ 麦克风（自己）**，**不需要虚拟声卡，也不需要屏幕录制权限**；内置 `IMMNotificationClient` 设备监听，蓝牙耳机切换或插拔耳机时自动无缝重连。
- **本地离线转写 + 可选 NVIDIA CUDA 加速 + 本地 MCP AI 接入**：FunASR 识别全程本地离线，若本机有 NVIDIA 显卡可直接启用 CUDA 提速；支持 Claude Desktop / Cursor / Codex 通过本地 `stdio` MCP 离线读取会议纪要与逐字稿。

---

## 一、推荐方式：直接下载一键安装包（免命令行 / 免装 Python & ffmpeg）

1. 前往仓库的 [Releases 页面](https://github.com/wyx-1998/yaji-meeting/releases) 或 **Actions → Windows CI & Desktop Build → Artifacts**，下载 **`YajiMeeting-Setup-0.8.2-win-x64.exe`**。
2. 双击运行安装向导（**无需管理员权限**，默认安装到 `%LOCALAPPDATA%\Programs\YajiMeeting`），内置：
   - `YajiMeeting.exe`（WPF + WebView2 + WASAPI 双路系统内录桌面端）
   - 独立 Python 3.11 + FunASR + PyTorch CPU + FastAPI 后端
   - 内置 `ffmpeg.exe` 与 `ffprobe.exe`
3. 安装完成立即启动桌面小组件；个人配置、会议录音/纪要和离线模型会自动保存在 `%LOCALAPPDATA%\YajiMeeting\`，**后续覆盖升级或卸载都不会丢失会议数据**。

> 如需在自己 Windows 电脑上重新打包安装包，运行：
> ```powershell
> powershell -ExecutionPolicy Bypass -File .\scripts\windows\package_installer.ps1
> ```

---

## 二、开发者源码部署（适合开启 NVIDIA CUDA 显卡加速）

确保 Windows 10 / 11 已安装：
1. **Git for Windows**（含 Git LFS）：`winget install Git.Git`
2. **ffmpeg**：`winget install Gyan.FFmpeg`（或把 `ffmpeg.exe` 与 `ffprobe.exe` 放进项目 `bin\` 目录）
3. **Edge WebView2 Runtime**：Windows 11 与新版 Windows 10 已内置；如提示缺失可运行 `winget install Microsoft.EdgeWebView2Runtime`

在 PowerShell 中克隆并一键初始化 Python 环境与离线模型：

```powershell
git clone https://github.com/wyx-1998/yaji-meeting.git
cd yaji-meeting

# CPU 通用版：
powershell -ExecutionPolicy Bypass -File .\scripts\windows\setup.ps1

# 如果有 NVIDIA 独显（推荐，转写与说话人分离速度提升数倍）：
powershell -ExecutionPolicy Bypass -File .\scripts\windows\setup.ps1 -Cuda cu124
```

---

## 二、获取或编译 Windows 桌面客户端（`YajiMeeting.exe`）

### 方式 A：直接下载 GitHub Actions 云端自动编译的绿色包（无需在本机装 .NET SDK）
1. 打开仓库 GitHub 页面的 **Actions → Windows CI & Desktop Build**（工作流定义见 [.github/workflows/windows.yml](../.github/workflows/windows.yml)）。
2. 点最新一次成功构建，下载 Artifact **`YajiMeeting-win-x64`**。
3. 解压 `YajiMeeting.exe` 到项目的 `dist\YajiMeeting\` 目录（或任意位置并设置环境变量 `YAJI_PROJECT_DIR` 指向项目目录），双击即可运行。

### 方式 B：在 Windows 本机自行编译
1. 安装 .NET 8 SDK：`winget install Microsoft.DotNet.SDK.8`
2. 一键编译并启动：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\windows\build_widget.ps1 -Launch
```

> 仅想先在浏览器体验、不装桌面组件时，也可直接双击 `scripts\windows\start_yaji.bat`。

---

## 三、音频与权限注意事项

- **系统声音（腾讯会议 / 飞书对方）**：使用 Windows 原生 WASAPI Loopback，**无需任何权限弹窗**，开箱即用。
- **麦克风权限**：若点击「开始记录」提示麦克风访问被拒绝，点击提示条右侧按钮会直接打开 `设置 → 隐私和安全性 → 麦克风`，开启「允许桌面应用访问你的麦克风」后重试即可。
- **远程测试提醒**：如果你通过 Mac 远程连 Windows 台式机测试音频内录，请使用 **向日葵 / RustDesk / Parsec / ToDesk** 等抓取物理声卡的远控工具；不要用默认 Windows RDP（RDP 会接管声卡为虚拟远程音频）。

---

## 四、Mac ↔ Windows 互通建议

- **代码开发同步**：两台机器各自 `git clone` 仓库，`.gitignore` 已隔离 `config.yaml`、`.env`、`data/`、`models/`、`logs/`，互不冲突。
- **会议数据与 MCP 共用**：用 **Syncthing** 双向同步两台机器的 `data/` 目录即可（不要同步 `models/` 和 `logs/`）；同步后两台机器各自的本地 MCP 都能离线读取全部历史会议。

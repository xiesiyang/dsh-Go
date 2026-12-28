# 在 WSL 中打包 DSH Go Windows x64 版

在 WSL 的仓库根目录运行。**不需要 GitHub Actions，也不用先提交或推送。** WSL 负责准备源码、安装向导图片和校验文件，Windows 负责用 Flutter、MSVC 编译 Release，并用 Inno Setup 制作安装包。只有 Linux Flutter 的机器不能完成这条构建链。

## 第一次准备

1. 使用 Windows 10/11 x64 和 WSL 2（例如 Ubuntu 24.04），保留 Windows 互操作。WSL 需要 Bash、Git、GNU tar、Python 3 和 coreutils。用 Git 在 WSL 中检出完整仓库，包括 `vscode-web/`，不要只复制 `app/` 或下载无 Git 索引的源码 ZIP。
2. Windows 安装 [Git for Windows](https://git-scm.com/download/win) 和 [Windows Flutter SDK](https://docs.flutter.dev/install/archive)。版本对齐 [Windows 工作流](../../.github/workflows/windows-desktop.yml) 的 `FLUTTER_VERSION`，当前为 **3.47.7 stable**。把 SDK 解压到可写的短路径，例如 `D:\Tools\flutter`。确保 Windows 能找到 `flutter.bat`，或打包时指定 `--flutter`。
3. 在 Visual Studio Installer 中安装 **VS 2022 或 Build Tools 2022** 的「使用 C++ 的桌面开发」工作负载。确认已选 MSVC v143 x64/x86、C++ CMake 工具、Windows 10/11 SDK，以及单个组件 **适用于最新 v143 生成工具的 C++ ATL (x86 和 x64)**。只装 VS Code 不够。
4. 要生成安装包，安装 [Inno Setup 6](https://jrsoftware.org/isdl.php) 最新 6.x，保留语言文件。只要 ZIP 可跳过。运行应用的电脑还需要 [WebView2 Runtime](https://developer.microsoft.com/microsoft-edge/webview2/)。不需要另装 Windows Python、Node.js 或自行构建 Code - OSS。

先在 **Windows PowerShell** 检查工具链，关注 Windows、Visual Studio 和 Windows 桌面设备，Android 工具链不是前置条件：

```powershell
Get-Command git.exe, tar.exe, flutter.bat
flutter.bat --version
flutter.bat doctor -v
flutter.bat precache --windows
flutter.bat devices
```

首次构建需要 **Windows 侧**能访问 Flutter 资源、pub.dev、NuGet、GitHub Releases 和 nodejs.org。WSL 能联网不代表 Windows 的 Dart、CMake 和 PowerShell 也能联网。脚本不安装系统组件、不改注册表或永久环境变量。

## 构建与验收

回到 **WSL** 仓库根目录：

```bash
git status --short
bash "tooling/build-windows-from-wsl.sh" --dry-run
bash "tooling/build-windows-from-wsl.sh"
```

- 预检只检查入口、工具路径、版本参数和 Code - OSS 主文件哈希，打印编译命令，不创建工作区、不下载依赖。SDK、ATL、写权限和网络要到实际构建才会验证。
- 复制的是 **Git 已跟踪的普通文件在磁盘上的当前内容**，包括未提交修改；跳过已删除文件、符号链接和未跟踪文件。检查 `git status` 中的 `??`，新源码或资源须先纳入 Git 跟踪。脚本不暂存或提交任何文件。
- 每次在 `%USERPROFILE%\dsh-build\<时间戳-进程号>\src` 重新编译，不混用 WSL 的生成物、旧 Release 或 CMake 缓存。工作区保留便于排错，每次会占用数 GB；确认不再需要后可自行清理旧时间戳目录，保留同级 `cache`。不要并行使用同一缓存。
- 默认输出到 `%USERPROFILE%\Downloads\DSH-Go-<时间戳-进程号>`，以最后一行 `Built:` 为准。文件名是 `dsh-go-windows-x64-<版本>-setup.exe`、`dsh-go-windows-x64-<版本>.zip` 和各自的 `.sha256`。版本来自 `app/pubspec.yaml`，占位构建号 `+1` 自动替换为 UTC+8 分钟编号。

在 WSL 进入打印的 `Output:` 目录，运行 `sha256sum -c -- *.sha256`。两项都应显示 `OK`。安装测试运行 `-setup.exe`；便携测试要先完整解压 ZIP，再运行 `dsh_go.exe`，不能只复制主程序。检查能否打开工作台、启动本地主机。校验值只用于核对文件内容，不等同于代码签名。

## 常用参数

工作区和输出目录使用本机 Windows 盘上的绝对路径，可写成 `/mnt/d/...` 或带引号的 Windows 路径。工作区推荐短的 NTFS 路径，确保 Windows 编译进程也能写。指定的输出目录如已有同名产物，脚本会拒绝覆盖。

```bash
bash "tooling/build-windows-from-wsl.sh" --work-root "/mnt/d/dsh-build" \
  --flutter "/mnt/d/Tools/flutter/bin/flutter.bat" \
  --iscc "/mnt/c/Program Files (x86)/Inno Setup 6/ISCC.exe" \
  --out "/mnt/d/dist/$(date +%Y%m%d-%H%M%S)"
```

| 参数 | 用途 |
|---|---|
| `--no-installer` / `--no-zip` | 分别只生成 ZIP / 只生成安装包，不能同时使用 |
| `--entry integration_test/desktop_real.dart` | 相对 `app/` 指定测试入口，只生成带 `-entry` 的 ZIP，不用于发布 |
| `--build-name X.Y.Z` / `--build-number N` | 覆盖版本名或构建号，通常省略 |
| `--offline-pub` | 仅让 Pub 离线解析，不代表整个构建不需要网络 |

## 缓存与故障排查

默认联网运行 `flutter pub get --enforce-lockfile`，使用与锁文件一致的 `https://pub.dev`。同一个 `--work-root` 下会复用 `cache/pub` 和校验过的 Node ZIP。第一次成功后，可用下面的命令跳过 Pub 联网；不要在空缓存上这样做：

```bash
bash "tooling/build-windows-from-wsl.sh" --work-root "/mnt/d/dsh-build" --offline-pub
```

网络受限时，只使用可信、版本一致的缓存。下列路径都相对于所选工作根目录，不是仓库路径：

| 路径 | 来源 |
|---|---|
| `cache/pub/` | 相同锁文件的 Pub 缓存，包括 `hosted/pub.dev` 和 `hosted-hashes/pub.dev`。WebRTC 的 Windows ZIP 位于相应 `flutter_webrtc-*/third_party/downloads/` |
| `cache/node-v<版本>-win-x64.zip` | Node 官方发行包，版本和 SHA-256 见 [build-desktop.ps1](../../tooling/build-desktop.ps1) |
| `cache/webview2.nupkg` | 可选：将 [webview2.cmake](../../app/windows/runner/webview2.cmake) 指定的原始 NuGet 包以此名称存放，CMake 仍会校验哈希 |
| `cache/hooks/` | 可选：从同版本成功构建的 `src/app/.dart_tool/hooks_runner/shared/` 复用 SQLite 下载缓存，目录结构为 `hooks/sqlite3/build/download-…/sqlite3.dll` |
| `cache/atl/` | 可选：未安装 ATL 时使用匹配 MSVC 的官方 ATL 文件，须有 `include/atlstr.h` 和 `lib/x64/atls.lib`。新机优先用 VS Installer 安装 |

| 现象 | 处理 |
|---|---|
| 找不到 PowerShell、tar.exe 或 Flutter | 检查 WSL 的 Windows 互操作；确认 Windows PowerShell 中能找到工具。不要传 Linux 版 Flutter。找不到 ISCC 时指定 `--iscc` 或只构建 ZIP |
| `Access denied`、`PathAccessException`、`MSB6003` | 用 `--work-root` 换到 Windows 进程可写的本地盘。WSL 能写不代表 Dart 能写。构建进程会单独设置 TEMP、TMP、Pub 缓存并关闭 Flutter 遥测 |
| `Building with plugins requires symlink support` | 若接着输出 `linked` 并继续编译，这是预期的目录联接回退；Windows、Linux 两组插件都要准备。若中止，先看 Pub 错误和磁盘是否支持目录联接 |
| 缺 `atlstr.h` / `ucrtd.lib` | 分别检查 ATL / Windows SDK。工作区的 `Directory.Build.props` 会在标准 SDK 目录存在时指定 UCRT 根目录，不需要改系统注册表 |
| WebRTC 报 `__atomic_load_n` 等编译错误 | 先解决前面的 SDK 或编译器检测错误，再从 WSL 入口重跑，避免复用失败的 CMake 配置 |
| 锁文件校验失败或离线找不到包 | 对齐 Flutter 版本，去掉 `--offline-pub` 重试，检查 Windows 网络；不要靠删除锁文件解决 |

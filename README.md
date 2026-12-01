# 视频下载面板 · Video Downloader Panel

一个跑在 Windows 上的本地图形化下载面板：粘贴链接、排队、自动合成画面与声音。基于 `yt-dlp` + `ffmpeg`，界面用 PowerShell + WinForms 写成，不需要额外安装 Python 环境。

A minimal Windows GUI wrapper around `yt-dlp` + `ffmpeg` for batch downloading videos with quality selection and automatic muxing. Written in PowerShell + WinForms — no Python required.

> 请只下载你有权观看的内容，仅供个人留存，请勿传播或商用。
> Only download content you have the right to access, for personal use only.

---

## 功能

- 批量粘贴多个链接，排队并发下载（并发数可调）
- 两档清晰度：高清（MKV，画面+声音无损合流）/ 标清（MP4）
- 实时进度输出，完成后文件落在 `downloads/`
- 自动探测本机代理端口，启动与每次下载前都会检测通道是否连通，界面右上角用红绿灯显示
- 从剪贴板一键更新 Cookie，规避新版 Chrome 加密 Cookie 读不出来的问题
- 启动时自动检查并更新 `yt-dlp`

## 准备工作

先把仓库克隆或下载到本地，然后补齐三个依赖文件（都放在**同一个文件夹**里）。

### 方式一：一键安装（推荐）

双击 **`安装依赖.bat`**。脚本会先列出三个依赖、当前是否就绪、各自的官方下载地址，然后让你选：

- 按 `Y` —— 自动下载并放到面板目录，装完还会逐项自检能不能运行；
- 按 `N` —— 只打印官方地址，你自己去官网下载，下好丢进同一个文件夹。

已存在的文件会自动跳过，不会重复下载。也可以带参数：`安装依赖.bat -All`（全自动）、`安装依赖.bat -Only ffmpeg`（只装一项）。

> 国内直连 GitHub 经常很慢或中断，建议先打开你的加速工具再运行脚本。

### 方式二：手动下载

| 文件 | 作用 | 获取方式 |
| --- | --- | --- |
| `yt-dlp.exe` | 真正去抓视频的引擎 | [GitHub Releases 直链](https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe) |
| `ffmpeg.exe` | 把画面和声音合成一个文件 | [gyan.dev essentials 包](https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip)，或 [BtbN 构建版](https://github.com/BtbN/FFmpeg-Builds/releases)。解压后只取其中的 `bin\ffmpeg.exe` |
| `deno.exe` | 解析 YouTube 的 JS 验证题，缺了往往只能下到低画质 | [deno-x86_64-pc-windows-msvc.zip](https://github.com/denoland/deno/releases/latest/download/deno-x86_64-pc-windows-msvc.zip)，解压即得，或从 [deno.com](https://deno.com) 装完整版 |

另外两件事：

1. **能连上 YouTube 的网络环境**——软件不提供，需要你自己的加速工具。
2. **你自己的登录 Cookie**——软件不带任何账号，见下节。

## 使用

1. 双击 `启动下载面板.bat`，弹出面板。
2. 把视频网址贴进顶部文本框，一行一个。
3. 选清晰度、设并发数（网速一般建议 2～3，卡就降到 1）。
4. 点「开始下载」，进度在下方滚动；下完的文件在 `downloads/` 里。

### 更新登录 Cookie

1. 浏览器装 `Get cookies.txt` 类插件（**只从浏览器官方商店安装**，这类插件仿冒很多）。
2. 打开已登录的 YouTube，导出 Cookie 并复制。
3. 回到面板点「从剪贴板更新 Cookie」。

面板不提供"从浏览器直接读取 Cookie"，因为新版 Chrome 已加密该数据，多数工具读不出来。

## 文件说明

```
启动下载面板.bat    启动入口
安装依赖.bat        双击一键下载三个依赖（交互式，可选自动或只给地址）
InstallDeps.ps1     依赖安装脚本本体
Downloader.ps1      主程序（面板逻辑、下载调度、代理探测）
使用说明.txt         面向非技术用户的图文说明
下载视频方法.png     操作截图
谷歌浏览器插件/      离线安装的 Cookie 导出插件
```

`cookies.txt`、`downloads/`、`logs/`、`*.exe` 均为运行时生成或本地依赖，已被 `.gitignore` 排除，不会进入版本库。

## 排错

| 现象 | 处理 |
| --- | --- |
| 一点下载就失败，日志全是红字 | 看右上角「加速通道」是否绿色，红色说明代理未开启 |
| 提示没有权限 / 需要登录 | Cookie 过期，重新从剪贴板更新一次 |
| 下载出来的画质很糊 | 缺 `deno`，或 `yt-dlp` 版本过旧（面板启动会自动更新） |
| 下载慢或卡住 | 把并发数调小，停止后重试 |
| 窗口一闪就消失 | 多半被杀毒软件拦截，把整个文件夹加入信任名单 |
| `安装依赖.bat` 卡住或失败 | 直连 GitHub 往往只有几十 KB/s；打开加速工具后重跑，脚本会自动走本地代理端口并逐条线路重试 |

## License

[MIT](LICENSE)

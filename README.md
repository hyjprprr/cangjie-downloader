<p align="center">
  <img src="assets/icons/cjdl.png" width="96" alt="CangjieDL" />
</p>

<h1 align="center">仓颉下载器 · CangjieDL</h1>

<p align="center">使用仓颉语言与 cj-tauri 构建的 Windows 多线程下载工具</p>

<p align="center">
  <a href="https://gitcode.com/Nyaquqi/CangjieDL">GitCode 仓库</a> ·
  <a href="LICENSE">Apache-2.0 License</a>
</p>

---

## 简介

CangjieDL 是一个面向 Windows 桌面的下载管理器，界面基于 WebView2，下载引擎、任务调度、配置持久化与 IPC 命令全部由仓颉语言实现。支持 HTTP/HTTPS 多连接分段下载、FTP 登录下载与磁力/BitTorrent 下载，提供断点续传、全局限速、系统托盘和单文件分发。

界面采用无边框自绘标题栏，包含任务总览、实时速度曲线、分片/连接详情、搜索筛选、深色/浅色主题与设置页。

## 功能特性

### 下载协议

| 协议 | 能力 |
| --- | --- |
| HTTP / HTTPS | Range 多连接分段、自动重定向、断点续传、单流回退 |
| FTP | 用户名/密码登录、PASV 被动模式、SIZE 获取大小、REST 断点续传 |
| 磁力 / BitTorrent | 内置 aria2c、元数据解析、多文件任务、断点续传、暂停/继续 |

### 任务管理

- 一次粘贴多条链接批量创建任务，自动识别协议
- 任务列表按全部/下载中/已完成/已暂停/协议过滤，支持关键字搜索
- 按添加时间或进度排序
- 暂停、继续、删除任务；已完成任务可打开所在文件夹
- 右侧详情面板展示分片线程、活动连接、速度、剩余时间、保存路径与来源
- 实时下载速度曲线与全局统计

### 续传与稳定性

- HTTP 每个分片独立记录进度，重启后按分片续传
- FTP 使用 `REST` 命令从已下载偏移继续
- 任务状态定期写入磁盘，应用异常退出后可恢复
- 启动时自动继续上次处于“下载中”的任务，手动暂停的任务保持暂停

### 效率与配置

- 全局下载限速（MB/s），HTTP/FTP 线程通过共享令牌窗口节流，aria2 任务通过 RPC 调整全局参数
- 默认下载目录可配置，并在新建任务时自动带入
- 关闭按钮行为可配置：询问、最小化到通知区域、直接退出
- 开机自动启动可配置：写入当前用户的 Run 项，登录后以 `--background` 参数启动，不显示主窗口、仅保留通知区域图标
- 资源嗅探：输入网页地址后由隐藏的 WebView2 加载并监听真实网络请求，按“资源格式池”筛选可下载资源，结果可单个或批量加入下载
- 资源格式池内置常见音视频、压缩包、镜像、文档与安装包，支持增删扩展名和恢复默认
- 系统托盘菜单：显示主窗口、退出应用
- 单实例运行，重复启动不会产生多个进程
- Per-Monitor V2 DPI 适配、边缘拖拽缩放、双击标题栏最大化/还原

## 界面

- **左侧导航**：任务状态与协议分类、资源嗅探入口、下载目录信息、主题切换、设置入口
- **主区域**：实时速度图表、活动连接/已完成任务/限速统计、任务列表
- **资源嗅探**：输入网页地址后台嗅探，按格式池筛出资源并支持单个/批量下载
- **右侧详情**：环形进度、分片状态、活动连接速度、任务元数据
- **新建任务弹窗**：多链接输入、协议识别、保存位置、线程数
- **设置/关于**：通用、下载速度、资源嗅探、关于四个页签；关于页展示支持协议、第三方组件与项目地址

## 快速开始

### 直接运行

执行 `pack.bat` 完成单文件构建后，产物位于：

```text
dist-single/CangjieDL.exe
```

双击即可运行。首次运行会把 aria2c、图标等随包资源释放到：

```text
%LOCALAPPDATA%\CangjieDL\runtime\
```

Windows 10/11 通常已自带 Microsoft Edge WebView2 Runtime；若应用无法显示界面，请安装 WebView2 Runtime。

### 从源码运行

1. 安装仓颉 SDK、stdx、WebView2 SDK 与 MinGW-w64（路径见下方“构建环境”）。
2. 修改 `run.bat` 顶部的环境变量为本机路径，或在终端中自行设置。
3. 执行：

```bat
run.bat
```

等价命令：

```bash
node scripts/build-ui.js
npx cj-tauri run
```

`scripts/build-ui.js` 会把 `ui-src/` 下的 HTML/CSS/JS 内联生成 `assets/ui/index.html`，供 WebView 加载。

## 构建

### 构建环境

- Windows 10/11 x64
- 仓颉 SDK：与 `cjpm.toml` 中 `cjc-version` 匹配的版本
- stdx：对应平台的静态包（`CANGJIE_STDX` 指向 `.../static/stdx`）
- 微软 WebView2 SDK（`WEBVIEW2_SDK_ROOT`）
- Node.js：构建前端资源与调用 `cj-tauri` CLI
- MinGW-w64（llvm-mingw）：仅在生成单文件包时需要 `gcc`、`ar`、`windres`、`objdump`、`strip`

`run.bat` 中使用的环境变量：

```bat
set "CANGJIE_HOME=<仓颉 SDK 目录>"
set "CANGJIE_STDX=<stdx>/static/stdx"
set "WEBVIEW2_SDK_ROOT=<WebView2 SDK 目录>"
set "PATH=<MinGW bin>;<仓颉运行时与工具链>;%PATH%"
```

### 普通构建

`targets/` 骨架由清单 `cj-tauri.toml` 派生，不纳入版本库；首次构建或清单变更后先生成骨架：

```bash
npx cj-tauri sync
npx cj-tauri build
```

产物：

```text
targets/desktop/target/release/bin/main.exe
```

### 单文件构建

```bat
pack.bat
```

或：

```bash
bash scripts/pack-win-single.sh
```

单文件包会完成以下工作：

1. 静态链接仓颉运行时、标准库与 stdx
2. 将 C 桥编为静态库直接链入 exe
3. 内嵌 WebView2Loader，运行时释放后加载
4. 将页面、能力清单、aria2c 与图标编入 exe 资源

产物：

```text
dist-single/CangjieDL.exe
```

## 目录结构

```text
cangjie-downloader/
├─ src/
│  ├─ main.cj          # IPC 命令、托盘、窗口行为与业务装配
│  ├─ engine.cj        # 下载引擎、任务持久化、限速、aria2 RPC
│  └─ ftp.cj           # FTP 控制连接与 PASV 数据连接
├─ ui-src/             # 前端源码（HTML / CSS / JS）
├─ assets/
│  ├─ ui/              # build-ui.js 生成的单文件页面
│  ├─ capabilities/    # IPC 命令与事件白名单
│  └─ icons/           # 应用图标与设计资源
├─ targets/            # cj-tauri sync 派生的骨架（本地生成，不入库）
│  └─ desktop/         # 桌面骨架与构建产物
├─ vendor/
│  ├─ cj-tauri/        # 内置的 cj-tauri 2.4.6
│  └─ aria2/           # 随包 aria2c.exe
├─ scripts/
│  ├─ build-ui.js      # 前端资源内联
│  ├─ make-ico.js      # 图标生成
│  └─ pack-win-single.sh
├─ pack-assets.txt     # 单文件包内嵌资源清单
├─ cj-tauri.toml       # 应用清单
├─ cjpm.toml           # 仓颉业务包配置
├─ run.bat
└─ pack.bat
```

## 数据与配置

应用状态保存在：

```text
%LOCALAPPDATA%\CangjieDL\
├─ tasks.json      # 任务列表、分片进度、错误信息
├─ settings.json   # 下载目录、限速、关闭行为
└─ runtime\        # 单文件包释放的 aria2c.exe / 图标
```

- 删除 `tasks.json` 可清空任务记录（不会删除已下载文件）
- 删除 `settings.json` 会恢复默认设置
- 配置文件均为 UTF-8 JSON

## 技术架构

```text
┌──────────────────────────────┐
│ WebView2 前端（ui-src）       │
│  任务列表 / 详情 / 设置        │
└──────────────┬───────────────┘
               │ IPC: invoke(cmd, args)
               │ 事件: tasks:update / tray:click
┌──────────────▼───────────────┐
│ 仓颉业务层（src/main.cj）      │
│  命令处理 / 窗口 / 托盘        │
└──────────────┬───────────────┘
               │
┌──────────────▼───────────────┐
│ DownloadEngine（src/engine.cj）│
│  HTTP 分片 / FTP / 磁力调度    │
│  任务状态持久化 / 全局限速      │
└──────────────┬───────────────┘
               │ JSON-RPC（仅磁力）
┌──────────────▼───────────────┐
│ aria2c（随包内置）             │
└──────────────────────────────┘
```

- 每个 HTTP 分片由独立线程下载，写入同一个文件的对应偏移
- 任务暂停通过 generation 标记让下载线程停止提交数据
- 限速使用共享令牌窗口计算等待时间，避免多线程各自限速导致总速度超标
- 磁力任务由 aria2c 下载，仓颉侧通过本地 JSON-RPC 管理任务生命周期与限速

## 已知限制

- 当前主要面向 Windows x64 桌面端
- FTP 目前为明文 FTP，不包含 FTPS/显式 TLS
- 磁力下载依赖随包 aria2c；单文件包首次运行需要释放运行时资源
- 全局限速为近似值，瞬时速度会有小幅波动
- 单文件包体积约 16 MB，包含仓颉运行时、stdx、WebView2Loader 与 aria2c

## 第三方组件

| 组件 | 用途 | 许可 |
| --- | --- | --- |
| [cj-tauri](vendor/cj-tauri) 2.4.6 | WebView 宿主、IPC 桥、托盘能力 | MIT |
| [aria2c](vendor/aria2) | 磁力 / BitTorrent 下载引擎 | GPL-2.0 |
| Microsoft Edge WebView2 | 系统 WebView 运行时 | Microsoft 软件许可条款 |
| 仓颉 SDK / stdx | 编译器、标准库与扩展标准库 | 仓颉 SDK 随附许可 |

分发本项目时请同时遵守上述第三方组件的许可要求，尤其是随包分发的 aria2c（GPL-2.0）。

## 许可

本项目使用 [Apache License 2.0](LICENSE) 开源。

## 项目地址

<https://gitcode.com/Nyaquqi/CangjieDL>

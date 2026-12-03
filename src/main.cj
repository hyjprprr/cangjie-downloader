/**
 * main.cj —— 应用装配层（IPC 命令 + 启动期设置）
 *
 * 这一层只做「翻译」：把前端发来的 IPC 命令翻译成引擎 / 宿主窗口的调用，
 * 顺便把 JSON 参数取出来做类型收敛，业务逻辑一律留在 engine.cj。
 *
 * 约定：
 *   - 每个命令一个 CommandHandler 子类，构造期注入依赖，handle 里不写状态；
 *   - 命令名（"tasks:add" 之类）在前端 bridge 里固定，改名要两边同步；
 *   - 新增命令三处联动：实现 handler → build() 里 register → capabilities/default.json 放行。
 */
package cjDownloader

import cjTauri.*
import cjTauri.plugins.shell.*
import stdx.encoding.json.*
import std.collection.*
import std.env.*
import std.fs.*
import std.process.*
import std.sync.*

/**
 * tasks:list —— 返回全量任务快照。
 *
 * 顺带 ensureTicker：前端第一次拉列表时把后台刷新线程拉起来（只在首次生效）。
 */
public class ListTasksCommand <: CommandHandler {
    private let engine: DownloadEngine

    public init(engine: DownloadEngine) {
        this.engine = engine
    }

    public func handle(cmd: String, args: JsonObject, ipc: IpcContext): JsonValue {
        let _ = cmd
        let _ = args
        this.engine.ensureTicker(ipc)
        return this.engine.snapshot()
    }
}

/**
 * tasks:add —— 批量新建任务。
 *
 * 入参 items 是前端解析好的条目（url/name/type），这里只做两件事：
 *   - 线程数收敛到 [1, 32]，默认 16；
 *   - type 只认 magnet / ftp，其余一律当 http，防止前端传错导致启动不了。
 * 没有 url 的条目直接丢弃，不报错。
 */
public class AddTasksCommand <: CommandHandler {
    private let engine: DownloadEngine

    public init(engine: DownloadEngine) {
        this.engine = engine
    }

    public func handle(cmd: String, args: JsonObject, ipc: IpcContext): JsonValue {
        let _ = cmd
        this.engine.ensureTicker(ipc)

        let threads = argIntClamped(args, "threads", 16, 1, 32)
        let savePath = argString(args, "savePath", this.engine.defaultDownloadDir())
        let seeds = ArrayList<TaskSeed>()

        match (args.get("items")) {
            case Some(v) =>
                match (v.kind()) {
                    case JsonKind.JsArray =>
                        for (item in v.asArray().getItems()) {
                            match (item.kind()) {
                                case JsonKind.JsObject =>
                                    let o = item.asObject()
                                    let url = argString(o, "url", "")
                                    let name = argString(o, "name", "未命名任务")
                                    var kind = argString(o, "type", "")
                                    if (kind != "magnet" && kind != "ftp") {
                                        kind = "http"
                                    }
                                    if (url != "") {
                                        seeds.add(TaskSeed(url, name, kind))
                                    }
                                case _ => ()
                            }
                        }
                    case _ => ()
                }
            case None => ()
        }

        this.engine.addTasks(seeds, threads, savePath)
        return this.engine.snapshot()
    }
}

/** tasks:toggle —— 暂停/继续。前端只传 id，状态判断在引擎里做。 */
public class ToggleTaskCommand <: CommandHandler {
    private let engine: DownloadEngine

    public init(engine: DownloadEngine) {
        this.engine = engine
    }

    public func handle(cmd: String, args: JsonObject, ipc: IpcContext): JsonValue {
        let _ = cmd
        let _ = ipc
        this.engine.toggle(argString(args, "id", ""))
        return this.engine.snapshot()
    }
}

/** tasks:delete —— 从列表移除任务（不删磁盘文件）。 */
public class DeleteTaskCommand <: CommandHandler {
    private let engine: DownloadEngine

    public init(engine: DownloadEngine) {
        this.engine = engine
    }

    public func handle(cmd: String, args: JsonObject, ipc: IpcContext): JsonValue {
        let _ = cmd
        let _ = ipc
        this.engine.deleteById(argString(args, "id", ""))
        return this.engine.snapshot()
    }
}

/** 自绘标题栏的窗口操作命令：把前端的拖动/缩放/按钮点击转成宿主窗口动作。 */
public class WindowCommand <: CommandHandler {
    private let host: WebViewHost
    // 一个实例一个动作，register 时按命令名绑定不同 action
    private let action: String

    public init(host: WebViewHost, action: String) {
        this.host = host
        this.action = action
    }

    public func handle(cmd: String, args: JsonObject, ipc: IpcContext): JsonValue {
        let _ = cmd
        let _ = ipc
        match (this.action) {
            // resize 需要知道拖的是哪条边，由前端传 edge
            case "drag" => this.host.windowDrag()
            case "resize" => this.host.windowResize(argString(args, "edge", "right"))
            case "minimize" => this.host.windowMinimize()
            case "maximize" => this.host.windowToggleMaximize()
            case "close" => this.host.windowClose()
            case "show" => this.host.setWindowVisible(true)
            case "hide" => this.host.setWindowVisible(false)
            case _ => ()
        }
        // 统一回传最大化状态：前端据此切换标题栏按钮图标
        let out = JsonObject()
        out.put("maximized", JsonBool(this.host.windowIsMaximized()))
        return out
    }
}

/** settings:get —— 读取设置。 */
public class SettingsGetCommand <: CommandHandler {
    private let engine: DownloadEngine

    public init(engine: DownloadEngine) {
        this.engine = engine
    }

    public func handle(cmd: String, args: JsonObject, ipc: IpcContext): JsonValue {
        let _ = cmd
        let _ = args
        let _ = ipc
        return this.engine.settingsJson()
    }
}

/**
 * settings:set —— 保存设置。
 *
 * 开机启动比较特殊：写注册表可能失败（无权限），所以这里用 applyAutoStart 的返回值
 * 决定最终状态——写失败就沿用引擎里原来的值，避免界面显示「已开启」但实际没生效。
 */
public class SettingsSetCommand <: CommandHandler {
    private let engine: DownloadEngine

    public init(engine: DownloadEngine) {
        this.engine = engine
    }

    public func handle(cmd: String, args: JsonObject, ipc: IpcContext): JsonValue {
        let _ = cmd
        let _ = ipc
        let dir = argString(args, "downloadDir", this.engine.defaultDownloadDir())
        let limit = argFloat(args, "limitMbps", 0.0)
        let closeAction = argString(args, "closeAction", "ask")
        let autoStart = argBool(args, "autoStart", this.engine.autoStartEnabled())
        let applied = applyAutoStart(autoStart)
        let effective = if (applied) { autoStart } else { this.engine.autoStartEnabled() }
        let sniffEnabled = argBool(args, "sniffEnabled", this.engine.sniffEnabled())
        let extensions = argStringList(args, "sniffExtensions", this.engine.sniffExtensionsList())
        return this.engine.updateSettings(dir, limit, closeAction, effective, sniffEnabled, extensions)
    }
}

/** settings:pickDir —— 弹系统目录选择框，返回选中的绝对路径（取消时为空串）。 */
public class PickFolderCommand <: CommandHandler {
    private let host: WebViewHost

    public init(host: WebViewHost) {
        this.host = host
    }

    public func handle(cmd: String, args: JsonObject, ipc: IpcContext): JsonValue {
        let _ = cmd
        let _ = args
        let _ = ipc
        let path = this.host.showFolderDialog("选择默认下载目录")
        let out = JsonObject()
        out.put("path", JsonString(path))
        return out
    }
}

/** app:quit —— 退出前先落盘一次任务表，避免最后两秒的进度丢失。 */
public class AppQuitCommand <: CommandHandler {
    private let app: TauriApp
    private let engine: DownloadEngine

    public init(app: TauriApp, engine: DownloadEngine) {
        this.app = app
        this.engine = engine
    }

    public func handle(cmd: String, args: JsonObject, ipc: IpcContext): JsonValue {
        let _ = cmd
        let _ = args
        let _ = ipc
        this.engine.flush()
        this.app.quit()
        return JsonBool(true)
    }
}

/** 下载完成：发送系统通知（提示音由前端在收到通知前播放）。 */
public class TaskCompletedCommand <: CommandHandler {
    private let host: WebViewHost

    public init(host: WebViewHost) {
        this.host = host
    }

    public func handle(cmd: String, args: JsonObject, ipc: IpcContext): JsonValue {
        let _ = cmd
        let _ = ipc
        let title = argString(args, "title", "下载完成")
        let body = argString(args, "body", "")
        // 空正文不发通知：系统会显示一条只有标题的空壳，观感很差
        if (body.size > 0) {
            let _ = this.host.notify(title, body)
        }
        return JsonBool(true)
    }
}

/* ===== 启动期辅助：图标 / 开机启动 ===== */

/** 单文件包把 ico 释放到运行目录后经环境变量注入，开发/目录式构建仍读 assets。 */
func iconPath(): String {
    match (getVariable("CJDL_ICON")) {
        case Some(p) =>
            if (p.size > 0 && exists(Path(p))) {
                return p
            }
        case None => ()
    }
    return "assets/icons/cjdl.ico"
}

/** 托盘图标需要绝对路径：单文件包给 runtime 路径，开发态把 assets 相对路径规范化。 */
func trayIconPath(): String {
    let p = iconPath()
    try {
        return canonicalize(Path(p)).toString()
    } catch (e: Exception) {
        return p
    }
}

const AUTO_START_KEY: String = "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Run"
const AUTO_START_NAME: String = "CangjieDL"
const BACKGROUND_ARG: String = "--background"

/** 开机启动项带此参数：不显示主窗口，只保留通知区域图标。 */
func startInBackground(): Bool {
    for (arg in getCommandLine()) {
        if (arg == BACKGROUND_ARG) {
            return true
        }
    }
    return false
}

/** 注册表里写入的命令行：exe 绝对路径 + 后台参数（路径含空格，必须带引号）。 */
@When[os == "Windows"]
func autoStartCommand(): String {
    return "\"" + getCommand() + "\" " + BACKGROUND_ARG
}

/** 查注册表判断是否已登记自启；reg 不可用时按「未登记」处理。 */
@When[os == "Windows"]
func autoStartRegistered(): Bool {
    try {
        return execute("reg", ["query", AUTO_START_KEY, "/v", AUTO_START_NAME]) == 0
    } catch (e: Exception) {
        return false
    }
}

/**
 * 开/关开机启动。
 *
 * 关闭时容忍「reg delete 失败但值确实不存在」的情况（返回码非 0 也可能已删掉），
 * 用 autoStartRegistered 复核一次再下结论。
 */
@When[os == "Windows"]
func applyAutoStart(enabled: Bool): Bool {
    try {
        if (enabled) {
            let args = ["add", AUTO_START_KEY, "/v", AUTO_START_NAME, "/t", "REG_SZ",
                        "/d", autoStartCommand(), "/f"]
            return execute("reg", args) == 0
        }
        let code = execute("reg", ["delete", AUTO_START_KEY, "/v", AUTO_START_NAME, "/f"])
        return code == 0 || !autoStartRegistered()
    } catch (e: Exception) {
        return false
    }
}

/** 非 Windows 平台：自启未实现，一律返回 false，界面据此禁用该开关。 */
@When[os != "Windows"]
func applyAutoStart(enabled: Bool): Bool {
    let _ = enabled
    return false
}

/* ===== 资源嗅探 ===== */

/**
 * 资源嗅探控制器。
 *
 * 思路：起一个屏幕外、不可见的内嵌视图加载用户给的页面，借它的网络栈和脚本引擎
 * 把页面里的下载链接暴露出来；前端筛完就 stop。同一时刻只保留一个嗅探视图。
 */
public class SniffController {
    private let host: WebViewHost
    // 0 表示当前没有活跃视图
    private var viewId: Int64 = 0
    private let lock = Mutex()

    public init(host: WebViewHost) {
        this.host = host
    }

    /** 开新视图前先关旧的，返回 false 表示宿主没能创建视图（通常是 WebView 初始化失败）。 */
    public func start(url: String): Bool {
        synchronized(this.lock) {
            this.stopLocked()
            // 放到屏幕外且不可见：只借它的网络栈和脚本引擎，不展示页面
            let id = this.host.createEmbeddedView(url, -12000, -12000, 1200, 800)
            if (id <= 0) {
                return false
            }
            this.viewId = id
            this.host.setEmbeddedViewVisible(id, false)
            return true
        }
    }

    public func stop(): Unit {
        synchronized(this.lock) {
            this.stopLocked()
        }
    }

    /** 已经持锁时调用，避免 start 里重复加锁导致死锁。 */
    private func stopLocked(): Unit {
        if (this.viewId > 0) {
            this.host.destroyEmbeddedView(this.viewId)
            this.viewId = 0
        }
    }
}

/**
 * sniff:start —— 开始嗅探。
 *
 * 三层校验：功能开关是否打开 → URL 是否 http(s) → 宿主能否建视图。
 * 失败时统一回 { ok: false, error: <原因> }，前端按 error 分支提示。
 */
public class SniffStartCommand <: CommandHandler {
    private let engine: DownloadEngine
    private let sniffer: SniffController

    public init(engine: DownloadEngine, sniffer: SniffController) {
        this.engine = engine
        this.sniffer = sniffer
    }

    public func handle(cmd: String, args: JsonObject, ipc: IpcContext): JsonValue {
        let _ = cmd
        let _ = ipc
        let out = JsonObject()
        if (!this.engine.sniffEnabled()) {
            out.put("ok", JsonBool(false))
            out.put("error", JsonString("disabled"))
            return out
        }
        let url = argString(args, "url", "")
        if (!url.startsWith("http://") && !url.startsWith("https://")) {
            out.put("ok", JsonBool(false))
            out.put("error", JsonString("invalid-url"))
            return out
        }
        let started = this.sniffer.start(url)
        out.put("ok", JsonBool(started))
        if (!started) {
            out.put("error", JsonString("view-unavailable"))
        }
        return out
    }
}

/** sniff:stop —— 关闭嗅探视图，重复调用无副作用。 */
public class SniffStopCommand <: CommandHandler {
    private let sniffer: SniffController

    public init(sniffer: SniffController) {
        this.sniffer = sniffer
    }

    public func handle(cmd: String, args: JsonObject, ipc: IpcContext): JsonValue {
        let _ = cmd
        let _ = args
        let _ = ipc
        this.sniffer.stop()
        return JsonBool(true)
    }
}

/* ===== IPC 参数取值：类型不符或缺失一律用 fallback，绝不抛异常给前端 ===== */

func argString(args: JsonObject, key: String, fallback: String): String {
    match (args.get(key)) {
        case Some(v) =>
            match (v.kind()) {
                case JsonKind.JsString => return v.asString().getValue()
                case _ => return fallback
            }
        case None => return fallback
    }
}

/** 取字符串数组；数组里的非字符串元素被跳过，整体类型不对则返回 fallback。 */
func argStringList(args: JsonObject, key: String, fallback: ArrayList<String>): ArrayList<String> {
    match (args.get(key)) {
        case Some(v) =>
            match (v.kind()) {
                case JsonKind.JsArray =>
                    let out = ArrayList<String>()
                    for (item in v.asArray().getItems()) {
                        match (item.kind()) {
                            case JsonKind.JsString => out.add(item.asString().getValue())
                            case _ => ()
                        }
                    }
                    return out
                case _ => return fallback
            }
        case None => return fallback
    }
}

func argBool(args: JsonObject, key: String, fallback: Bool): Bool {
    match (args.get(key)) {
        case Some(v) =>
            match (v.kind()) {
                case JsonKind.JsBool => return v.asBool().getValue()
                case _ => return fallback
            }
        case None => return fallback
    }
}

/** 浮点参数；前端传整数（如 10）也接受。 */
func argFloat(args: JsonObject, key: String, fallback: Float64): Float64 {
    match (args.get(key)) {
        case Some(v) =>
            match (v.kind()) {
                case JsonKind.JsFloat => return v.asFloat().getValue()
                case JsonKind.JsInt => return Float64(v.asInt().getValue())
                case _ => return fallback
            }
        case None => return fallback
    }
}

/** 整数参数并夹到 [min, max]：线程数这类值前端可能传 0 或超大数，必须兜住。 */
func argIntClamped(args: JsonObject, key: String, fallback: Int64, min: Int64, max: Int64): Int64 {
    var value = fallback
    match (args.get(key)) {
        case Some(raw) =>
            match (raw.kind()) {
                case JsonKind.JsInt => value = raw.asInt().getValue()
                case JsonKind.JsFloat => value = Int64(raw.asFloat().getValue())
                case _ => ()
            }
        case None => ()
    }
    if (value < min) {
        return min
    }
    if (value > max) {
        return max
    }
    return value
}

/**
 * 业务装配点：骨架 launcher 调用它取 AppSpec。
 * 新增命令三处联动：实现 handler → 这里 register → capabilities/default.json 放行。
 */
public func build(): AppSpec {
    let engine = DownloadEngine()
    let background = startInBackground()
    // 开机启动项里记录的是 exe 绝对路径；exe 被移动后下次启动时自动校正
    if (engine.autoStartEnabled()) {
        let _ = applyAutoStart(true)
    }
    return AppSpec()
        .plugin(ShellPlugin())
        .window(WindowConfig("仓颉下载器 · CangjieDL", 1400, 880))
        .wire({ app =>
            app.register("tasks:list", ListTasksCommand(engine))
            app.register("tasks:add", AddTasksCommand(engine))
            app.register("tasks:toggle", ToggleTaskCommand(engine))
            app.register("tasks:delete", DeleteTaskCommand(engine))
            app.register("settings:get", SettingsGetCommand(engine))
            app.register("settings:set", SettingsSetCommand(engine))

            // 窗口相关命令依赖宿主句柄，只有主窗口存在时才能注册
            match (app.hostOf("main")) {
                case Some(host) =>
                    // launcher 的 WindowConfig 在 build() 之后覆盖，无边框与图标必须在装配期单独注入
                    host.setWindowIcon(iconPath())
                    setVariable("CJDL_ICON", trayIconPath())
                    host.setFrameless(true)
                    app.register("window:drag", WindowCommand(host, "drag"))
                    app.register("window:resize", WindowCommand(host, "resize"))
                    app.register("window:minimize", WindowCommand(host, "minimize"))
                    app.register("window:maximize", WindowCommand(host, "maximize"))
                    app.register("window:close", WindowCommand(host, "close"))
                    app.register("window:show", WindowCommand(host, "show"))
                    app.register("window:hide", WindowCommand(host, "hide"))
                    app.register("window:state", WindowCommand(host, "state"))
                    app.register("settings:pickDir", PickFolderCommand(host))
                    let sniffer = SniffController(host)
                    app.register("sniff:start", SniffStartCommand(engine, sniffer))
                    app.register("sniff:stop", SniffStopCommand(sniffer))
                    app.register("app:quit", AppQuitCommand(app, engine))
                    app.register("app:completed", TaskCompletedCommand(host))

                    // 关闭按钮最小化到托盘后，用户通过托盘菜单恢复或退出
                    let trayItems = ArrayList<MenuItem>()
                    trayItems.add(MenuItem.normal("show", "显示主窗口"))
                    trayItems.add(MenuItem.separator())
                    trayItems.add(MenuItem.normal("quit", "退出"))
                    host.setTray(TrayModel(trayIconPath(), "仓颉下载器 · CangjieDL", trayItems).toWire())
                    // 开机自启拉起时不弹窗，直接常驻通知区域
                    if (background) {
                        host.setWindowVisible(false)
                    }
                case None => ()
            }
        })
}

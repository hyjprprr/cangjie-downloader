package cjDownloader

import cjTauri.*
import cjTauri.plugins.shell.*
import stdx.encoding.json.*
import std.collection.*
import std.env.*
import std.fs.*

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
    private let action: String

    public init(host: WebViewHost, action: String) {
        this.host = host
        this.action = action
    }

    public func handle(cmd: String, args: JsonObject, ipc: IpcContext): JsonValue {
        let _ = cmd
        let _ = ipc
        match (this.action) {
            case "drag" => this.host.windowDrag()
            case "resize" => this.host.windowResize(argString(args, "edge", "right"))
            case "minimize" => this.host.windowMinimize()
            case "maximize" => this.host.windowToggleMaximize()
            case "close" => this.host.windowClose()
            case "show" => this.host.setWindowVisible(true)
            case "hide" => this.host.setWindowVisible(false)
            case _ => ()
        }
        let out = JsonObject()
        out.put("maximized", JsonBool(this.host.windowIsMaximized()))
        return out
    }
}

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
        return this.engine.updateSettings(dir, limit, closeAction)
    }
}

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

            match (app.hostOf("main")) {
                case Some(host) =>
                    // launcher 的 WindowConfig 在 build() 之后覆盖，无边框与图标必须在装配期单独注入
                    host.setWindowIcon(iconPath())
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
                    app.register("app:quit", AppQuitCommand(app, engine))

                    // 关闭按钮最小化到托盘后，用户通过托盘菜单恢复或退出
                    let trayItems = ArrayList<MenuItem>()
                    trayItems.add(MenuItem.normal("show", "显示主窗口"))
                    trayItems.add(MenuItem.separator())
                    trayItems.add(MenuItem.normal("quit", "退出"))
                    host.setTray(TrayModel(trayIconPath(), "仓颉下载器 · CangjieDL", trayItems).toWire())
                case None => ()
            }
        })
}

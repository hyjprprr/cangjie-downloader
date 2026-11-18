package cjDownloader

import cjTauri.*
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
        let savePath = argString(args, "savePath", "D:\\Downloads")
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
            case _ => ()
        }
        let out = JsonObject()
        out.put("maximized", JsonBool(this.host.windowIsMaximized()))
        return out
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
        .window(WindowConfig("仓颉下载器 · CangjieDL", 1400, 880))
        .wire({ app =>
            app.register("tasks:list", ListTasksCommand(engine))
            app.register("tasks:add", AddTasksCommand(engine))
            app.register("tasks:toggle", ToggleTaskCommand(engine))
            app.register("tasks:delete", DeleteTaskCommand(engine))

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
                    app.register("window:state", WindowCommand(host, "state"))
                case None => ()
            }
        })
}

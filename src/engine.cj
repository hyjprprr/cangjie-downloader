package cjDownloader

import std.collection.*
import std.sync.*
import std.time.*
import std.env.*
import std.convert.*
import std.fs.*
import std.io.*
import std.net.*
import stdx.encoding.json.*
import stdx.net.http.*
import stdx.net.tls.*
import cjTauri.*

/** 新建任务时前端解析好的链接条目（协议识别与命名由前端完成，后端只做边界校验）。 */
public class TaskSeed {
    let url: String
    let name: String
    let kind: String

    init(url: String, name: String, kind: String) {
        this.url = url
        this.name = name
        this.kind = kind
    }
}

/** 一个 HTTP Range 分片；downloaded 与本片段起点相加才是文件内的真实偏移。 */
public class Segment {
    public var start: Int64
    public var end: Int64
    public var downloaded: Int64

    public init(start: Int64, end: Int64, downloaded: Int64) {
        this.start = start
        this.end = end
        this.downloaded = downloaded
    }

    public func size(): Int64 {
        return this.end - this.start + 1
    }

    public func done(): Bool {
        return this.downloaded >= this.size()
    }
}

public class DownloadTask {
    public var id: String
    public var name: String
    public var kind: String
    public var url: String
    public var path: String
    public var size: Int64
    public var downloaded: Int64
    public var threads: Int64
    public var status: String
    public var speed: Float64
    public var baseSpeed: Float64
    public var seed: Float64
    public var error: String
    public var segments: ArrayList<Segment> = ArrayList<Segment>()
    public var rangeSupported: Bool = true
    public var generation: Int64 = 0
    public var paused: Bool = false
    public var lastBytes: Int64 = 0
    // aria2 的下载 id（磁力任务才有）
    public var gid: String = ""

    public init(id: String, name: String, kind: String, url: String, path: String,
                size: Int64, threads: Int64, status: String, baseSpeed: Float64, seed: Float64) {
        this.id = id
        this.name = name
        this.kind = kind
        this.url = url
        this.path = path
        this.size = size
        this.downloaded = 0
        this.threads = threads
        this.status = status
        this.speed = 0.0
        this.baseSpeed = baseSpeed
        this.seed = seed
        this.error = ""
    }

    public func progressValue(): Float64 {
        if (this.size <= 0) {
            return 0.0
        }
        let p = Float64(this.downloaded) / Float64(this.size) * 100.0
        if (p > 100.0) {
            return 100.0
        }
        return p
    }
}

class ProbeInfo {
    let size: Int64
    let range: Bool

    init(size: Int64, range: Bool) {
        this.size = size
        this.range = range
    }
}

/**
 * 下载引擎：HTTP 走多连接 Range 分片，磁力走 aria2，FTP 走控制连接 + 被动模式数据连接。
 * 分片进度与任务元数据每两秒落盘一次，重启后可继续。
 */
public class DownloadEngine {
    private let lock: Mutex = Mutex()
    private let items: ArrayList<DownloadTask> = ArrayList<DownloadTask>()
    private let stateFile: String
    private var tickerStarted: Bool = false
    private var startupResumeDone: Bool = false
    private var seq: Int64 = 0

    // 今日已下载：按本地日期累计的字节数（stats.json），跨日自动归零。
    // byteBaseline 记录每个任务上次看到的 downloaded，只把正增量计入今日，
    // 因此续传重置、任务删除都不会让统计倒退。
    private let statsFile: String
    private var statsDay: String = ""
    private var statsBytes: Int64 = 0
    private var statsDirty: Bool = false
    private let byteBaseline: HashMap<String, Int64> = HashMap<String, Int64>()

    // 设置：默认下载目录 / 全局限速（0 = 不限）/ 关闭按钮行为（ask / tray / exit）/ 开机启动 / 资源嗅探
    private let settingsFile: String
    private var downloadDir: String = "D:\\Downloads"
    private var limitMbps: Float64 = 0.0
    private var limitBytes: Int64 = 0
    private var closeAction: String = "ask"
    private var autoStart: Bool = false
    private var sniffOn: Bool = true
    private var sniffExts: ArrayList<String> = defaultSniffExtensions()
    private let rateLock: Mutex = Mutex()
    private var rateStart: MonoTime = MonoTime.now()
    private var rateBytes: Int64 = 0

    // aria2 侧车：本机 JSON-RPC，随机 secret；--stop-with-process 保证父进程退出时一起结束
    private let ariaLock: Mutex = Mutex()
    private let ariaPort: Int64 = 16800
    private let ariaSecret: String = "cjdl-local-2026"
    private var ariaProc: Option<BackgroundProcess> = None

    public init() {
        this.stateFile = resolveStateFile()
        this.statsFile = Path(this.stateFile).parent.toString() + "\\stats.json"
        this.settingsFile = Path(this.stateFile).parent.toString() + "\\settings.json"
        this.loadSettings()
        for (t in loadState(this.stateFile)) {
            this.items.add(t)
            // 恢复任务的已下载量属于历史，不计入今日
            this.byteBaseline[t.id] = t.downloaded
        }
        this.loadDailyStats()
    }

    public func defaultDownloadDir(): String {
        synchronized(this.lock) {
            return this.downloadDir
        }
    }

    public func settingsJson(): JsonValue {
        let o = JsonObject()
        synchronized(this.lock) {
            o.put("downloadDir", JsonString(this.downloadDir))
            o.put("limitMbps", JsonFloat(this.limitMbps))
            o.put("closeAction", JsonString(this.closeAction))
            o.put("autoStart", JsonBool(this.autoStart))
            o.put("sniffEnabled", JsonBool(this.sniffOn))
            let exts = JsonArray()
            for (e in this.sniffExts) {
                exts.add(JsonString(e))
            }
            o.put("sniffExtensions", exts)
        }
        return o
    }

    public func autoStartEnabled(): Bool {
        synchronized(this.lock) {
            return this.autoStart
        }
    }

    public func sniffEnabled(): Bool {
        synchronized(this.lock) {
            return this.sniffOn
        }
    }

    public func sniffExtensionsList(): ArrayList<String> {
        synchronized(this.lock) {
            let copy = ArrayList<String>()
            for (e in this.sniffExts) {
                copy.add(e)
            }
            return copy
        }
    }

    public func updateSettings(dir: String, limit: Float64, close: String,
                               startWithWindows: Bool, sniffOn: Bool,
                               extensions: ArrayList<String>): JsonValue {
        var mbps = limit
        if (mbps < 0.0) {
            mbps = 0.0
        }
        if (mbps > 1000000.0) {
            mbps = 1000000.0
        }
        var action = close
        if (action != "ask" && action != "tray" && action != "exit") {
            action = "ask"
        }
        synchronized(this.lock) {
            if (dir.size > 0) {
                this.downloadDir = dir
            }
            this.limitMbps = mbps
            this.limitBytes = Int64(mbps * 1000000.0)
            this.closeAction = action
            this.autoStart = startWithWindows
            this.sniffOn = sniffOn
            this.sniffExts = normalizeSniffExtensions(extensions)
        }
        this.saveSettings()
        this.applyAria2Limit()
        return this.settingsJson()
    }

    private func loadSettings(): Unit {
        try {
            let text = String.fromUtf8(File.readFrom(Path(this.settingsFile)))
            let o = JsonValue.fromStr(text).asObject()
            let dir = jsonString(o, "downloadDir", "D:\\Downloads")
            let limit = jsonFloat(o, "limitMbps", 0.0)
            let action = jsonString(o, "closeAction", "ask")
            if (dir.size > 0) {
                this.downloadDir = dir
            }
            if (limit > 0.0) {
                this.limitMbps = limit
            }
            if (action == "ask" || action == "tray" || action == "exit") {
                this.closeAction = action
            }
            this.autoStart = jsonBool(o, "autoStart", false)
            this.sniffOn = jsonBool(o, "sniffEnabled", true)
            match (o.get("sniffExtensions")) {
                case Some(v) =>
                    match (v.kind()) {
                        case JsonKind.JsArray =>
                            let items = ArrayList<String>()
                            for (item in v.asArray().getItems()) {
                                match (item.kind()) {
                                    case JsonKind.JsString => items.add(item.asString().getValue())
                                    case _ => ()
                                }
                            }
                            this.sniffExts = normalizeSniffExtensions(items)
                        case _ => ()
                    }
                case None => ()
            }
        } catch (e: Exception) {
        }
        this.limitBytes = Int64(this.limitMbps * 1000000.0)
    }

    private func saveSettings(): Unit {
        let o = JsonObject()
        synchronized(this.lock) {
            o.put("downloadDir", JsonString(this.downloadDir))
            o.put("limitMbps", JsonFloat(this.limitMbps))
            o.put("closeAction", JsonString(this.closeAction))
            o.put("autoStart", JsonBool(this.autoStart))
            o.put("sniffEnabled", JsonBool(this.sniffOn))
            let exts = JsonArray()
            for (e in this.sniffExts) {
                exts.add(JsonString(e))
            }
            o.put("sniffExtensions", exts)
        }
        try {
            let parent = Path(this.settingsFile).parent
            if (!exists(parent)) {
                Directory.create(parent, recursive: true)
            }
            File.writeTo(Path(this.settingsFile), o.toString().toArray())
        } catch (e: Exception) {
        }
    }

    /** HTTP/FTP 分段线程共用的令牌窗口：把全局速率压在 limitBytes/秒附近。 */
    private func throttle(bytes: Int64): Unit {
        var limit = 0
        synchronized(this.lock) {
            limit = this.limitBytes
        }
        if (limit <= 0 || bytes <= 0) {
            return
        }
        var waitMs: Int64 = 0
        synchronized(this.rateLock) {
            let now = MonoTime.now()
            let elapsed = (now - this.rateStart).toMilliseconds()
            if (elapsed >= 1000) {
                this.rateStart = now
                this.rateBytes = 0
            }
            this.rateBytes = this.rateBytes + bytes
            let allowed = limit * elapsed / 1000
            if (this.rateBytes > allowed) {
                waitMs = (this.rateBytes - allowed) * 1000 / limit + 1
            }
        }
        if (waitMs > 1000) {
            waitMs = 1000
        }
        if (waitMs > 0) {
            sleep(Duration.millisecond * waitMs)
        }
    }

    private func applyAria2Limit(): Unit {
        var alive = false
        synchronized(this.ariaLock) {
            match (this.ariaProc) {
                case Some(p) => alive = p.isAlive()
                case None => ()
            }
        }
        if (!alive) {
            return
        }
        var limit = 0
        synchronized(this.lock) {
            limit = this.limitBytes
        }
        let opts = JsonObject()
        opts.put("max-overall-download-limit", JsonString("${limit}"))
        let params = JsonArray()
        params.add(opts)
        this.ariaRpc("aria2.changeGlobalOption", params)
    }

    public func flush(): Unit {
        this.saveStateNow()
    }

    private func nextId(): String {
        this.seq = this.seq + 1
        return "t" + DateTime.now().format("yyyyMMddHHmmssSSS") + "-" + this.seq.toString()
    }

    /** 首次调用时拉起后台刷新线程：每秒更新速度，每两秒落盘并推送一次 tasks:update。 */
    public func ensureTicker(ipc: IpcContext): Unit {
        var start = false
        synchronized(this.lock) {
            if (!this.tickerStarted) {
                this.tickerStarted = true
                start = true
            }
        }
        if (start) {
            spawn {
                var tick: Int64 = 0
                while (true) {
                    sleep(Duration.second)
                    this.step()
                    this.accumulateDaily()
                    tick = tick + 1
                    if (tick % 2 == 0) {
                        this.saveStateNow()
                    }
                    ipc.emit("tasks:update", this.snapshot())
                }
            }
            this.resumeInterrupted()
        }
    }

    /** 上次退出时仍在下载的任务：首次进入主界面时自动续跑（paused/error 保持原样）。 */
    private func resumeInterrupted(): Unit {
        let running = ArrayList<DownloadTask>()
        synchronized(this.lock) {
            if (this.startupResumeDone) {
                return
            }
            this.startupResumeDone = true
            for (t in this.items) {
                if (t.status == "downloading" && !t.paused) {
                    running.add(t)
                }
            }
        }
        var changed = false
        for (t in running) {
            var alreadyDone = false
            synchronized(this.lock) {
                if (t.size > 0 && t.downloaded >= t.size) {
                    t.status = "completed"
                    t.downloaded = t.size
                    t.speed = 0.0
                    alreadyDone = true
                }
            }
            if (alreadyDone) {
                changed = true
                continue
            }
            match (t.kind) {
                case "http" =>
                    if (t.size > 0 && t.segments.size > 0) {
                        // 复用已落盘的分片进度，不能重新 probe（那会按新任务截断文件）
                        this.ensureFile(t)
                        var gen = 0
                        synchronized(this.lock) {
                            t.generation = t.generation + 1
                            gen = t.generation
                        }
                        this.checkComplete(t)
                        var stillRunning = false
                        synchronized(this.lock) {
                            stillRunning = t.status == "downloading"
                        }
                        if (stillRunning) {
                            this.spawnIncomplete(t, gen)
                        }
                    } else {
                        this.startProbe(t)
                    }
                case "magnet" =>
                    // 旧 aria2 进程已随上次退出结束，重新 addUri 会按 .aria2 控制文件续传
                    this.startMagnet(t)
                case "ftp" =>
                    this.startFtp(t)
                case _ => ()
            }
        }
        if (changed) {
            this.saveStateNow()
        }
    }

    private func step(): Unit {
        let magnets = ArrayList<DownloadTask>()
        synchronized(this.lock) {
            for (t in this.items) {
                let delta = t.downloaded - t.lastBytes
                t.lastBytes = t.downloaded
                if (t.status == "downloading") {
                    t.speed = Float64(delta)
                    if (t.size > 0 && t.downloaded >= t.size) {
                        t.status = "completed"
                        t.speed = 0.0
                    }
                } else {
                    t.speed = 0.0
                }
                if (t.kind == "magnet" && t.gid.size > 0) {
                    magnets.add(t)
                }
            }
        }
        for (t in magnets) {
            var gid = ""
            synchronized(this.lock) {
                gid = t.gid
            }
            if (gid.size > 0) {
                this.pollMagnet(t, gid)
            }
        }
    }

    public func toggle(id: String): Unit {
        var doPause = false
        var doResume = false
        var pausedTask: Option<DownloadTask> = None
        synchronized(this.lock) {
            for (t in this.items) {
                if (t.id == id) {
                    if (t.status == "downloading") {
                        t.status = "paused"
                        t.paused = true
                        t.generation = t.generation + 1
                        t.speed = 0.0
                        doPause = true
                        pausedTask = Some(t)
                    } else if (t.status == "paused" || t.status == "error") {
                        doResume = true
                    }
                }
            }
        }
        if (doPause) {
            match (pausedTask) {
                case Some(t) =>
                    if (t.kind == "magnet" && t.gid.size > 0) {
                        this.ariaRpc("aria2.pause", oneStringParams(t.gid))
                    }
                case None => ()
            }
            this.saveStateNow()
        }
        if (doResume) {
            this.resumeById(id)
        }
    }

    private func resumeById(id: String): Unit {
        var target: Option<DownloadTask> = None
        synchronized(this.lock) {
            for (t in this.items) {
                if (t.id == id) {
                    target = Some(t)
                }
            }
        }
        match (target) {
            case Some(t) => this.resumeTask(t)
            case None => ()
        }
    }

    private func resumeTask(t: DownloadTask): Unit {
        if (t.kind == "magnet") {
            var gid = ""
            synchronized(this.lock) {
                t.status = "downloading"
                t.paused = false
                t.error = ""
                gid = t.gid
            }
            if (gid.size > 0) {
                if (this.ariaRpc("aria2.unpause", oneStringParams(gid)).isNone()) {
                    this.startMagnet(t)
                }
            } else {
                this.startMagnet(t)
            }
            return
        }
        if (t.kind == "ftp") {
            synchronized(this.lock) {
                t.generation = t.generation + 1
                t.status = "downloading"
                t.paused = false
                t.error = ""
            }
            this.saveStateNow()
            this.startFtp(t)
            return
        }
        if (t.size <= 0 || t.segments.size == 0) {
            synchronized(this.lock) {
                t.status = "downloading"
                t.paused = false
                t.error = ""
            }
            this.startProbe(t)
            return
        }
        this.ensureFile(t)
        var gen = 0
        synchronized(this.lock) {
            t.generation = t.generation + 1
            gen = t.generation
            t.paused = false
            t.status = "downloading"
            t.error = ""
        }
        this.spawnIncomplete(t, gen)
        this.saveStateNow()
    }

    public func deleteById(id: String): Unit {
        var victim: Option<DownloadTask> = None
        synchronized(this.lock) {
            let keep = ArrayList<DownloadTask>()
            for (t in this.items) {
                if (t.id == id) {
                    t.paused = true
                    t.generation = t.generation + 1
                    victim = Some(t)
                } else {
                    keep.add(t)
                }
            }
            this.items.clear()
            for (t in keep) {
                this.items.add(t)
            }
        }
        match (victim) {
            case Some(t) =>
                if (t.kind == "magnet" && t.gid.size > 0) {
                    this.ariaRpc("aria2.remove", oneStringParams(t.gid))
                    this.ariaRpc("aria2.removeDownloadResult", oneStringParams(t.gid))
                }
            case None => ()
        }
        this.saveStateNow()
    }

    public func addTasks(seeds: ArrayList<TaskSeed>, threads: Int64, savePath: String): Unit {
        let created = ArrayList<DownloadTask>()
        synchronized(this.lock) {
            for (s in seeds) {
                let id = this.nextId()
                let path = "${savePath}\\${s.name}"
                // FTP 的 REST 续传按会话推进，单连接最稳；线程数对 FTP 不生效
                let useThreads = if (s.kind == "ftp") {
                    1
                } else {
                    threads
                }
                let t = DownloadTask(id, s.name, s.kind, s.url, path, 0, useThreads, "downloading", 0.0, 0.0)
                created.add(t)
            }
            let rest = ArrayList<DownloadTask>()
            for (t in this.items) {
                rest.add(t)
            }
            this.items.clear()
            for (t in created) {
                this.items.add(t)
            }
            for (t in rest) {
                this.items.add(t)
            }
        }
        for (t in created) {
            if (t.kind == "http") {
                this.startProbe(t)
            } else if (t.kind == "magnet") {
                this.startMagnet(t)
            } else if (t.kind == "ftp") {
                this.startFtp(t)
            }
        }
        this.saveStateNow()
    }

    private func makeClient(): Client {
        var tls = TlsClientConfig()
        return ClientBuilder()
            .tlsConfig(tls)
            .autoRedirect(true)
            .readTimeout(Duration.second * 30)
            .writeTimeout(Duration.second * 30)
            .poolSize(1)
            .build()
    }

    private func startProbe(t: DownloadTask): Unit {
        spawn {
            match (this.probe(t)) {
                case Some(info) => this.beginSegments(t, info)
                case None => ()
            }
        }
    }

    private func probe(t: DownloadTask): Option<ProbeInfo> {
        try {
            let c = this.makeClient()
            try {
                let req = HttpRequestBuilder().get().url(t.url).header("Range", "bytes=0-0").build()
                let rsp = c.send(req)
                var info: Option<ProbeInfo> = None
                if (rsp.status == 206) {
                    match (rsp.headers.getFirst("Content-Range")) {
                        case Some(v) =>
                            let total = parseContentRangeTotal(v)
                            if (total > 0) {
                                info = Some(ProbeInfo(total, true))
                            }
                        case None => ()
                    }
                } else if (rsp.status == 200) {
                    match (rsp.headers.getFirst("Content-Length")) {
                        case Some(v) =>
                            try {
                                let n = Int64.parse(v)
                                if (n > 0) {
                                    info = Some(ProbeInfo(n, false))
                                }
                            } catch (e: Exception) {
                            }
                        case None => ()
                    }
                }
                let statusCode = rsp.status
                rsp.close()
                match (info) {
                    case Some(found) => return Some(found)
                    case None =>
                        this.fail(t, "服务器未返回文件大小或不支持下载（HTTP ${statusCode}）")
                        return None
                }
            } finally {
                try {
                    c.close()
                } catch (e: Exception) {
                }
            }
        } catch (e: Exception) {
            this.fail(t, "连接失败：${e}")
            return None
        }
    }

    private func beginSegments(t: DownloadTask, info: ProbeInfo): Unit {
        try {
            Directory.create(Path(t.path).parent, recursive: true)
        } catch (e: Exception) {
        }
        var start = false
        synchronized(this.lock) {
            t.size = info.size
            t.rangeSupported = info.range
            t.error = ""
            t.segments.clear()
            for (s in makeSegments(info.size, t.threads, info.range)) {
                t.segments.add(s)
            }
            t.downloaded = 0
            t.lastBytes = 0
            t.generation = t.generation + 1
            if (t.status == "downloading" && !t.paused) {
                start = true
            } else {
                t.status = "paused"
                t.paused = true
            }
        }
        if (start) {
            try {
                let f = File(Path(t.path), Write)
                f.close()
            } catch (e: Exception) {
                this.fail(t, "无法创建文件：${e}")
                return
            }
            var gen = 0
            synchronized(this.lock) {
                gen = t.generation
            }
            this.spawnIncomplete(t, gen)
        }
    }

    private func ensureFile(t: DownloadTask): Unit {
        try {
            Directory.create(Path(t.path).parent, recursive: true)
        } catch (e: Exception) {
        }
        if (!exists(Path(t.path))) {
            synchronized(this.lock) {
                for (s in t.segments) {
                    s.downloaded = 0
                }
                t.downloaded = 0
                t.lastBytes = 0
            }
            try {
                let f = File(Path(t.path), Write)
                f.close()
            } catch (e: Exception) {
            }
        }
    }

    private func spawnIncomplete(t: DownloadTask, gen: Int64): Unit {
        for (s in t.segments) {
            if (!s.done()) {
                spawn {
                    this.downloadSegment(t, s, gen)
                }
            }
        }
    }

    private func downloadSegment(t: DownloadTask, seg: Segment, gen: Int64): Unit {
        let startAt = seg.start + seg.downloaded
        if (startAt > seg.end) {
            return
        }
        try {
            let c = this.makeClient()
            try {
                let builder = HttpRequestBuilder().get().url(t.url)
                // 读超时含整个响应体：限速后单个分片可能远超客户端默认 30 秒，这里按请求放宽
                .readTimeout(Duration.hour * 12)
                if (t.rangeSupported) {
                    builder.header("Range", "bytes=${startAt}-${seg.end}")
                }
                let rsp = c.send(builder.build())
                let ok = (rsp.status == 206) || (rsp.status == 200 && !t.rangeSupported)
                if (!ok) {
                    let code = rsp.status
                    rsp.close()
                    this.fail(t, "分片请求失败：HTTP ${code}")
                    return
                }
                let f = File(Path(t.path), ReadWrite)
                try {
                    f.seek(SeekPosition.Begin(startAt))
                    let buf = Array<UInt8>(64 * 1024, repeat: 0)
                    var pos = startAt
                    while (pos <= seg.end) {
                        var stop = false
                        synchronized(this.lock) {
                            if (t.generation != gen || t.paused || t.status != "downloading") {
                                stop = true
                            }
                        }
                        if (stop) {
                            break
                        }
                        let n = rsp.body.read(buf)
                        if (n <= 0) {
                            break
                        }
                        var commit = false
                        synchronized(this.lock) {
                            if (t.generation == gen && !t.paused && t.status == "downloading") {
                                f.write(buf[0..n])
                                seg.downloaded = seg.downloaded + n
                                t.downloaded = t.downloaded + n
                                commit = true
                            }
                        }
                        if (!commit) {
                            break
                        }
                        this.throttle(n)
                        pos = pos + n
                    }
                    rsp.close()
                } finally {
                    try {
                        f.close()
                    } catch (e: Exception) {
                    }
                }
                this.checkComplete(t)
            } finally {
                try {
                    c.close()
                } catch (e: Exception) {
                }
            }
        } catch (e: Exception) {
            this.fail(t, "下载失败：${e}")
        }
    }

    private func checkComplete(t: DownloadTask): Unit {
        var completed = false
        synchronized(this.lock) {
            if (t.segments.size > 0) {
                var all = true
                for (s in t.segments) {
                    if (!s.done()) {
                        all = false
                    }
                }
                if (all && t.size > 0) {
                    t.downloaded = t.size
                    t.status = "completed"
                    t.speed = 0.0
                    completed = true
                }
            }
        }
        if (completed) {
            this.saveStateNow()
        }
    }

    private func fail(t: DownloadTask, message: String): Unit {
        synchronized(this.lock) {
            t.error = message
            t.speed = 0.0
            if (!t.paused) {
                t.status = "error"
                t.generation = t.generation + 1
            }
        }
        this.saveStateNow()
    }

    /* ===== FTP：控制连接 + 被动模式数据连接（单连接，REST 断点续传） ===== */

    private func startFtp(t: DownloadTask): Unit {
        spawn {
            this.downloadFtp(t)
        }
    }

    private func downloadFtp(t: DownloadTask): Unit {
        let parsed = parseFtpTarget(t.url)
        if (parsed.isNone()) {
            this.fail(t, "FTP 链接格式不正确")
            return
        }
        let target = parsed.getOrThrow()
        var ctrlOpt: Option<FtpControl> = None
        var dataOpt: Option<TcpSocket> = None
        var fileOpt: Option<File> = None
        try {
            try {
                Directory.create(Path(t.path).parent, recursive: true)
            } catch (e: Exception) {
            }

            let ctrl = FtpControl(target.host, target.port)
            ctrlOpt = Some(ctrl)
            ctrl.login(target.user, target.password)
            ctrl.binaryMode()
            let remoteSize = ctrl.fileSize(target.path)

            var localSize: Int64 = 0
            if (exists(Path(t.path))) {
                try {
                    let probeFile = File(Path(t.path), Read)
                    try {
                        localSize = probeFile.info.size
                    } finally {
                        probeFile.close()
                    }
                } catch (e: Exception) {
                    localSize = 0
                }
            }
            if (remoteSize > 0 && localSize >= remoteSize) {
                synchronized(this.lock) {
                    t.size = remoteSize
                    t.downloaded = remoteSize
                    t.lastBytes = remoteSize
                    t.status = "completed"
                    t.speed = 0.0
                    t.error = ""
                }
                this.saveStateNow()
                return
            }
            if (remoteSize > 0 && localSize > remoteSize) {
                localSize = 0
            }

            var offset = localSize
            if (offset > 0 && !ctrl.resumeFrom(offset)) {
                // 服务器不支持 REST：只能从头写，避免旧字节混进新文件
                offset = 0
            }
            if (offset == 0) {
                try {
                    let reset = File(Path(t.path), Write)
                    reset.close()
                } catch (e: Exception) {
                    this.fail(t, "无法创建文件：${e}")
                    return
                }
            }

            var gen = 0
            var run = false
            synchronized(this.lock) {
                gen = t.generation
                if (!t.paused && t.status == "downloading") {
                    if (remoteSize > 0) {
                        t.size = remoteSize
                    }
                    t.downloaded = offset
                    t.lastBytes = offset
                    t.error = ""
                    run = true
                }
            }
            if (!run) {
                return
            }

            let passive = ctrl.passive()
            var data: TcpSocket
            try {
                data = connectFtpData(passive.host, passive.port)
            } catch (e: Exception) {
                // NAT 后的服务器可能回私网/0.0.0.0 地址，退回控制连接对端
                data = connectFtpData(target.host, passive.port)
            }
            dataOpt = Some(data)

            ctrl.retrieve(target.path)

            let f = File(Path(t.path), ReadWrite)
            fileOpt = Some(f)
            f.seek(SeekPosition.Begin(offset))

            let buf = Array<UInt8>(64 * 1024, repeat: 0)
            var pausedHere = false
            var generationLost = false
            while (true) {
                synchronized(this.lock) {
                    if (t.generation != gen || t.paused || t.status != "downloading") {
                        pausedHere = t.paused || t.status == "paused"
                        generationLost = true
                    }
                }
                if (generationLost) {
                    break
                }
                var n: Int64 = 0
                var timedOut = false
                try {
                    n = data.read(buf)
                } catch (e: SocketTimeoutException) {
                    timedOut = true
                }
                if (timedOut) {
                    continue
                }
                if (n <= 0) {
                    break
                }
                var commit = false
                synchronized(this.lock) {
                    if (t.generation == gen && !t.paused && t.status == "downloading") {
                        f.write(buf[0..n])
                        t.downloaded = t.downloaded + n
                        commit = true
                    }
                }
                if (!commit) {
                    pausedHere = true
                    break
                }
                this.throttle(n)
            }
            try {
                data.close()
            } catch (e: Exception) {
            }
            dataOpt = None

            if (generationLost) {
                return
            }

            var serverDone = true
            try {
                serverDone = ctrl.finish()
            } catch (e: Exception) {
                serverDone = false
            }

            var completed = false
            var shortTransfer = false
            synchronized(this.lock) {
                if (t.generation == gen && !t.paused && t.status == "downloading") {
                    if (remoteSize > 0) {
                        if (t.downloaded >= t.size) {
                            t.downloaded = t.size
                            t.status = "completed"
                            t.speed = 0.0
                            completed = true
                        } else {
                            shortTransfer = true
                        }
                    } else {
                        t.size = t.downloaded
                        t.status = "completed"
                        t.speed = 0.0
                        completed = true
                    }
                }
            }
            if (completed) {
                this.saveStateNow()
            } else if (shortTransfer) {
                this.fail(t, "FTP 传输提前结束（服务器未继续发送数据）")
            } else if (!serverDone && !pausedHere) {
                this.fail(t, "FTP 服务器未正常结束传输")
            }
        } catch (e: Exception) {
            let msg = e.message
            if (msg.startsWith("FTP ")) {
                this.fail(t, msg)
            } else {
                this.fail(t, "FTP 下载失败：${msg}")
            }
        } finally {
            match (fileOpt) {
                case Some(f) =>
                    try {
                        f.close()
                    } catch (e: Exception) {
                    }
                case None => ()
            }
            match (dataOpt) {
                case Some(d) =>
                    try {
                        d.close()
                    } catch (e: Exception) {
                    }
                case None => ()
            }
            match (ctrlOpt) {
                case Some(c) =>
                    c.close()
                case None => ()
            }
        }
    }

    /* ===== 磁力：aria2c 侧车 + 本机 JSON-RPC ===== */

    // 防火墙只阻止入站时，DHT/UDP tracker 的回复进不来，磁链会一直卡在"获取元数据"阶段。
    // 内置一组 HTTP tracker：请求与响应都走已建立的 TCP 出站连接，不受入站阻止规则影响。
    private func fallbackBtTrackers(): String {
        return "http://tracker.opentrackr.org:1337/announce," +
               "http://tracker.qu.ax:6969/announce," +
               "http://tracker2.dler.org:80/announce," +
               "http://tracker.dler.com:6969/announce," +
               "http://tracker.renfei.net:8080/announce," +
               "http://tracker.ixuexi.click:6969/announce," +
               "http://tracker.bittor.pw:1337/announce," +
               "http://open.tracker.cl:1337/announce"
    }

    private func ensureAria2(dir: String): Bool {
        synchronized(this.ariaLock) {
            var alive = false
            match (this.ariaProc) {
                case Some(p) => alive = p.isAlive()
                case None => ()
            }
            if (!alive) {
                let exe = resolveAria2Path()
                if (exe.size == 0) {
                    return false
                }
                let args = [
                    "--enable-rpc",
                    "--rpc-listen-all=false",
                    "--rpc-listen-port=${this.ariaPort}",
                    "--rpc-secret=${this.ariaSecret}",
                    "--dir=${dir}",
                    "--continue=true",
                    "--max-overall-download-limit=${this.limitBytes}",
                    "--seed-time=0",
                    "--file-allocation=none",
                    "--bt-save-metadata=true",
                    // 只保留不需要入站监听的发现途径；LPD 走组播监听，被拒后没有收益
                    "--bt-enable-lpd=false",
                    // 出站 HTTP tracker 兜底，防火墙拒绝入站后仍能发现 peer
                    "--bt-tracker=${this.fallbackBtTrackers()}",
                    "--quiet=true",
                    "--summary-interval=0",
                    "--stop-with-process=${getProcessId()}"
                ]
                match (launchHidden(exe, args)) {
                    case Some(p) => this.ariaProc = Some(p)
                    case None => return false
                }
            }
        }
        for (_ in 0..60) {
            if (this.ariaRpc("aria2.getVersion", JsonArray()).isSome()) {
                return true
            }
            sleep(Duration.millisecond * 100)
        }
        return false
    }

    private func ariaRpc(method: String, params: JsonArray): Option<JsonValue> {
        let root = JsonObject()
        root.put("jsonrpc", JsonString("2.0"))
        root.put("id", JsonString("cjdl"))
        root.put("method", JsonString(method))
        let all = JsonArray()
        all.add(JsonString("token:${this.ariaSecret}"))
        for (p in params.getItems()) {
            all.add(p)
        }
        root.put("params", all)
        let client = ClientBuilder()
            .readTimeout(Duration.second * 10)
            .writeTimeout(Duration.second * 10)
            .build()
        try {
            let rsp = client.post("http://127.0.0.1:${this.ariaPort}/jsonrpc", root.toString())
            var text = ""
            try {
                text = StringReader(rsp.body).readToEnd()
            } finally {
                rsp.close()
            }
            let resp = JsonValue.fromStr(text).asObject()
            match (resp.get("result")) {
                case Some(v) => return Some(v)
                case None => return None
            }
        } catch (e: Exception) {
            return None
        } finally {
            try {
                client.close()
            } catch (e: Exception) {
            }
        }
    }

    private func startMagnet(t: DownloadTask): Unit {
        let dir = dirOf(t.path)
        spawn {
            if (!this.ensureAria2(dir)) {
                this.fail(t, "磁力引擎启动失败：未找到 aria2c")
                return
            }
            let params = JsonArray()
            let uris = JsonArray()
            uris.add(JsonString(t.url))
            params.add(uris)
            let opts = JsonObject()
            opts.put("dir", JsonString(dir))
            opts.put("seed-time", JsonString("0"))
            opts.put("continue", JsonString("true"))
            opts.put("bt-max-peers", JsonString(t.threads.toString()))
            params.add(opts)
            match (this.ariaRpc("aria2.addUri", params)) {
                case Some(v) =>
                    match (v.kind()) {
                        case JsonKind.JsString =>
                            let gid = v.asString().getValue()
                            var wasPaused = false
                            synchronized(this.lock) {
                                t.gid = gid
                                if (t.paused || t.status == "paused") {
                                    wasPaused = true
                                } else {
                                    t.status = "downloading"
                                }
                            }
                            if (wasPaused) {
                                this.ariaRpc("aria2.pause", oneStringParams(gid))
                            }
                            this.saveStateNow()
                        case _ => this.fail(t, "磁力任务返回格式异常")
                    }
                case None => this.fail(t, "磁力任务添加失败，请检查 aria2c 是否被防火墙阻止（已启用出站 tracker 兜底）")
            }
        }
    }

    private func pollMagnet(t: DownloadTask, gid: String): Unit {
        let params = JsonArray()
        params.add(JsonString(gid))
        let keys = JsonArray()
        for (k in ["totalLength", "completedLength", "downloadSpeed", "status", "errorMessage", "followedBy"]) {
            keys.add(JsonString(k))
        }
        params.add(keys)
        match (this.ariaRpc("aria2.tellStatus", params)) {
            case Some(v) =>
                match (v.kind()) {
                    case JsonKind.JsObject =>
                        let o = v.asObject()
                        var nextGid = ""
                        match (o.get("followedBy")) {
                            case Some(fb) =>
                                match (fb.kind()) {
                                    case JsonKind.JsArray =>
                                        for (item in fb.asArray().getItems()) {
                                            match (item.kind()) {
                                                case JsonKind.JsString =>
                                                    if (nextGid.size == 0) {
                                                        nextGid = item.asString().getValue()
                                                    }
                                                case _ => ()
                                            }
                                        }
                                    case _ => ()
                                }
                            case None => ()
                        }
                        if (nextGid.size > 0) {
                            // 磁力元数据完成 → aria2 派生真正的内容下载 gid，跟着它继续
                            synchronized(this.lock) {
                                t.gid = nextGid
                                if (!t.paused) {
                                    t.status = "downloading"
                                }
                            }
                            this.saveStateNow()
                            this.pollMagnet(t, nextGid)
                            return
                        }
                        let total = parseI64(jsonString(o, "totalLength", "0"))
                        let done = parseI64(jsonString(o, "completedLength", "0"))
                        let speed = parseI64(jsonString(o, "downloadSpeed", "0"))
                        let st = jsonString(o, "status", "")
                        let err = jsonString(o, "errorMessage", "")
                        synchronized(this.lock) {
                            if (total > 0) {
                                t.size = total
                            }
                            if (done > 0) {
                                t.downloaded = done
                            }
                            if (!t.paused) {
                                if (st == "active" || st == "waiting") {
                                    t.status = "downloading"
                                    t.speed = Float64(speed)
                                } else if (st == "paused") {
                                    t.status = "paused"
                                    t.speed = 0.0
                                } else if (st == "complete") {
                                    t.status = "completed"
                                    t.speed = 0.0
                                    if (t.size > 0) {
                                        t.downloaded = t.size
                                    }
                                } else if (st == "error" || st == "removed") {
                                    t.status = "error"
                                    t.error = err
                                    t.speed = 0.0
                                }
                            } else {
                                t.speed = 0.0
                            }
                        }
                    case _ => ()
                }
            case None => ()
        }
    }

    public func snapshot(): JsonValue {
        let arr = JsonArray()
        var today: Int64 = 0
        synchronized(this.lock) {
            for (t in this.items) {
                arr.add(taskJson(t))
            }
            today = this.statsBytes
        }
        let out = JsonObject()
        out.put("tasks", arr)
        out.put("todayBytes", JsonInt(today))
        return out
    }

    /** 本地日期键（yyyy-MM-dd），用于判断跨日。 */
    private func todayKey(): String {
        return DateTime.now().format("yyyy-MM-dd")
    }

    /**
     * 把所有任务相对上次基线的正增量累加到今日统计。
     * 任务删除或 downloaded 回退时只更新基线、不扣减，保证今日流量只增不减。
     */
    private func accumulateDaily(): Unit {
        let key = this.todayKey()
        synchronized(this.lock) {
            if (this.statsDay != key) {
                // 跨日：清零，并以当前进度重建基线，昨天下载的量不计入今天
                this.statsDay = key
                this.statsBytes = 0
                this.statsDirty = true
                for (t in this.items) {
                    this.byteBaseline[t.id] = t.downloaded
                }
            } else {
                for (t in this.items) {
                    let prev = match (this.byteBaseline.get(t.id)) {
                        case Some(v) => v
                        case None => t.downloaded
                    }
                    if (t.downloaded > prev) {
                        this.statsBytes = this.statsBytes + (t.downloaded - prev)
                        this.statsDirty = true
                    }
                    this.byteBaseline[t.id] = t.downloaded
                }
            }
        }
    }

    private func loadDailyStats(): Unit {
        let key = this.todayKey()
        this.statsDay = key
        try {
            let text = String.fromUtf8(File.readFrom(Path(this.statsFile)))
            let o = JsonValue.fromStr(text).asObject()
            if (jsonString(o, "date", "") == key) {
                let bytes = jsonInt(o, "bytes", 0)
                if (bytes > 0) {
                    this.statsBytes = bytes
                }
            }
        } catch (e: Exception) {
        }
    }

    private func saveDailyStats(): Unit {
        var text = ""
        var pending = false
        synchronized(this.lock) {
            if (this.statsDirty) {
                let o = JsonObject()
                o.put("date", JsonString(this.statsDay))
                o.put("bytes", JsonInt(this.statsBytes))
                text = o.toString()
                this.statsDirty = false
                pending = true
            }
        }
        if (pending) {
            try {
                File.writeTo(Path(this.statsFile), text.toArray())
            } catch (e: Exception) {
            }
        }
    }

    private func saveStateNow(): Unit {
        var text = ""
        synchronized(this.lock) {
            let root = JsonObject()
            let arr = JsonArray()
            for (t in this.items) {
                arr.add(stateTaskJson(t))
            }
            root.put("tasks", arr)
            text = root.toString()
        }
        try {
            File.writeTo(Path(this.stateFile), text.toArray())
        } catch (e: Exception) {
        }
        this.saveDailyStats()
    }
}

func taskJson(t: DownloadTask): JsonObject {
    let o = JsonObject()
    o.put("id", JsonString(t.id))
    o.put("name", JsonString(t.name))
    o.put("type", JsonString(t.kind))
    o.put("size", JsonInt(t.size))
    o.put("downloaded", JsonInt(t.downloaded))
    o.put("progress", JsonFloat(t.progressValue()))
    o.put("speed", JsonFloat(t.speed / 1000000.0))
    o.put("base", JsonFloat(t.baseSpeed))
    o.put("threads", JsonInt(t.threads))
    o.put("status", JsonString(t.status))
    o.put("path", JsonString(t.path))
    o.put("url", JsonString(sanitizeUrl(t.url)))
    o.put("seed", JsonFloat(t.seed))
    o.put("error", JsonString(t.error))
    // 分片进度：每段只暴露区间与已下载字节，供界面按片着色；不含 URL 等敏感字段
    let segs = JsonArray()
    for (s in t.segments) {
        let so = JsonObject()
        so.put("start", JsonInt(s.start))
        so.put("end", JsonInt(s.end))
        so.put("downloaded", JsonInt(s.downloaded))
        segs.add(so)
    }
    o.put("segments", segs)
    return o
}

func stateTaskJson(t: DownloadTask): JsonObject {
    let o = taskJson(t)
    // 状态文件必须保留原始 URL（含凭据）才能续传；快照里的 url 已做脱敏
    o.put("url", JsonString(t.url))
    o.put("range", JsonBool(t.rangeSupported))
    o.put("gid", JsonString(t.gid))
    let segs = JsonArray()
    for (s in t.segments) {
        let so = JsonObject()
        so.put("start", JsonInt(s.start))
        so.put("end", JsonInt(s.end))
        so.put("downloaded", JsonInt(s.downloaded))
        segs.add(so)
    }
    o.put("segments", segs)
    return o
}

func makeSegments(size: Int64, threads: Int64, range: Bool): ArrayList<Segment> {
    let list = ArrayList<Segment>()
    if (!range || size <= 0) {
        list.add(Segment(0, size - 1, 0))
        return list
    }
    let unit: Int64 = 4 * 1024 * 1024
    var n = (size + unit - 1) / unit
    if (n > threads) {
        n = threads
    }
    if (n < 1) {
        n = 1
    }
    let base = size / n
    var start: Int64 = 0
    for (i in 0..n) {
        var end = start + base - 1
        if (i == n - 1) {
            end = size - 1
        }
        list.add(Segment(start, end, 0))
        start = end + 1
    }
    return list
}

func parseContentRangeTotal(value: String): Int64 {
    match (value.indexOf("/")) {
        case Some(at) =>
            try {
                return Int64.parse(value[at + 1..value.size])
            } catch (e: Exception) {
                return 0
            }
        case None => return 0
    }
}

func resolveStateFile(): String {
    var dir = ""
    match (getVariable("LOCALAPPDATA")) {
        case Some(v) =>
            if (v.size > 0) {
                dir = "${v}\\CangjieDL"
            }
        case None => ()
    }
    if (dir.size == 0) {
        dir = "D:\\Downloads\\.cjdl"
    }
    try {
        Directory.create(Path(dir), recursive: true)
    } catch (e: Exception) {
    }
    return "${dir}\\tasks.json"
}

func loadState(path: String): ArrayList<DownloadTask> {
    let out = ArrayList<DownloadTask>()
    if (!exists(Path(path))) {
        return out
    }
    var text = ""
    try {
        text = String.fromUtf8(File.readFrom(Path(path)))
    } catch (e: Exception) {
        return out
    }
    var root: JsonObject
    try {
        root = JsonValue.fromStr(text).asObject()
    } catch (e: Exception) {
        return out
    }
    match (root.get("tasks")) {
        case Some(v) =>
            match (v.kind()) {
                case JsonKind.JsArray =>
                    for (item in v.asArray().getItems()) {
                        match (item.kind()) {
                            case JsonKind.JsObject =>
                                if (let Some(t) <- loadTask(item.asObject())) {
                                    out.add(t)
                                }
                            case _ => ()
                        }
                    }
                case _ => ()
            }
        case None => ()
    }
    return out
}

func loadTask(o: JsonObject): Option<DownloadTask> {
    let id = jsonString(o, "id", "")
    let name = jsonString(o, "name", "")
    let kind = jsonString(o, "type", "http")
    let url = jsonString(o, "url", "")
    if (id.size == 0 || url.size == 0) {
        return None
    }
    let size = jsonInt(o, "size", 0)
    let threads = jsonInt(o, "threads", 8)
    let status = jsonString(o, "status", "paused")
    let base = jsonFloat(o, "base", 0.0)
    let t = DownloadTask(id, name, kind, url, jsonString(o, "path", ""),
                         size, threads, status, base, jsonFloat(o, "seed", 0.0))
    t.downloaded = jsonInt(o, "downloaded", 0)
    t.error = jsonString(o, "error", "")
    t.rangeSupported = jsonBool(o, "range", true)
    t.gid = jsonString(o, "gid", "")
    match (o.get("segments")) {
        case Some(v) =>
            match (v.kind()) {
                case JsonKind.JsArray =>
                    for (item in v.asArray().getItems()) {
                        match (item.kind()) {
                            case JsonKind.JsObject =>
                                let so = item.asObject()
                                t.segments.add(Segment(
                                    jsonInt(so, "start", 0),
                                    jsonInt(so, "end", 0),
                                    jsonInt(so, "downloaded", 0)))
                            case _ => ()
                        }
                    }
                case _ => ()
            }
        case None => ()
    }
    if (t.segments.size > 0) {
        var sum = 0
        for (s in t.segments) {
            sum = sum + s.downloaded
        }
        t.downloaded = sum
    }
    if (t.status == "completed") {
        t.downloaded = t.size
    } else if (t.status == "downloading") {
        // 上次退出时仍在下载：保留状态，交给 resumeInterrupted 自动续跑
        t.paused = false
    } else if (t.status == "error") {
        t.paused = false
    } else {
        t.status = "paused"
        t.paused = true
    }
    t.lastBytes = t.downloaded
    return Some(t)
}

/** 资源嗅探默认文件格式池：常见音视频 / 压缩包 / 镜像 / 文档 / 安装包。 */
func defaultSniffExtensions(): ArrayList<String> {
    let out = ArrayList<String>()
    let builtin = [
        "mp4", "mkv", "avi", "mov", "wmv", "flv", "webm", "m4v", "mpg", "mpeg",
        "mp3", "flac", "wav", "aac", "m4a", "ogg", "opus",
        "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "iso", "img", "dmg",
        "pdf", "epub", "mobi", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
        "apk", "exe", "msi", "msix", "appx", "deb", "rpm", "pkg", "bin",
        "torrent", "crx", "xpi"
    ]
    for (e in builtin) {
        out.add(e)
    }
    return out
}

/** 归一化扩展名：小写、去前导点、只保留字母数字、去重、最多 200 个。 */
func normalizeSniffExtensions(input: ArrayList<String>): ArrayList<String> {
    let out = ArrayList<String>()
    let seen = HashSet<String>()
    for (raw in input) {
        var e = raw.trimAscii().toAsciiLower()
        if (e.startsWith(".")) {
            e = e[1..e.size]
        }
        if (e.size == 0 || e.size > 16) {
            continue
        }
        var valid = true
        for (b in e.toArray()) {
            let isDigit = b >= 48u8 && b <= 57u8
            let isLower = b >= 97u8 && b <= 122u8
            if (!isDigit && !isLower) {
                valid = false
                break
            }
        }
        if (!valid || seen.contains(e)) {
            continue
        }
        seen.add(e)
        out.add(e)
        if (out.size >= 200) {
            break
        }
    }
    return out
}

func jsonString(o: JsonObject, key: String, fallback: String): String {
    match (o.get(key)) {
        case Some(v) =>
            match (v.kind()) {
                case JsonKind.JsString => return v.asString().getValue()
                case _ => return fallback
            }
        case None => return fallback
    }
}

func jsonInt(o: JsonObject, key: String, fallback: Int64): Int64 {
    match (o.get(key)) {
        case Some(v) =>
            match (v.kind()) {
                case JsonKind.JsInt => return v.asInt().getValue()
                case JsonKind.JsFloat => return Int64(v.asFloat().getValue())
                case _ => return fallback
            }
        case None => return fallback
    }
}

func jsonFloat(o: JsonObject, key: String, fallback: Float64): Float64 {
    match (o.get(key)) {
        case Some(v) =>
            match (v.kind()) {
                case JsonKind.JsFloat => return v.asFloat().getValue()
                case JsonKind.JsInt => return Float64(v.asInt().getValue())
                case _ => return fallback
            }
        case None => return fallback
    }
}

func oneStringParams(value: String): JsonArray {
    let arr = JsonArray()
    arr.add(JsonString(value))
    return arr
}

func parseI64(text: String): Int64 {
    try {
        return Int64.parse(text)
    } catch (e: Exception) {
        return 0
    }
}

func dirOf(path: String): String {
    let parent = Path(path).parent.toString()
    if (parent.size == 0) {
        return "D:\\Downloads"
    }
    return parent
}

func resolveAria2Path(): String {
    match (getVariable("CJDL_ARIA2")) {
        case Some(p) =>
            if (p.size > 0 && exists(Path(p))) {
                return p
            }
        case None => ()
    }
    let candidates = [
        "vendor\\aria2\\aria2c.exe",
        "${getWorkingDirectory()}\\vendor\\aria2\\aria2c.exe"
    ]
    for (p in candidates) {
        if (exists(Path(p))) {
            return p
        }
    }
    return "aria2c.exe"
}

func jsonBool(o: JsonObject, key: String, fallback: Bool): Bool {
    match (o.get(key)) {
        case Some(v) =>
            match (v.kind()) {
                case JsonKind.JsBool => return v.asBool().getValue()
                case _ => return fallback
            }
        case None => return fallback
    }
}

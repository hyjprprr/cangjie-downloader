/**
 * engine.cj —— 下载引擎核心
 *
 * 职责
 *   - 持有全部任务（items）与全局可变状态，对外只暴露 snapshot()/addTasks()/toggle() 等少数入口；
 *   - 提供三条下载通道：
 *       http   —— 自研多连接 Range 分片，支持断点续传与全局限速；
 *       magnet —— 外挂 aria2c 侧车，经本机 JSON-RPC 驱动；
 *       ftp    —— 控制连接 + PASV 数据连接，单连接 REST 续传；
 *   - 每秒刷新速度，每两秒把 tasks.json / stats.json 落盘，重启后按分片进度接着下；
 *   - 由 ensureTicker 拉起的后台线程把 snapshot 推给前端。
 *
 * 并发模型
 *   所有可变字段（任务字段、分片计数、统计值）都由 lock 保护；磁盘写入一律放在锁外，
 *   避免慢 IO 卡住界面线程。分片线程的取消不用线程中断，而是 generation「代际」计数：
 *   暂停 / 删除 / 重新开始时 generation +1，线程每轮比对代数，发现不匹配就自行退出。
 */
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

    /** 片段总字节数（区间两端都含，故 +1）。 */
    public func size(): Int64 {
        return this.end - this.start + 1
    }

    /** 本片是否已下满；downloaded 只增不减，用 >= 兼容重复写入。 */
    public func done(): Bool {
        return this.downloaded >= this.size()
    }
}

/**
 * 单个下载任务。
 *
 * size/downloaded 是所有协议共用的进度来源；segments 仅 http 任务使用（ftp 与磁力不切片）。
 * gid 是 aria2 侧的句柄，磁力任务在「元数据下载」阶段和「内容下载」阶段会换成两个不同的值。
 */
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
    // 代际计数：每次暂停 / 删除 / 重开都 +1，下载线程据此判断自己是否已过期
    public var generation: Int64 = 0
    public var paused: Bool = false
    // step() 上一秒看到的 downloaded，用来算瞬时速度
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

    /** 百分比进度，夹在 [0, 100]；未知大小时返回 0（前端据此显示「计算中」）。 */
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

/** probe() 的产物：文件总长 + 服务器是否支持 Range。 */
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
    // 任务 id 的自增序号，拼在时间戳后面防止同一毫秒内碰撞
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
    // limitMbps 换算出的字节/秒，下载线程与 aria2 都用它
    private var limitBytes: Int64 = 0
    private var closeAction: String = "ask"
    private var autoStart: Bool = false
    private var sniffOn: Bool = true
    private var sniffExts: ArrayList<String> = defaultSniffExtensions()
    // 限速用的令牌窗口：rateStart 是窗口起点，rateBytes 是窗口内已放行的字节数
    private let rateLock: Mutex = Mutex()
    private var rateStart: MonoTime = MonoTime.now()
    private var rateBytes: Int64 = 0

    // aria2 侧车：本机 JSON-RPC，随机 secret；--stop-with-process 保证父进程退出时一起结束
    private let ariaLock: Mutex = Mutex()
    private let ariaPort: Int64 = 16800
    private let ariaSecret: String = "cjdl-local-2026"
    private var ariaProc: Option<BackgroundProcess> = None

    /**
     * 读设置 + 载入任务表 + 载入今日统计。
     * 注意这里不启动任何下载线程：真正的续跑在 ensureTicker 里做，避免构造期就拉起网络。
     */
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

    /** 默认下载目录（新建任务时作为 savePath 的兜底值）。 */
    public func defaultDownloadDir(): String {
        synchronized(this.lock) {
            return this.downloadDir
        }
    }

    /** 设置页读取用：把内部字段拼成前端约定的 JSON 结构。 */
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

    /** 返回嗅探扩展名列表的副本，调用方拿到后可随意修改，不影响到引擎内部状态。 */
    public func sniffExtensionsList(): ArrayList<String> {
        synchronized(this.lock) {
            let copy = ArrayList<String>()
            for (e in this.sniffExts) {
                copy.add(e)
            }
            return copy
        }
    }

    /**
     * 保存设置并立即生效。
     *
     * 入参全部做了一次收敛：限速夹到 [0, 1e6] Mbps，closeAction 非法值退回 "ask"，
     * 扩展名走 normalizeSniffExtensions。落盘后同步把新限速推给已启动的 aria2。
     */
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

    /** 读 settings.json；文件缺失或损坏时静默保留字段默认值（首次启动即走这条路径）。 */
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

    /** 写 settings.json；先在锁内拼好字符串再落盘，写失败不抛（设置丢了比崩溃好）。 */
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

    /**
     * HTTP/FTP 分段线程共用的令牌窗口：把全局速率压在 limitBytes/秒附近。
     *
     * 按「窗口内已放行字节数」与「按时间应放行字节数」的差额算出该睡多久，
     * 单次最多睡 1 秒（避免暂停/删除后线程仍长时间挂住）。限速为 0 时直接返回。
     */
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
            // 满一秒就翻页，重新开始计数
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

    /** 把新限速推给正在跑的 aria2；侧车没起来就跳过，下次启动时会带上下限参数。 */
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

    /** 退出前调用：把内存里的任务表立即落盘。 */
    public func flush(): Unit {
        this.saveStateNow()
    }

    /** 生成任务 id：时间戳（毫秒）+ 进程内自增序号，保证唯一且大致有序。 */
    private func nextId(): String {
        this.seq = this.seq + 1
        return "t" + DateTime.now().format("yyyyMMddHHmmssSSS") + "-" + this.seq.toString()
    }

    /* ===== 后台循环与生命周期 ===== */

    /**
     * 首次调用时拉起后台刷新线程：每秒更新速度，每两秒落盘并推送一次 tasks:update。
     *
     * 用 tickerStarted 做单例保护，多个命令同时进来也只会起一个线程。
     * 线程永不退出，随进程结束；ipc 句柄要一直有效，所以只在这里捕获一次。
     */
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

    /**
     * 上次退出时仍在下载的任务：首次进入主界面时自动续跑（paused/error 保持原样）。
     *
     * http 任务如果已有落盘的分片进度，直接复用、**不重新 probe**——
     * 重新探测会按新任务把文件截断，等于白下；只有缺 size/segments 时才重新探测。
     */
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
                // 进度已满但状态没来得及改：直接判决完成，不再发请求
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

    /**
     * 每秒一次的进度刷新。
     *
     * 锁内只做「算差值 + 改状态」，磁力的 RPC 轮询要发网络请求，必须放到锁外做，
     * 否则一次 RPC 超时会把整个界面卡住十秒。
     */
    private func step(): Unit {
        let magnets = ArrayList<DownloadTask>()
        synchronized(this.lock) {
            for (t in this.items) {
                let delta = t.downloaded - t.lastBytes
                t.lastBytes = t.downloaded
                if (t.status == "downloading") {
                    // 一秒钟的增量即字节/秒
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

    /* ===== 任务增删与暂停/恢复 ===== */

    /**
     * 暂停 / 继续二选一开关。
     *
     * 暂停时 generation +1，正在跑的分片线程下一轮就会自行退出；
     * 恢复走 resumeTask，按协议重新拉起对应的下载通道。
     */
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
                    // 磁力任务还要通知 aria2 一起暂停，否则侧车会继续吃带宽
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

    /** 按 id 查任务并恢复；查不到就静默返回（任务可能已被删除）。 */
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

    /**
     * 按协议分派恢复动作：
     *   magnet —— 优先 unpause 原 gid，失败（进程重启过）才重新 addUri；
     *   ftp    —— 换新代际后重连，由 downloadFtp 自己判断 REST 起点；
     *   http   —— 没有分片信息就重新探测，否则复用现有分片。
     */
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

    /**
     * 删除任务：只从列表移除，**不删磁盘文件**（用户可能已经把文件挪走或还想保留）。
     * 磁力任务额外让 aria2 移除句柄与结果，避免侧车里堆垃圾条目。
     */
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

    /**
     * 批量新建任务：新任务插到列表最前面（列表按「新→旧」展示）。
     *
     * 这里只建对象，真正发起下载放在锁外逐个 spawn，避免持锁期间做网络操作。
     */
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

    /* ===== HTTP 分片下载 ===== */

    /**
     * 每个分片线程独立的 HTTP 客户端。
     *
     * 连接池故意设成 1：分片本身就得各走一条连接，共用池反而会互相排队挂住。
     */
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

    /** 异步探测文件信息；失败由 probe 内部把任务标成 error。 */
    private func startProbe(t: DownloadTask): Unit {
        spawn {
            match (this.probe(t)) {
                case Some(info) => this.beginSegments(t, info)
                case None => ()
            }
        }
    }

    /**
     * 探测文件大小与 Range 支持情况。
     *
     * 先发 "Range: bytes=0-0"：回 206 说明支持分片，从 Content-Range 里取总长；
     * 回 200 说明服务器忽略 Range，退化成单连接顺序下载，用 Content-Length 当总长。
     */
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
                            // 形如 "bytes 0-0/12582912"，斜杠后是文件总长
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

    /**
     * 探测成功后的初始化：切分片、置零进度、创建空文件，然后启动各分片线程。
     *
     * 若此刻任务已被暂停，只保留切片结果并把状态改成 paused，不建线程。
     */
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
                // 以 Write 模式打开再关闭 = 截断成空文件，给后续 seek 写入留出空间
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

    /**
     * 续传前的文件自检：文件不在就把分片进度一起归零重建，避免「进度说有、文件没有」。
     * 文件存在则什么都不做，保留已落盘的字节。
     */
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

    /** 为所有未完成的分片各起一个线程；已下满的片段直接跳过。 */
    private func spawnIncomplete(t: DownloadTask, gen: Int64): Unit {
        for (s in t.segments) {
            if (!s.done()) {
                spawn {
                    this.downloadSegment(t, s, gen)
                }
            }
        }
    }

    /**
     * 单个分片的下载主体。
     *
     * 关键点：
     *   1. 从 seg.start + seg.downloaded 续传，Range 头只覆盖本片剩余区间；
     *   2. 读超时按 12 小时计——开了限速后一个大分片可能要下很久，
     *      用默认 30 秒会在中途被判定超时；
     *   3. 每写一块都用 generation 复核：代数变了（暂停/删除/重开）立即停手，
     *      且「写文件 + 计数」必须在同一把锁内完成，否则会出现字节数与文件长度不一致。
     */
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
                // 支持 Range 时应回 206；不支持时服务器会无视 Range 直接回 200，此时按顺序写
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
                            // 读之前校验过一次，写之前再校验一次：期间可能刚被暂停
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

    /** 所有分片都下满则判决完成；完成时把 downloaded 对齐到 size 并立即落盘。 */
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

    /**
     * 统一失败处理：记录原因并把状态置为 error。
     *
     * 已暂停的任务不改成 error（暂停中失败不算错），但仍记录错误文案供详情页展示。
     */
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

    /** FTP 下载入口：开线程，真正的流程在 downloadFtp。 */
    private func startFtp(t: DownloadTask): Unit {
        spawn {
            this.downloadFtp(t)
        }
    }

    /**
     * 一次完整的 FTP 拉取：登录 → TYPE I → SIZE → 比对本地文件长度 → REST → PASV → RETR → 收尾。
     *
     * 续传策略：
     *   - 远端给了 SIZE：本地已有文件长度即断点，等于远端就判完成，超过远端就重下；
     *   - 服务器不支持 REST（resumeFrom 返回 false）：退化成从 0 开始，先把本地文件截断，
     *     否则新旧字节会混在一起；
     *   - 远端不给 SIZE：下多少算多少，结束时用 downloaded 当 size。
     */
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

            // 本地已有文件长度 = 候选断点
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
                // 已经下完（或本地文件更长，比如上次被追加写过），直接判完成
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

            // 记录本次下载的代际；进循环前再确认一次任务仍然是「下载中」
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
                        // 区分「用户暂停」与「状态被别处改掉」，收尾时的报错文案不同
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
                    // 数据连接读超时属正常抖动（服务器暂时没发数据），继续等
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
                // 被暂停/删除/重开：不算失败，保持当前状态即可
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
                            // 数据连接提前断了：进度没到 SIZE 给的量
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
            // FtpControl 抛出的异常已带 "FTP ..." 前缀，直接透出，不再套一层
            if (msg.startsWith("FTP ")) {
                this.fail(t, msg)
            } else {
                this.fail(t, "FTP 下载失败：${msg}")
            }
        } finally {
            // 三条资源各自兜底关闭：任一环节异常都不应泄漏 socket / 文件句柄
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

    /**
     * 确保 aria2c 侧车在跑，并等到 RPC 可用。
     *
     * 几个刻意的参数选择：
     *   --stop-with-process —— 父进程退出时侧车一起结束，不留孤儿进程；
     *   --rpc-listen-all=false —— 只绑 127.0.0.1，避免把 RPC 暴露到局域网；
     *   --bt-enable-lpd=false —— LPD 靠组播监听，被防火墙拒后毫无收益，关掉省事；
     *   --bt-tracker —— 见 fallbackBtTrackers 的说明，是「无入站权限」场景的兜底。
     *
     * 启动后最多等 6 秒（60 × 100ms）探活；超时返回 false，由调用方标失败。
     */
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

    /**
     * 发一条 aria2 JSON-RPC 请求，返回 result 字段；任何异常都折叠成 None。
     *
     * secret 按 aria2 约定塞在 params 第一位（"token:xxx"）。这里每次都新建短连接，
     * 调用频率只有每秒一次，没必要做连接复用。
     */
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

    /**
     * 把磁链交给 aria2。
     *
     * 返回的 gid 只是「元数据任务」的句柄，真正的文件下载会派生新 gid，
     * 由 pollMagnet 的 followedBy 跟进。若此刻任务已处于暂停态，添加后立刻 pause。
     */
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
                                // 添加动作本身会让侧车开始下载，暂停态要立刻按回去
                                this.ariaRpc("aria2.pause", oneStringParams(gid))
                            }
                            this.saveStateNow()
                        case _ => this.fail(t, "磁力任务返回格式异常")
                    }
                case None => this.fail(t, "磁力任务添加失败，请检查 aria2c 是否被防火墙阻止（已启用出站 tracker 兜底）")
            }
        }
    }

    /**
     * 轮询磁力任务状态（每秒一次）。
     *
     * 两种情况要特别处理：
     *   1. followedBy 非空 —— 元数据下完了，aria2 派生了内容下载的新 gid，切过去继续轮询；
     *   2. error / removed —— 侧车侧失败，把 errorMessage 抄进任务并置 error。
     * 暂停中的任务只更新 gid 与进度，不改状态，避免覆盖用户操作。
     */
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
                                                    // 只跟第一个派生任务（多文件种子也只取首个）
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
                                // aria2 的状态名映射到本应用的四态：active/waiting → downloading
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

    /* ===== 快照与持久化 ===== */

    /**
     * 给前端的完整快照：{ tasks: [...], todayBytes: N }。
     * 每秒推送一次，字段尽量扁平，减少前端解析成本。
     */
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

    /** 读 stats.json；只认当天记录，隔天的旧数据直接忽略（相当于清零）。 */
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

    /** 脏标记才写盘；先在锁内拼字符串，落盘在锁外。 */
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

    /**
     * 任务表落盘（tasks.json），顺带刷一次今日统计。
     *
     * 每两秒被 ticker 调一次，暂停/删除/完成等关键时刻也会显式调用。
     * 序列化在锁内完成，写文件在锁外，避免 IO 阻塞其它线程。
     */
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

/* ===== 模块级工具函数（序列化 / 切片 / 路径解析 / JSON 取值） ===== */

/**
 * 任务的对外视图（推给前端）。
 *
 * 与 stateTaskJson 的区别：这里 url 经过 sanitizeUrl 脱敏、speed 换算成 MB/s，
 * 且不带 gid / range 这类只对续传有意义的内部字段。
 */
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

/** 落盘用的任务视图：在 taskJson 基础上补回原始 URL、Range 支持与 aria2 gid。 */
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

/**
 * 按 4 MB 一格切分片，片数上限取 threads，且不超过按格数算出的段数。
 *
 * 不支持 Range 或大小未知时退化成单段 [0, size-1]，由 downloadSegment 顺序写。
 * 最后一段吃掉除不尽剩下的尾巴，保证 [0, size-1] 被完整覆盖。
 */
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

/** 从 "bytes 0-0/12582912" 里取斜杠后的总长度；解析失败返回 0。 */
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

/**
 * 状态目录：优先 %LOCALAPPDATA%\CangjieDL，取不到环境变量时退到 D:\Downloads\.cjdl。
 * 目录不存在就建出来；返回的始终是 tasks.json 的完整路径。
 */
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

/** 读 tasks.json 还原任务列表；文件缺失、JSON 损坏、单条记录非法都只跳过，不影响其余任务。 */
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

/**
 * 还原单个任务，并校正几个易失字段：
 *   - downloaded 以分片进度之和为准（分片是原子事实，顶层字段可能落后一拍）；
 *   - completed 任务强制对齐到 size；
 *   - 只有 downloading 与 error 保持可续跑（paused = false），其余一律视为暂停。
 */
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
        // 长度上限 16 挡住超长垃圾串；空串直接丢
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

/* --- JSON 取值：类型不符或键缺失一律返回 fallback，不抛异常 --- */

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
                // JSON 里出现 1.0 这种浮点写法也接受，截断成整数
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

/* --- 其它小工具 --- */

/** 只有一个字符串参数的 RPC 调用（pause / unpause / remove）用这个包 params。 */
func oneStringParams(value: String): JsonArray {
    let arr = JsonArray()
    arr.add(JsonString(value))
    return arr
}

/** aria2 的数值字段都是字符串，解析失败按 0 处理。 */
func parseI64(text: String): Int64 {
    try {
        return Int64.parse(text)
    } catch (e: Exception) {
        return 0
    }
}

/** 取文件所在目录；path 没有父目录（相对文件名）时退回默认下载目录。 */
func dirOf(path: String): String {
    let parent = Path(path).parent.toString()
    if (parent.size == 0) {
        return "D:\\Downloads"
    }
    return parent
}

/**
 * 定位 aria2c：环境变量 CJDL_ARIA2（单文件包解包后注入）→ 工作目录下的 vendor → 交给 PATH。
 * 返回 "aria2c.exe" 表示「让系统自己找」。
 */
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

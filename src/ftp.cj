package cjDownloader

import std.collection.*
import std.convert.*
import std.net.*
import stdx.encoding.url.*

/** 解析后的 FTP 目标；user/password 未给出时按匿名登录处理。 */
class FtpTarget {
    let host: String
    let port: UInt16
    let user: String
    let password: String
    let path: String

    init(host: String, port: UInt16, user: String, password: String, path: String) {
        this.host = host
        this.port = port
        this.user = user
        this.password = password
        this.path = path
    }
}

func connectFtpData(host: String, port: UInt16): TcpSocket {
    let sock = TcpSocket(host, port)
    sock.readTimeout = Duration.second * 3
    sock.writeTimeout = Duration.second * 10
    sock.connect(timeout: Duration.second * 10)
    return sock
}

func parseFtpTarget(raw: String): Option<FtpTarget> {
    try {
        let u = URL.parse(raw)
        if (u.scheme.toAsciiLower() != "ftp" || u.hostName.size == 0) {
            return None
        }
        var user = "anonymous"
        var password = "anonymous@"
        let info = u.userInfo
        let name = info.username()
        if (name.size > 0) {
            user = name
            match (info.password()) {
                case Some(p) => password = p
                case None => password = ""
            }
        }
        var port: UInt16 = 21
        if (u.port.size > 0) {
            let n = Int64.parse(u.port)
            if (n < 1 || n > 65535) {
                return None
            }
            port = UInt16(n)
        }
        var path = u.path
        if (path.size == 0) {
            path = "/"
        }
        return Some(FtpTarget(u.hostName, port, user, password, path))
    } catch (e: Exception) {
        return None
    }
}

class FtpReply {
    let code: Int64
    let text: String

    init(code: Int64, text: String) {
        this.code = code
        this.text = text
    }
}

class PassiveAddr {
    let host: String
    let port: UInt16

    init(host: String, port: UInt16) {
        this.host = host
        this.port = port
    }
}

/**
 * 最小可用的 FTP 控制连接：
 * 登录 → TYPE I → SIZE/REST → PASV → RETR，数据连接单独一条 TCP。
 * 只实现下载所需命令；控制行按字节读到 LF，足够处理多行应答。
 */
class FtpControl {
    private let sock: TcpSocket
    private let peerHost: String

    init(host: String, port: UInt16) {
        this.peerHost = host
        this.sock = TcpSocket(host, port)
        this.sock.readTimeout = Duration.second * 20
        this.sock.writeTimeout = Duration.second * 20
        this.sock.connect(timeout: Duration.second * 20)
    }

    private func sendLine(line: String): Unit {
        this.sock.write((line + "\r\n").toArray())
    }

    private func readLine(): String {
        let bytes = ArrayList<UInt8>()
        let one = Array<UInt8>(1, repeat: 0)
        while (true) {
            let n = this.sock.read(one)
            if (n <= 0) {
                throw Exception("FTP 控制连接已断开")
            }
            let b = one[0]
            if (b == 10u8) {
                break
            }
            if (b != 13u8) {
                bytes.add(b)
            }
        }
        return String.fromUtf8(bytes.toArray())
    }

    private func readReply(): FtpReply {
        let first = this.readLine()
        let code = replyCode(first)
        var text = first
        let bytes = first.toArray()
        if (bytes.size >= 4 && bytes[3] == 45u8) {
            while (true) {
                let next = this.readLine()
                text = text + "\n" + next
                let nb = next.toArray()
                if (nb.size >= 4 && nb[3] == 32u8 && replyCode(next) == code) {
                    break
                }
            }
        }
        return FtpReply(code, text)
    }

    private func expect(codes: Array<Int64>, action: String): FtpReply {
        let r = this.readReply()
        for (c in codes) {
            if (r.code == c) {
                return r
            }
        }
        throw Exception("${action}失败：${r.text}")
    }

    func login(user: String, password: String): Unit {
        this.expect([220], "FTP 连接")
        this.sendLine("USER ${user}")
        let r = this.readReply()
        if (r.code == 331) {
            this.sendLine("PASS ${password}")
            let p = this.readReply()
            if (p.code == 230 || p.code == 202) {
                return
            }
            if (p.code == 530) {
                throw Exception("FTP 登录失败：用户名或密码错误（530）")
            }
            throw Exception("FTP 登录失败：${p.text}")
        }
        if (r.code == 230) {
            return
        }
        if (r.code == 530) {
            throw Exception("FTP 登录失败：用户名或密码错误（530）")
        }
        throw Exception("FTP 登录失败：${r.text}")
    }

    func binaryMode(): Unit {
        this.sendLine("TYPE I")
        this.expect([200], "切换二进制模式")
    }

    /** 返回远端文件大小；服务器不支持 SIZE 时返回 -1（此时按流式下载）。 */
    func fileSize(path: String): Int64 {
        this.sendLine("SIZE ${path}")
        let r = this.readReply()
        if (r.code != 213) {
            return -1
        }
        return digitsAfterCode(r.text)
    }

    /** 断点续传起点；服务器不支持 REST 时返回 false，由调用方从头下载。 */
    func resumeFrom(offset: Int64): Bool {
        if (offset <= 0) {
            return true
        }
        this.sendLine("REST ${offset}")
        let r = this.readReply()
        return r.code == 350
    }

    func passive(): PassiveAddr {
        this.sendLine("PASV")
        let r = this.expect([227], "进入被动模式")
        let parts = r.text.split(",")
        if (parts.size < 6) {
            throw Exception("FTP 被动模式地址无效：${r.text}")
        }
        var nums = Array<Int64>(6, repeat: 0)
        for (i in 0..6) {
            nums[i] = digitsOnly(parts[parts.size - 6 + i])
            if (nums[i] < 0) {
                throw Exception("FTP 被动模式地址无效：${r.text}")
            }
        }
        let port = UInt16(nums[4] * 256 + nums[5])
        var host = "${nums[0]}.${nums[1]}.${nums[2]}.${nums[3]}"
        if (nums[0] == 0) {
            host = this.peerHost
        }
        return PassiveAddr(host, port)
    }

    func retrieve(path: String): Unit {
        this.sendLine("RETR ${path}")
        this.expect([125, 150], "开始下载")
    }

    /** 数据连接关闭后读取 226/250，确认服务器端正常收尾。 */
    func finish(): Bool {
        let r = this.readReply()
        return r.code == 226 || r.code == 250
    }

    func close(): Unit {
        try {
            this.sendLine("QUIT")
        } catch (e: Exception) {
        }
        try {
            this.sock.close()
        } catch (e: Exception) {
        }
    }
}

func replyCode(line: String): Int64 {
    let b = line.toArray()
    if (b.size < 3) {
        return 0
    }
    if (b[0] < 48u8 || b[0] > 57u8 || b[1] < 48u8 || b[1] > 57u8 || b[2] < 48u8 || b[2] > 57u8) {
        return 0
    }
    return Int64(b[0] - 48u8) * 100 + Int64(b[1] - 48u8) * 10 + Int64(b[2] - 48u8)
}

/** 跳过三位应答码和空白后，取紧接着的一段数字（SIZE 的应答是 "213 12582912"）。 */
func digitsAfterCode(text: String): Int64 {
    let b = text.toArray()
    var i = 3
    while (i < b.size && (b[i] < 48u8 || b[i] > 57u8)) {
        i = i + 1
    }
    var value: Int64 = 0
    var any = false
    while (i < b.size && b[i] >= 48u8 && b[i] <= 57u8) {
        any = true
        value = value * 10 + Int64(b[i] - 48u8)
        i = i + 1
    }
    if (!any) {
        return -1
    }
    return value
}

/** 只保留数字并拼成一个整数；没有数字返回 -1。 */
func digitsOnly(text: String): Int64 {
    var value: Int64 = 0
    var any = false
    for (b in text.toArray()) {
        if (b >= 48u8 && b <= 57u8) {
            any = true
            value = value * 10 + Int64(b - 48u8)
        }
    }
    if (!any) {
        return -1
    }
    return value
}

/** 详情页展示/前端快照里去密码：ftp://user:secret@host/path → ftp://user:***@host/path */
func sanitizeUrl(raw: String): String {
    let b = raw.toArray()
    var schemeEnd = -1
    var i = 0
    while (i + 2 < b.size) {
        if (b[i] == 58u8 && b[i + 1] == 47u8 && b[i + 2] == 47u8) {
            schemeEnd = i + 3
            break
        }
        i = i + 1
    }
    if (schemeEnd < 0) {
        return raw
    }
    var authorityEnd = b.size
    for (j in schemeEnd..b.size) {
        if (b[j] == 47u8) {
            authorityEnd = j
            break
        }
    }
    var at = -1
    var colon = -1
    for (j in schemeEnd..authorityEnd) {
        if (b[j] == 64u8) {
            at = j
        } else if (b[j] == 58u8 && at < 0) {
            colon = j
        }
    }
    if (at < 0 || colon < 0 || colon > at) {
        return raw
    }
    let out = ArrayList<UInt8>()
    for (j in 0..(colon + 1)) {
        out.add(b[j])
    }
    out.add(42u8)
    out.add(42u8)
    out.add(42u8)
    for (j in at..b.size) {
        out.add(b[j])
    }
    return String.fromUtf8(out.toArray())
}
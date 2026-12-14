//
//  RawHTTP.swift
//  TikTokNoMark
//
//  手写 HTTP/1.1 客户端（基于 Network.framework + TLS）。
//
//  为什么需要它：
//    TikTok 的 CDN（Akamai）对没有 Referer 的请求返回 403 Access Denied。
//    在 iOS 上，URLRequest.setValue(_:forHTTPHeaderField:"Referer") 和
//    URLSessionConfiguration.httpAdditionalHeaders 都**没能把 Referer 发出去**
//    （两版 App 实测都是 403，而同一台机器上 Python 带 Referer 就 200）。
//
//    这里自己拼请求报文，Referer 一定在 HTTP 头里，不依赖 URLSession 的行为。
//
//  特点：
//    - 强制 HTTP/1.1（禁用 ALPN）
//    - 支持 302 重定向跟随
//    - 支持 chunked transfer-encoding
//    - 报告下载进度
//

import Foundation
import Network
import Security

enum RawHTTPError: LocalizedError {
    case badURL
    case connect(String)
    case timeout
    case badResponse(String)
    case status(Int, String)

    var errorDescription: String? {
        switch self {
        case .badURL:               return "URL 无效"
        case .connect(let s):       return "连接失败：\(s)"
        case .timeout:              return "网络超时"
        case .badResponse(let s):   return "响应格式异常：\(s)"
        case .status(let c, let s): return "HTTP \(c) \(s)"
        }
    }
}

final class RawHTTP {

    private let queue = DispatchQueue(label: "cn.yg.tiktoknomark.rawhttp")

    /// 发起一次 GET，返回最终 body（自动跟随重定向）
    /// - Parameter onProgress: (已接收字节, 总字节)；总字节未知时为 0
    func get(url: URL,
             headers: [String: String],
             timeout: TimeInterval = 60,
             maxRedirects: Int = 5,
             onProgress: ((Int64, Int64) -> Void)? = nil) throws -> Data {

        var current = url
        var hops = 0

        while true {
            let (status, hdrs, body) = try requestOnce(url: current, headers: headers,
                                                       timeout: timeout, onProgress: onProgress)
            switch status {
            case 200, 206:
                return body
            case 301, 302, 303, 307, 308:
                hops += 1
                if hops > maxRedirects { throw RawHTTPError.badResponse("重定向次数过多") }
                guard let loc = hdrs["location"], let next = URL(string: loc, relativeTo: current) else {
                    throw RawHTTPError.badResponse("重定向缺少 Location")
                }
                current = next
                continue
            default:
                let snippet = String(data: body.prefix(160), encoding: .utf8)?
                    .replacingOccurrences(of: "\n", with: " ") ?? ""
                throw RawHTTPError.status(status, snippet)
            }
        }
    }

    // MARK: - 单次请求

    private func requestOnce(url: URL,
                             headers: [String: String],
                             timeout: TimeInterval,
                             onProgress: ((Int64, Int64) -> Void)?)
    throws -> (Int, [String: String], Data) {

        guard let scheme = url.scheme?.lowercased(), scheme == "https",
              let host = url.host else {
            throw RawHTTPError.badURL
        }
        let port = UInt16(url.port ?? 443)

        // 【重要】不能用 url.path / url.query —— 它们会解码百分号编码。
        // TikTok 直链的签名参数里有 %3D%3D、%2F 之类，解码后签名就失效，
        // CDN 会把它当成伪造请求直接断开（表现为收到 0 字节）。
        // 这里从 absoluteString 原样截取 path+query，一个字符都不动。
        let path = Self.rawRequestTarget(url)

        // ---- 建立 TLS 连接 ----
        //
        // 注意 ALPN：不能留空。Akamai 对「ClientHello 里没有 ALPN 扩展」的连接
        // 会在握手后直接断开（表现为收到 0 字节）。这里显式声明只支持 http/1.1，
        // 服务器就会按 HTTP/1.1 回响应。
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_add_tls_application_protocol(tlsOptions.securityProtocolOptions, "http/1.1")
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, host)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = 20

        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true

        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw RawHTTPError.badURL }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)

        let ready = DispatchSemaphore(value: 0)
        var connErr: String?
        var settled = false

        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if !settled { settled = true; ready.signal() }
            case .failed(let e):
                if !settled { settled = true; connErr = e.localizedDescription; ready.signal() }
            case .waiting(let e):
                if !settled { settled = true; connErr = e.localizedDescription; ready.signal() }
            default:
                break
            }
        }
        conn.start(queue: queue)

        if ready.wait(timeout: .now() + timeout) == .timedOut {
            conn.cancel()
            throw RawHTTPError.timeout
        }
        if let e = connErr {
            conn.cancel()
            throw RawHTTPError.connect(e)
        }

        defer { conn.cancel() }

        // ---- 拼请求报文（Referer 就在这里，一定发出去）----
        var h = headers
        h["Connection"] = "close"          // 响应完直接断，方便判断结束
        h["Accept-Encoding"] = "identity" // 不压缩，免得还要解 gzip

        var reqText = "GET \(path) HTTP/1.1\r\n"
        reqText += "Host: \(host)\r\n"
        for (k, v) in h {
            reqText += "\(k): \(v)\r\n"
        }
        reqText += "\r\n"

        try send(conn, Data(reqText.utf8), timeout: timeout)

        // ---- 收数据 ----
        var raw = Data()
        while true {
            let chunk = try receive(conn, timeout: timeout)
            if chunk.isEmpty { break }     // 对端关闭
            raw.append(chunk)
        }

        // ---- 拆响应 ----
        let sep = Data("\r\n\r\n".utf8)
        guard let range = raw.range(of: sep) else {
            // 失败时把实际发出的报文回显出来，方便定位（只取前 420 字符）
            let plain = reqText.replacingOccurrences(of: "\r\n", with: "\\n")
            let preview = String(plain.prefix(420))
            if raw.isEmpty {
                throw RawHTTPError.badResponse(
                    "服务器没返回任何数据（收到 0 字节）。实际发出的请求：\(preview)")
            }
            let head = String(data: raw.prefix(120), encoding: .utf8) ?? "<二进制>"
            throw RawHTTPError.badResponse(
                "响应头不完整（收到 \(raw.count) 字节）：\(head)｜请求：\(preview)")
        }
        let headText = String(data: raw[..<range.lowerBound], encoding: .utf8) ?? ""
        var body = Data(raw[range.upperBound...])

        var lines = headText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { throw RawHTTPError.badResponse("空响应") }
        lines.removeFirst()

        let parts = statusLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw RawHTTPError.badResponse("状态行异常：\(statusLine)")
        }

        var hdrs: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let idx = line.firstIndex(of: ":") else { continue }
            let key = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
            hdrs[key] = val
        }

        // chunked
        if let te = hdrs["transfer-encoding"]?.lowercased(), te.contains("chunked") {
            body = try Self.decodeChunked(body)
        }

        let total = Int64(hdrs["content-length"] ?? "") ?? 0
        onProgress?(Int64(body.count), total > 0 ? total : Int64(body.count))

        return (status, hdrs, body)
    }

    // MARK: - 请求目标（保留原始百分号编码）

    /// 从 absoluteString 截出 `path?query`，不对百分号做任何解码。
    /// URL.path / URL.query 会解码，导致签名参数被改，CDN 直接断连。
    static func rawRequestTarget(_ url: URL) -> String {
        let s = url.absoluteString
        guard let schemeRange = s.range(of: "://") else { return "/" }
        var rest = s[schemeRange.upperBound...]
        // 去掉 authority 部分（host[:port]），保留从第一个 / 开始的一切
        if let slash = rest.firstIndex(of: "/") {
            let target = String(rest[slash...])
            return target.isEmpty ? "/" : target
        }
        return "/"
    }

    // MARK: - 收发

    private func send(_ conn: NWConnection, _ data: Data, timeout: TimeInterval) throws {
        let sem = DispatchSemaphore(value: 0)
        var err: String?
        conn.send(content: data, completion: .contentProcessed { e in
            if let e = e { err = e.localizedDescription }
            sem.signal()
        })
        if sem.wait(timeout: .now() + timeout) == .timedOut { throw RawHTTPError.timeout }
        if let e = err { throw RawHTTPError.connect("发送失败：\(e)") }
    }

    private func receive(_ conn: NWConnection, timeout: TimeInterval) throws -> Data {
        let sem = DispatchSemaphore(value: 0)
        var result: Data?
        var err: String?
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, isComplete, e in
            if let e = e { err = e.localizedDescription }
            result = data
            if isComplete { /* 会让下一次 receive 立刻返回空 */ }
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeout) == .timedOut { throw RawHTTPError.timeout }
        if let e = err { throw RawHTTPError.connect("接收失败：\(e)") }
        return result ?? Data()
    }

    // MARK: - chunked 解码

    static func decodeChunked(_ input: Data) throws -> Data {
        var out = Data()
        var i = input.startIndex
        let crlf = Data("\r\n".utf8)

        while i < input.endIndex {
            // 找这一块的长度行
            guard let lineEnd = input.range(of: crlf, in: i..<input.endIndex) else {
                out.append(input[i...])
                break
            }
            let lineData = input[i..<lineEnd.lowerBound]
            let line = String(data: lineData, encoding: .utf8) ?? ""
            let sizeText = line.split(separator: ";").first.map(String.init) ?? ""
            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16) else {
                throw RawHTTPError.badResponse("chunked 长度非法：\(line)")
            }
            if size == 0 { break }  // 结束块

            let dataStart = lineEnd.upperBound
            let dataEnd = input.index(dataStart, offsetBy: size, limitedBy: input.endIndex) ?? input.endIndex
            out.append(input[dataStart..<dataEnd])

            // 跳过块尾 CRLF
            var next = dataEnd
            if let tailEnd = input.range(of: crlf, in: next..<input.endIndex) {
                next = tailEnd.upperBound
            } else {
                next = input.endIndex
            }
            i = next
        }
        return out
    }
}

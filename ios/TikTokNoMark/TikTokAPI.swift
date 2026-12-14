//
//  TikTokAPI.swift
//  TikTokNoMark
//
//  解析核心：TikTok 官方 embed 播放器链路
//
//  1) GET https://www.tiktok.com/embed/v2/<aweme_id>   → 页面里带 embedToken (JWT)
//  2) GET https://www.tiktok.com/player/api/v1/items?item_ids=<id>&aid=1988&…
//         header x-tt-embed-token: <token>
//         → items[0].video_info.profiles[].play_addr.url_list 就是无水印直链
//  3) 下载这个直链必须带 Referer: https://www.tiktok.com/ ，否则 403
//

import Foundation

/// 阻止自动跟随重定向，用来逐跳分析短链
private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class TikTokAPI {

    static let shared = TikTokAPI()

    /// iOS Safari 的 UA —— 实测这个 UA 走官方链路完全正常
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_2 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.2 Mobile/15E148 Safari/604.1"

    private let session: URLSession
    private let noRedirectSession: URLSession
    private let redirectDelegate = NoRedirectDelegate()

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 180
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpAdditionalHeaders = [
            "Accept-Language": "en-US,en;q=0.9",
            "Accept-Encoding": "gzip, deflate",
        ]
        session = URLSession(configuration: cfg)
        noRedirectSession = URLSession(configuration: cfg,
                                       delegate: redirectDelegate,
                                       delegateQueue: nil)
    }

    // MARK: - 主入口

    /// 从任意文本（链接 / 短链 / 分享文案 / 纯 ID）解析出一个视频
    func resolve(_ raw: String) async throws -> VideoItem {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw TTError.badInput("先粘贴链接") }

        let awemeId = try await extractAwemeId(from: text)

        // token 有时效，失败就重取一次
        var lastError: Error = TTError.noToken
        for attempt in 0..<2 {
            do {
                let token = try await fetchEmbedToken(awemeId)
                let raw = try await fetchItem(awemeId, token: token)
                return try buildItem(raw, awemeId: awemeId)
            } catch {
                lastError = error
                if attempt == 0 { try? await Task.sleep(nanoseconds: 700_000_000) }
            }
        }
        throw lastError
    }

    // MARK: - 输入 → aweme_id

    private func extractAwemeId(from text: String) async throws -> String {
        // 1. 标准视频链接
        if let id = Self.firstMatch(text, #"tiktok\.com/(?:@[^/\s]+/)?(?:video|photo)/(\d{15,25})"#) {
            return id
        }

        // 2. 短链：逐跳展开
        if text.contains("vm.tiktok.com") || text.contains("vt.tiktok.com") || text.contains("tiktok.com/t/"),
           let urlStr = Self.firstMatch(text, #"https?://[^\s<>"']+"#) {
            if let id = await followShortLink(urlStr) { return id }
            throw TTError.badInput("短链没能展开（可能已失效，或视频已删除）。把短链在 Safari 打开，复制跳转后的完整链接")
        }

        // 3. 任意 URL 里的 /video/<id>
        if let id = Self.firstMatch(text, #"/video/(\d{15,25})"#) { return id }

        // 4. 纯 ID
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if (15...25).contains(trimmed.count), trimmed.allSatisfy({ $0.isNumber }) { return trimmed }

        // 5. 文本里任意像 ID 的数字串
        if let id = Self.firstMatch(text, #"(?<!\d)(\d{15,25})(?!\d)"#) { return id }

        throw TTError.badInput("没从输入里认出 TikTok 视频 ID")
    }

    /// 逐跳跟踪短链，每跳同时看 Location 头和响应体
    private func followShortLink(_ urlStr: String) async -> String? {
        var current = urlStr
        for _ in 0..<6 {
            guard let url = URL(string: current) else { return nil }
            var req = URLRequest(url: url)
            req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("https://www.tiktok.com/", forHTTPHeaderField: "Referer")
            req.setValue("text/html,application/xhtml+xml,*/*;q=0.8", forHTTPHeaderField: "Accept")

            guard let (data, resp) = try? await noRedirectSession.data(for: req) else { return nil }
            let http = resp as? HTTPURLResponse
            let location = http?.value(forHTTPHeaderField: "Location") ?? ""
            let body = String(data: data, encoding: .utf8) ?? ""

            if let id = Self.firstMatch(location, #"/video/(\d{15,25})"#) { return id }
            if let id = Self.firstMatch(body, #"m\.tiktok\.com/v/(\d{15,25})\.html"#) { return id }
            if let id = Self.firstMatch(body, #"/video/(\d{15,25})"#) { return id }
            if let id = Self.firstMatch(body, #""itemId"\s*:\s*"?(\d{15,25})"#) { return id }

            if location.isEmpty { return nil }
            current = URL(string: location, relativeTo: url)?.absoluteString ?? location
        }
        return nil
    }

    // MARK: - 网络

    private func fetchEmbedToken(_ awemeId: String) async throws -> String {
        guard let url = URL(string: "https://www.tiktok.com/embed/v2/\(awemeId)") else {
            throw TTError.badInput("ID 格式不对")
        }
        var req = URLRequest(url: url)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.tiktok.com/", forHTTPHeaderField: "Referer")
        req.setValue("text/html,application/xhtml+xml,*/*;q=0.8", forHTTPHeaderField: "Accept")

        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw TTError.http(http.statusCode, "embed")
        }
        let html = String(data: data, encoding: .utf8) ?? ""
        if let token = Self.firstMatch(html, #""embedToken"\s*:\s*"([^"]+)""#) {
            return token
        }
        throw TTError.noToken
    }

    private func fetchItem(_ awemeId: String, token: String) async throws -> RawItem {
        var comps = URLComponents(string: "https://www.tiktok.com/player/api/v1/items")
        comps?.queryItems = [
            URLQueryItem(name: "item_ids", value: awemeId),
            URLQueryItem(name: "aid", value: "1988"),
            URLQueryItem(name: "app_name", value: "tiktok_web"),
            URLQueryItem(name: "device_platform", value: "web"),
            URLQueryItem(name: "region", value: "US"),
            URLQueryItem(name: "app_language", value: "en"),
            URLQueryItem(name: "channel", value: "tiktok_web"),
            URLQueryItem(name: "embed_from", value: "oembed"),
            URLQueryItem(name: "player", value: "v1"),
        ]
        guard let url = comps?.url else { throw TTError.badInput("查询参数拼装失败") }

        var req = URLRequest(url: url)
        req.setValue(token, forHTTPHeaderField: "x-tt-embed-token")
        req.setValue("https://www.tiktok.com/embed/v2/\(awemeId)", forHTTPHeaderField: "Referer")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw TTError.http(http.statusCode, "items")
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        let parsed: PlayerResponse
        do {
            parsed = try decoder.decode(PlayerResponse.self, from: data)
        } catch {
            let body = String(data: data, encoding: .utf8)?.prefix(200) ?? ""
            throw TTError.decode("\(error.localizedDescription) \(body)")
        }

        if parsed.statusCode == 40302 { throw TTError.rejected }
        guard let item = parsed.items?.first else {
            throw TTError.noVideo("接口没返回视频数据（status=\(parsed.statusCode ?? 0)）")
        }
        return item
    }

    // MARK: - 归一化

    private func buildItem(_ raw: RawItem, awemeId: String) throws -> VideoItem {
        let vi = raw.videoInfo
        var profiles: [VideoProfile] = []

        for p in vi?.profiles ?? [] {
            guard let urls = p.playAddr?.urlList, !urls.isEmpty else { continue }
            let ordered = Self.ordered(urls)
            let gear = p.gearName ?? ""
            profiles.append(VideoProfile(gear: gear,
                                         height: Self.heightFromGear(gear),
                                         codec: (p.codecType ?? "").lowercased(),
                                         size: p.playAddr?.dataSize ?? 0,
                                         url: ordered[0],
                                         urls: ordered))
        }

        // 有些视频不给 profiles，只有单一 url_list
        if profiles.isEmpty, let urls = vi?.urlList, !urls.isEmpty {
            let ordered = Self.ordered(urls)
            let h = vi?.meta?.height ?? 0
            profiles.append(VideoProfile(gear: h > 0 ? "single_\(h)p" : "single",
                                         height: h,
                                         codec: "",
                                         size: 0,
                                         url: ordered[0],
                                         urls: ordered))
        }

        guard !profiles.isEmpty else {
            throw TTError.noVideo("这个视频没有可用的播放地址（可能已删除或受限）")
        }

        let cover = vi?.originCover?.urlList?.first ?? vi?.cover?.urlList?.first ?? ""

        return VideoItem(id: raw.idStr ?? awemeId,
                         desc: raw.desc ?? "",
                         author: raw.authorInfo?.uniqueId ?? "",
                         nickname: raw.authorInfo?.nickname ?? "",
                         region: raw.region ?? "",
                         cover: cover,
                         duration: vi?.meta?.duration ?? 0,
                         musicTitle: raw.musicInfo?.title ?? "",
                         digg: raw.statisticsInfo?.diggCount ?? 0,
                         profiles: profiles)
    }

    /// CDN 直链优先，/aweme/v1/play/ 这类重定向链排最后
    private static func ordered(_ urls: [String]) -> [String] {
        let direct = urls.filter { !$0.contains("/aweme/v1/play/") }
        let redirect = urls.filter { $0.contains("/aweme/v1/play/") }
        let merged = direct + redirect
        return merged.isEmpty ? urls : merged
    }

    /// 从 gear_name 抠高度：adapt_lowest_1080_1 → 1080
    static func heightFromGear(_ gear: String) -> Int {
        guard let re = try? NSRegularExpression(pattern: #"\d{3,4}"#) else { return 0 }
        let ns = gear as NSString
        let matches = re.matches(in: gear, range: NSRange(location: 0, length: ns.length))
        return matches.compactMap { Int(ns.substring(with: $0.range)) }.max() ?? 0
    }

    /// 默认选档：h264 优先（兼容性最好），再按 分辨率 → 体积 降序
    static func defaultPick(_ profiles: [VideoProfile]) -> Int {
        guard !profiles.isEmpty else { return 0 }
        let h264 = profiles.enumerated().filter { $0.element.codec == "h264" }
        let candidates = h264.isEmpty ? Array(profiles.enumerated()) : h264
        var best = candidates[0]
        for c in candidates.dropFirst() {
            if (c.element.height, c.element.size) > (best.element.height, best.element.size) {
                best = c
            }
        }
        return best.offset
    }

    // MARK: - 小工具

    /// 取正则第一个捕获组（无捕获组则取整体）
    static func firstMatch(_ text: String, _ pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let idx = m.numberOfRanges > 1 ? 1 : 0
        guard idx < m.numberOfRanges else { return nil }
        let r = m.range(at: idx)
        guard r.location != NSNotFound else { return nil }
        return ns.substring(with: r)
    }
}

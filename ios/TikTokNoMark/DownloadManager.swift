//
//  DownloadManager.swift
//  TikTokNoMark
//
//  下载无水印直链（必须带 Referer，否则 403）→ 存到 App 沙盒 → 存入系统相册
//

import Foundation
import Photos
import Combine

final class DownloadManager: ObservableObject {

    enum State: Equatable {
        case idle
        case downloading        // 下载中（进度看 progress）
        case saving             // 写入相册
        case done               // 完成，fileURL 有值
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .downloading, .saving: return true
            default: return false
            }
        }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var progress: Double = 0
    @Published private(set) var fileURL: URL?
    @Published private(set) var savedToPhotos = false

    private let session: URLSession
    private var task: URLSessionDownloadTask?
    private var progressObs: NSKeyValueObservation?

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 300
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData

        // 【关键】TikTok 的 CDN（Akamai）对没有 Referer 的请求直接返回
        // 403 Access Denied —— 实测任何格式的 Referer 都能过，没 Referer 一定 403。
        //
        // 在 URLRequest 上用 setValue 设 Referer 在 iOS 上不可靠（会被吞掉），
        // 所以这里在 session 级别再兜一层：httpAdditionalHeaders 会合并进每个请求。
        cfg.httpAdditionalHeaders = [
            "Referer": "https://www.tiktok.com/",
            "User-Agent": TikTokAPI.userAgent,
            "Accept": "*/*",
            "Accept-Language": "en-US,en;q=0.9",
        ]
        session = URLSession(configuration: cfg)
    }

    // MARK: - 对外入口

    func start(profile: VideoProfile, item: VideoItem) {
        guard !state.isBusy else { return }
        state = .downloading
        progress = 0
        fileURL = nil
        savedToPhotos = false

        Task { [weak self] in
            guard let self else { return }
            do {
                let url = try await self.download(profile: profile, item: item)
                self.onMain {
                    self.fileURL = url
                    self.state = .saving
                }
                do {
                    try await self.saveToPhotos(url)
                    self.onMain {
                        self.savedToPhotos = true
                        self.state = .done
                    }
                } catch {
                    // 存相册失败也保留已下载文件，不算整体失败
                    self.onMain {
                        self.savedToPhotos = false
                        self.state = .done
                    }
                }
            } catch {
                self.onMain { self.state = .failed(error.localizedDescription) }
            }
        }
    }

    func cancel() {
        task?.cancel()
        progressObs?.invalidate()
        progressObs = nil
        state = .idle
        progress = 0
    }

    func reset() {
        if state.isBusy { return }
        state = .idle
        progress = 0
        fileURL = nil
        savedToPhotos = false
    }

    // MARK: - 下载

    private func download(profile: VideoProfile, item: VideoItem) async throws -> URL {
        // 候选地址：优先 CDN 直链（v16 / v19 等），/aweme/v1/play/ 那条是重定向链
        // （实测返回的是 HTML 页面而不是视频），放到最后兜底。
        var candidates = profile.urls.filter { !$0.contains("/aweme/v1/play/") }
        candidates += profile.urls.filter { $0.contains("/aweme/v1/play/") }
        if candidates.isEmpty, let only = URL(string: profile.url)?.absoluteString {
            candidates = [only]
        }

        let reqHeaders: [String: String] = [
            "Referer": "https://www.tiktok.com/",
            "User-Agent": TikTokAPI.userAgent,
            "Accept": "*/*",
            "Accept-Language": "en-US,en;q=0.9",
        ]

        var failures: [String] = []

        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            let hostName = url.host ?? "?"

            do {
                let data: Data = try await Task.detached(priority: .userInitiated) { [weak self] in
                    let http = RawHTTP()
                    return try http.get(url: url, headers: reqHeaders, timeout: 90) { got, total in
                        guard total > 0 else { return }
                        let ratio = min(1.0, Double(got) / Double(total))
                        DispatchQueue.main.async { self?.progress = ratio }
                    }
                }.value

                guard !data.isEmpty else {
                    failures.append("\(hostName)：返回空内容")
                    continue
                }

                let dest = try Self.destination(for: item)
                try? FileManager.default.removeItem(at: dest)
                try data.write(to: dest, options: .atomic)
                return dest

            } catch {
                failures.append("\(hostName)：\(error.localizedDescription)")
                continue
            }
        }

        throw TTError.saveFailed(
            "所有直链都失败了（共试了 \(candidates.count) 个）：\n"
            + failures.joined(separator: "\n")
        )
    }

    // MARK: - 存相册

    private func saveToPhotos(_ url: URL) async throws {
        let status: PHAuthorizationStatus = await withCheckedContinuation { c in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { c.resume(returning: $0) }
        }
        guard status == .authorized || status == .limited else {
            throw TTError.saveFailed("相册权限没给。设置 → TikTokNoMark → 照片 → 允许添加")
        }

        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .video, fileURL: url, options: nil)
            } completionHandler: { ok, err in
                if ok {
                    c.resume()
                } else {
                    c.resume(throwing: TTError.saveFailed(err?.localizedDescription ?? "写入相册失败"))
                }
            }
        }
    }

    // MARK: - 工具

    private func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    /// 文件落在 App 的 Documents/Videos/ 下（可在「文件」App 里看到）
    static func destination(for item: VideoItem) throws -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Videos", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let who = sanitize(item.author.isEmpty ? item.nickname : item.author)
        var base = "\(who.isEmpty ? "tiktok" : who)_\(item.id)"
        let desc = sanitize(String(item.desc.prefix(40)))
        if !desc.isEmpty { base += "_\(desc)" }
        return dir.appendingPathComponent(base + ".mp4")
    }

    private static func sanitize(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\r\n\t")
        return s.components(separatedBy: bad)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

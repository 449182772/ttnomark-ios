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
        guard let url = URL(string: profile.url) else {
            throw TTError.badInput("直链无效，重新解析一次试试")
        }
        var req = URLRequest(url: url)
        // 关键：不带 Referer 会 403（Akamai Access Denied）
        req.setValue("https://www.tiktok.com/", forHTTPHeaderField: "Referer")
        req.setValue(TikTokAPI.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        req.cachePolicy = .reloadIgnoringLocalCacheData

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            let t = session.downloadTask(with: req) { [weak self] tmp, resp, err in
                if let err = err {
                    cont.resume(throwing: err)
                    return
                }
                if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                    let tip = http.statusCode == 403
                        ? "（CDN 拒绝了请求：Referer 没带上，或直链已过期。点「重试」重新解析一次）"
                        : ""
                    cont.resume(throwing: TTError.http(http.statusCode, "下载直链" + tip))
                    return
                }
                guard let tmp = tmp else {
                    cont.resume(throwing: TTError.saveFailed("临时文件不见了"))
                    return
                }
                do {
                    let dest = try Self.destination(for: item)
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.moveItem(at: tmp, to: dest)
                    self?.progressObs?.invalidate()
                    self?.progressObs = nil
                    cont.resume(returning: dest)
                } catch {
                    cont.resume(throwing: TTError.saveFailed(error.localizedDescription))
                }
            }

            self.task = t
            self.progressObs = t.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] p, _ in
                guard let self else { return }
                let v = p.fractionCompleted
                self.onMain { self.progress = v }
            }
            t.resume()
        }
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

//
//  Models.swift
//  TikTokNoMark
//
//  数据模型：把 TikTok 官方 player API 的返回归一化成 App 内部结构
//

import Foundation

// MARK: - 对外使用的模型

/// 一个码率档位
struct VideoProfile: Identifiable, Hashable {
    let gear: String        // 档位名，如 adapt_lowest_1080_1
    let height: Int         // 分辨率高度（从 gear 名里解析）
    let codec: String       // h264 / h265 / 空
    let size: Int           // 文件字节数，0 表示未知
    let url: String         // 首选无水印直链
    let urls: [String]      // 全部候选直链（v16 / v19 / aweme-play 等，按优先级排列）

    var id: String { gear + "#" + String(url.suffix(20)) }

    /// 下拉框里显示的文字
    var display: String {
        var parts: [String] = [gear.isEmpty ? "默认" : gear]
        if height > 0 { parts.append("\(height)p") }
        if !codec.isEmpty { parts.append(codec.uppercased()) }
        if size > 0 { parts.append(Self.humanSize(size)) }
        return parts.joined(separator: " · ")
    }

    /// 兼容性提示：h265 部分播放器不认
    var isH265: Bool { codec.lowercased() == "h265" }

    static func humanSize(_ n: Int) -> String {
        guard n > 0 else { return "—" }
        var v = Double(n)
        for unit in ["B", "KB", "MB", "GB"] {
            if v < 1024 || unit == "GB" {
                return unit == "B" ? "\(Int(v))B" : String(format: "%.1f%@", v, unit)
            }
            v /= 1024
        }
        return String(format: "%.1fGB", v)
    }
}

/// 解析出来的一个视频
struct VideoItem: Identifiable, Hashable {
    let id: String              // aweme_id
    let desc: String            // 文案
    let author: String          // @handle
    let nickname: String        // 昵称
    let region: String
    let cover: String           // 封面 URL
    let duration: Int           // 秒
    let musicTitle: String
    let digg: Int
    let profiles: [VideoProfile]

    var title: String { nickname.isEmpty ? author : nickname }
}

// MARK: - 错误

enum TTError: LocalizedError {
    case badInput(String)
    case http(Int, String)
    case noToken
    case rejected
    case noVideo(String)
    case decode(String)
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .badInput(let s):   return s
        case .http(let c, let u): return "HTTP \(c) \(u)"
        case .noToken:           return "没拿到播放器凭据（视频可能已删除、私密或受区域限制）"
        case .rejected:          return "接口拒绝了这次请求，稍后重试"
        case .noVideo(let s):    return s
        case .decode(let s):     return "数据解析失败：\(s)"
        case .saveFailed(let s): return "保存失败：\(s)"
        }
    }
}

// MARK: - 官方 player API 的原始结构
// 解码时统一用 .convertFromSnakeCase，所以属性名是驼峰形式

struct PlayerResponse: Decodable {
    let items: [RawItem]?
    let statusCode: Int?
}

struct RawItem: Decodable {
    let idStr: String?
    let desc: String?
    let region: String?
    let authorInfo: RawAuthor?
    let musicInfo: RawMusic?
    let statisticsInfo: RawStats?
    let videoInfo: RawVideo?
}

struct RawAuthor: Decodable {
    let uniqueId: String?
    let nickname: String?
}

struct RawMusic: Decodable {
    let title: String?
    let author: String?
}

struct RawStats: Decodable {
    let diggCount: Int?
    let commentCount: Int?
    let shareCount: Int?
}

struct RawVideo: Decodable {
    let profiles: [RawProfile]?
    let urlList: [String]?
    let meta: RawMeta?
    let cover: RawCover?
    let originCover: RawCover?
}

struct RawMeta: Decodable {
    let height: Int?
    let width: Int?
    let duration: Int?
}

struct RawCover: Decodable {
    let urlList: [String]?
}

struct RawProfile: Decodable {
    let gearName: String?
    let codecType: String?
    let playAddr: RawPlayAddr?
}

struct RawPlayAddr: Decodable {
    let dataSize: Int?
    let urlList: [String]?
}

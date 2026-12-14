//
//  ContentView.swift
//  TikTokNoMark
//

import SwiftUI
import UIKit

struct ContentView: View {

    @State private var input = ""
    @State private var item: VideoItem?
    @State private var pickIndex = 0
    @State private var loading = false
    @State private var errorText: String?

    @StateObject private var dm = DownloadManager()
    @FocusState private var inputFocused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    inputCard

                    if let item {
                        resultCard(item)
                    }

                    if let errorText {
                        errorCard(errorText)
                    }

                    footer
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("TikTok 无水印")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    // MARK: - 输入区

    private var inputCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "link")
                    .foregroundStyle(.secondary)
                Text("粘贴链接 / 短链 / 分享文案 / 视频 ID")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            TextEditor(text: $input)
                .focused($inputFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 96)
                .padding(8)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color(.separator), lineWidth: 0.5)
                )
                .overlay(alignment: .topLeading) {
                    if input.isEmpty {
                        Text("https://www.tiktok.com/@user/video/7332…")
                            .font(.footnote)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 16)
                            .allowsHitTesting(false)
                    }
                }

            HStack(spacing: 10) {
                Button {
                    if let s = UIPasteboard.general.string, !s.isEmpty {
                        input = s
                    }
                } label: {
                    Label("粘贴", systemImage: "doc.on.clipboard")
                        .font(.subheadline)
                }
                .buttonStyle(.bordered)

                if !input.isEmpty {
                    Button {
                        input = ""
                        item = nil
                        errorText = nil
                        dm.reset()
                    } label: {
                        Label("清空", systemImage: "xmark.circle")
                            .font(.subheadline)
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()

                Button {
                    Task { await parse() }
                } label: {
                    HStack(spacing: 6) {
                        if loading {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "sparkle.magnifyingglass")
                        }
                        Text(loading ? "解析中" : "解析")
                            .fontWeight(.semibold)
                    }
                    .frame(minWidth: 82)
                }
                .buttonStyle(.borderedProminent)
                .disabled(loading || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 结果卡片

    private func resultCard(_ v: VideoItem) -> some View {
        VStack(alignment: .leading, spacing: 14) {

            // 头部：封面 + 作者信息
            HStack(alignment: .top, spacing: 12) {
                RemoteImage(urlString: v.cover)
                    .frame(width: 64, height: 112)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 6) {
                    Text(v.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)

                    if !v.author.isEmpty {
                        Text("@" + v.author)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 6) {
                        if !v.region.isEmpty { tag(v.region) }
                        if v.duration > 0 { tag("\(v.duration)s") }
                        if v.digg > 0 { tag("♥ " + compact(v.digg)) }
                    }

                    if !v.desc.isEmpty {
                        Text(v.desc)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .padding(.top, 2)
                    }

                    if !v.musicTitle.isEmpty {
                        Text("♪ " + v.musicTitle)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 0)
                }
            }

            Divider()

            // 档位
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("码率档位")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(v.profiles.count) 档")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Picker("档位", selection: $pickIndex) {
                    ForEach(Array(v.profiles.enumerated()), id: \.offset) { idx, p in
                        Text(p.display).tag(idx)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)

                if let p = currentProfile(v), p.isH265 {
                    Text("HEVC / H265 画质更好，但部分老播放器打不开。挑 H264 更保险。")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }

            Divider()

            downloadArea(v)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    @ViewBuilder
    private func downloadArea(_ v: VideoItem) -> some View {
        switch dm.state {
        case .idle:
            Button {
                guard let p = currentProfile(v) else { return }
                dm.start(profile: p, item: v)
            } label: {
                Label("下载无水印视频", systemImage: "arrow.down.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
            }
            .buttonStyle(.borderedProminent)

        case .downloading:
            VStack(spacing: 8) {
                ProgressView(value: dm.progress)
                HStack {
                    Text("下载中 \(Int(dm.progress * 100))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") { dm.cancel() }
                        .font(.caption)
                        .buttonStyle(.borderless)
                }
            }

        case .saving:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在写入相册…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)

        case .done:
            VStack(alignment: .leading, spacing: 10) {
                Label(dm.savedToPhotos ? "已存进相册" : "已下载（相册未写入）",
                      systemImage: dm.savedToPhotos ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(dm.savedToPhotos ? Color.green : Color.orange)

                if !dm.savedToPhotos {
                    Text("文件在「文件」App → 我的 iPhone → TikTokNoMark → Videos。想进相册就在那里长按分享 → 存储视频。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 10) {
                    Button("再下一个") { dm.reset() }
                        .buttonStyle(.bordered)
                        .font(.caption)
                    Spacer()
                }
            }

        case .failed(let msg):
            VStack(alignment: .leading, spacing: 8) {
                Label(msg, systemImage: "xmark.octagon")
                    .font(.caption)
                    .foregroundStyle(.red)
                Button("重试") { dm.reset() }
                    .buttonStyle(.bordered)
                    .font(.caption)
            }
        }
    }

    // MARK: - 错误 / 页脚

    private func errorCard(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var footer: some View {
        VStack(spacing: 4) {
            Text("直链来自 TikTok 官方 embed 播放器接口")
            Text("h264 优先 · 原始无水印文件 · 不二次压缩")
        }
        .font(.caption2)
        .foregroundStyle(.tertiary)
        .padding(.top, 8)
    }

    // MARK: - 逻辑

    private func currentProfile(_ v: VideoItem) -> VideoProfile? {
        guard !v.profiles.isEmpty else { return nil }
        let idx = v.profiles.indices.contains(pickIndex) ? pickIndex : 0
        return v.profiles[idx]
    }

    private func parse() async {
        inputFocused = false
        loading = true
        errorText = nil
        item = nil
        dm.reset()

        do {
            let v = try await TikTokAPI.shared.resolve(input)
            await MainActor.run {
                self.item = v
                self.pickIndex = TikTokAPI.defaultPick(v.profiles)
                self.loading = false
            }
        } catch {
            await MainActor.run {
                self.errorText = error.localizedDescription
                self.loading = false
            }
        }
    }

    private func tag(_ s: String) -> some View {
        Text(s)
            .font(.caption2)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Color(.tertiarySystemFill))
            .clipShape(Capsule())
            .foregroundStyle(.secondary)
    }

    private func compact(_ n: Int) -> String {
        if n >= 10_000 {
            return String(format: "%.1fw", Double(n) / 10_000)
        }
        return "\(n)"
    }
}

// MARK: - 带 Referer 的远程图片

struct RemoteImage: View {
    let urlString: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(Color(.tertiarySystemFill))
                    .overlay(Image(systemName: "photo").foregroundStyle(.tertiary))
            }
        }
        .clipped()
        .task(id: urlString) {
            guard image == nil, let url = URL(string: urlString) else { return }
            var req = URLRequest(url: url)
            req.setValue("https://www.tiktok.com/", forHTTPHeaderField: "Referer")
            req.setValue(TikTokAPI.userAgent, forHTTPHeaderField: "User-Agent")
            if let (data, _) = try? await URLSession.shared.data(for: req),
               let img = UIImage(data: data) {
                await MainActor.run { self.image = img }
            }
        }
    }
}

#Preview {
    ContentView()
}

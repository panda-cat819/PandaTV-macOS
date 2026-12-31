import AVFoundation
import AVKit
import SwiftUI

struct MacAVPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.allowsPictureInPicturePlayback = true
        view.updatesNowPlayingInfoCenter = true
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }
}

enum MacPlayerRequest: Identifiable, Hashable {
    case online(video: VideoItem, group: PlaySourceGroup, startIndex: Int)
    case offline(episodes: [DownloadItem], startIndex: Int)
    case live(channel: LiveChannel)

    var id: String {
        switch self {
        case .online(let v, let g, let idx): return "on_\(v.id)_\(g.id)_\(idx)"
        case .offline(let eps, let idx): return "off_\(eps.first?.id ?? "")_\(idx)"
        case .live(let ch): return "live_\(ch.id)"
        }
    }
}

@MainActor
final class MacPlayerController: ObservableObject {
    let player = AVPlayer()
    @Published var playbackRate: Float = 1.0
    @Published var isPlayingOffline = false
    @Published var statusText = ""
    @Published var skipBannerText: String?
    @Published var canUndoSkip = false

    private var loadedKey: String?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var hasSkippedOutro = false
    private var tick = 0

    private var currentShowTitle = ""
    private var currentVideo: VideoItem?
    private var currentGroup: PlaySourceGroup?
    private var currentOffline: DownloadItem?
    private var currentIndex = 0
    private var onEnded: (() -> Void)?

    var currentSeconds: Double {
        let s = CMTimeGetSeconds(player.currentTime())
        return s.isFinite && s >= 0 ? s : 0
    }

    var currentDuration: Double {
        guard let item = player.currentItem else { return 0 }
        let d = CMTimeGetSeconds(item.duration)
        return d.isFinite && d > 0 ? d : 0
    }

    func load(request: MacPlayerRequest, episodeIndex: Int, onEnded: @escaping () -> Void) {
        let key = "\(request.id)_\(episodeIndex)"
        guard loadedKey != key else { return }
        loadedKey = key
        self.currentIndex = episodeIndex
        self.onEnded = onEnded
        self.hasSkippedOutro = false
        self.tick = 0
        self.skipBannerText = nil
        self.canUndoSkip = false
        self.statusText = ""
        cleanupObservers()

        var assetURL: URL?
        var resumeSec: Double = 0

        switch request {
        case .online(let video, let group, _):
            currentVideo = video
            currentGroup = group
            currentOffline = nil
            currentShowTitle = video.title
            if episodeIndex >= 0 && episodeIndex < group.episodes.count {
                let ep = group.episodes[episodeIndex]
                if let local = MacDownloadManager.shared.completedDownload(for: ep.url),
                   let localURL = MacDownloadManager.shared.localPlayURL(for: local) {
                    assetURL = localURL
                    isPlayingOffline = true
                } else {
                    assetURL = URL(string: ep.url)
                    isPlayingOffline = false
                }
                let saved = HistoryManager.shared.savedPosition(for: video.title, episodeIndex: episodeIndex)
                if saved > 5 { resumeSec = saved }
            }
        case .offline(let episodes, _):
            currentVideo = nil
            currentGroup = nil
            if episodeIndex >= 0 && episodeIndex < episodes.count {
                let ep = episodes[episodeIndex]
                currentOffline = ep
                currentShowTitle = ep.videoTitle
                assetURL = MacDownloadManager.shared.localPlayURL(for: ep)
                isPlayingOffline = true
                let saved = HistoryManager.shared.savedPosition(for: ep.videoTitle, episodeIndex: ep.episodeIndex)
                if saved > 5 { resumeSec = saved }
            }
        case .live(let channel):
            currentVideo = nil
            currentGroup = nil
            currentOffline = nil
            currentShowTitle = channel.name
            assetURL = URL(string: channel.streamURL)
            isPlayingOffline = false
        }

        guard let url = assetURL else {
            statusText = "無法載入影片網址，請嘗試切換其他線路"
            return
        }

        let asset: AVURLAsset = isPlayingOffline
            ? AVURLAsset(url: url)
            : AVURLAsset(url: url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": [
                    "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15"
                ]
            ])

        let item = AVPlayerItem(asset: asset)
        player.replaceCurrentItem(with: item)

        let rule = SkipManager.shared.rule(for: currentShowTitle)
        if resumeSec > 0 {
            player.seek(to: CMTime(seconds: resumeSec, preferredTimescale: 600))
            statusText = "已續播上次位置 \(WatchHistoryItem.formatTime(resumeSec))"
        } else if case .live = request {
            // no skip for live
        } else if SkipManager.shared.globalAutoSkipEnabled && rule.isEnabled && rule.introSeconds > 2 {
            player.seek(to: CMTime(seconds: rule.introSeconds, preferredTimescale: 600))
            skipBannerText = "已自動跳過片頭 \(WatchHistoryItem.formatTime(rule.introSeconds))"
            canUndoSkip = true
        }

        player.play()
        player.rate = playbackRate

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 1),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onTick()
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onEnded?()
            }
        }
    }

    func setRate(_ rate: Float) {
        playbackRate = rate
        if player.timeControlStatus == .playing { player.rate = rate }
    }

    func undoSkip() {
        player.seek(to: .zero)
        skipBannerText = nil
        canUndoSkip = false
    }

    func saveProgress() {
        guard let item = player.currentItem else { return }
        let pos = CMTimeGetSeconds(player.currentTime())
        let dur = CMTimeGetSeconds(item.duration)
        guard pos.isFinite && pos > 1 else { return }
        let safeDur = dur.isFinite ? dur : 0

        if let video = currentVideo, let group = currentGroup,
           currentIndex >= 0 && currentIndex < group.episodes.count {
            HistoryManager.shared.record(
                video: video,
                groupName: group.name,
                episodeIndex: currentIndex,
                episodeTitle: group.episodes[currentIndex].title,
                positionSeconds: pos,
                durationSeconds: safeDur
            )
        } else if let off = currentOffline {
            HistoryManager.shared.recordOfflineProgress(
                videoID: off.videoID,
                videoTitle: off.videoTitle,
                posterURL: off.posterURL,
                sourceName: off.sourceName,
                streamURL: off.streamURL,
                episodeIndex: off.episodeIndex,
                episodeTitle: off.episodeTitle,
                positionSeconds: pos,
                durationSeconds: safeDur
            )
        }
    }

    func stopImmediately() {
        saveProgress()
        cleanupObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        loadedKey = nil
    }

    private func onTick() {
        tick += 1
        if tick >= 5 { tick = 0; saveProgress() }
        guard !hasSkippedOutro, SkipManager.shared.globalAutoSkipEnabled, !currentShowTitle.isEmpty else { return }
        let rule = SkipManager.shared.rule(for: currentShowTitle)
        guard rule.isEnabled && rule.outroSeconds > 2 else { return }
        let dur = currentDuration
        if dur > 60 && currentSeconds >= (dur - rule.outroSeconds) {
            hasSkippedOutro = true
            skipBannerText = "已自動跳過片尾"
            canUndoSkip = false
            onEnded?()
        }
    }

    private func cleanupObservers() {
        if let obs = timeObserver { player.removeTimeObserver(obs); timeObserver = nil }
        if let end = endObserver { NotificationCenter.default.removeObserver(end); endObserver = nil }
    }

    deinit {
        if let obs = timeObserver { player.removeTimeObserver(obs) }
        if let end = endObserver { NotificationCenter.default.removeObserver(end) }
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}

struct MacPlayerView: View {
    let request: MacPlayerRequest
    let onClose: () -> Void

    @StateObject private var controller = MacPlayerController()
    @ObservedObject private var downloadManager = MacDownloadManager.shared
    @ObservedObject private var skipManager = SkipManager.shared
    @State private var currentIndex: Int
    @State private var showSkipSheet = false

    init(request: MacPlayerRequest, onClose: @escaping () -> Void) {
        self.request = request
        self.onClose = onClose
        switch request {
        case .online(_, _, let idx): self._currentIndex = State(initialValue: idx)
        case .offline(_, let idx): self._currentIndex = State(initialValue: idx)
        case .live: self._currentIndex = State(initialValue: 0)
        }
    }

    private var totalCount: Int {
        switch request {
        case .online(_, let g, _): return g.episodes.count
        case .offline(let eps, _): return eps.count
        case .live: return 1
        }
    }

    private var showTitle: String {
        switch request {
        case .online(let v, _, _): return v.title
        case .offline(let eps, _): return eps.indices.contains(currentIndex) ? eps[currentIndex].videoTitle : ""
        case .live(let ch): return ch.name
        }
    }

    private var headerTitle: String {
        switch request {
        case .online(let v, let g, _):
            let ep = g.episodes.indices.contains(currentIndex) ? g.episodes[currentIndex].title : ""
            return "\(v.title) · \(ep)"
        case .offline(let eps, _):
            return eps.indices.contains(currentIndex) ? eps[currentIndex].displayTitle : "離線播放"
        case .live(let ch):
            return "LIVE · \(ch.name)"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 12) {
                Button(action: {
                    controller.stopImmediately()
                    onClose()
                }) {
                    Label("返回", systemImage: "chevron.left")
                }

                Text(headerTitle)
                    .font(.headline)
                    .lineLimit(1)

                if controller.isPlayingOffline {
                    Text("離線播放")
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.2))
                        .foregroundColor(.green)
                        .cornerRadius(12)
                }

                Spacer()

                if totalCount > 1 {
                    Button("上一集") { switchEpisode(currentIndex - 1) }
                        .disabled(currentIndex <= 0)
                    Button("下一集") { switchEpisode(currentIndex + 1) }
                        .disabled(currentIndex + 1 >= totalCount)
                }

                Menu(String(format: "%.2gx", controller.playbackRate)) {
                    ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0], id: \.self) { r in
                        Button(String(format: "%.2gx", r)) { controller.setRate(r) }
                    }
                }
                .frame(width: 72)

                if case .live = request {} else {
                    Button("跳過片頭/尾") { showSkipSheet = true }
                }

                if case .online(let v, let g, _) = request, g.episodes.indices.contains(currentIndex) {
                    let ep = g.episodes[currentIndex]
                    if let dl = downloadManager.item(for: ep.url) {
                        Text(dl.state == .completed ? "已離線" : "\(Int(dl.progress * 100))%")
                            .font(.caption)
                            .foregroundColor(dl.state == .completed ? .green : .secondary)
                    } else {
                        Button("下載本集") { downloadManager.enqueue(video: v, episode: ep) }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            if let banner = controller.skipBannerText {
                HStack {
                    Text(banner).font(.caption.bold()).foregroundColor(.accentColor)
                    Spacer()
                    if controller.canUndoSkip {
                        Button("撤銷") { controller.undoSkip() }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.12))
            }

            HStack(spacing: 0) {
                MacAVPlayerView(player: controller.player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)

                // Right episode sidebar on macOS
                if totalCount > 1 {
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("選集 (\(totalCount))")
                                .font(.headline)
                                .padding(.bottom, 4)

                            if case .online(_, let g, _) = request {
                                ForEach(Array(g.episodes.enumerated()), id: \.element.id) { idx, ep in
                                    Button(action: { switchEpisode(idx) }) {
                                        HStack {
                                            Text(ep.title).lineLimit(1)
                                            Spacer()
                                            if downloadManager.completedDownload(for: ep.url) != nil {
                                                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                                            }
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 7)
                                        .background(idx == currentIndex ? Color.accentColor.opacity(0.25) : Color.clear)
                                        .cornerRadius(6)
                                    }
                                    .buttonStyle(.plain)
                                }
                            } else if case .offline(let eps, _) = request {
                                ForEach(Array(eps.enumerated()), id: \.element.id) { idx, ep in
                                    Button(action: { switchEpisode(idx) }) {
                                        HStack {
                                            Text(ep.episodeTitle).lineLimit(1)
                                            Spacer()
                                            Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 7)
                                        .background(idx == currentIndex ? Color.accentColor.opacity(0.25) : Color.clear)
                                        .cornerRadius(6)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(12)
                    }
                    .frame(width: 220)
                }
            }
        }
        .sheet(isPresented: $showSkipSheet) {
            MacSkipRuleSheet(
                showTitle: showTitle,
                currentSeconds: controller.currentSeconds,
                durationSeconds: controller.currentDuration
            )
        }
        .onAppear { loadCurrent() }
        .onDisappear { controller.stopImmediately() }
    }

    private func switchEpisode(_ idx: Int) {
        guard idx >= 0 && idx < totalCount else { return }
        controller.saveProgress()
        currentIndex = idx
        loadCurrent()
    }

    private func loadCurrent() {
        controller.load(request: request, episodeIndex: currentIndex) {
            if currentIndex + 1 < totalCount {
                switchEpisode(currentIndex + 1)
            }
        }
    }
}

struct MacSkipRuleSheet: View {
    let showTitle: String
    let currentSeconds: Double
    let durationSeconds: Double
    @Environment(\.dismiss) private var dismiss

    @State private var introSeconds: Double = 0
    @State private var outroSeconds: Double = 0
    @State private var isEnabled: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("自動跳過片頭 / 片尾 · \(showTitle)").font(.headline)
            Toggle("對此劇啟用自動跳過", isOn: $isEnabled)

            HStack {
                Text("片頭跳過：\(WatchHistoryItem.formatTime(introSeconds))")
                Spacer()
                Button("-15s") { introSeconds = max(0, introSeconds - 15) }
                Button("+15s") { introSeconds = min(600, introSeconds + 15) }
                Button("設當前位置") { introSeconds = floor(currentSeconds) }
            }

            HStack {
                Text("片尾提前跳過：\(WatchHistoryItem.formatTime(outroSeconds))")
                Spacer()
                Button("-15s") { outroSeconds = max(0, outroSeconds - 15) }
                Button("+15s") { outroSeconds = min(600, outroSeconds + 15) }
                if durationSeconds > 60 {
                    Button("設當前位置") { outroSeconds = max(0, floor(durationSeconds - currentSeconds)) }
                }
            }

            HStack {
                Button("清除設定") {
                    SkipManager.shared.clearRule(for: showTitle)
                    dismiss()
                }
                Spacer()
                Button("取消") { dismiss() }
                Button("儲存") {
                    SkipManager.shared.setRule(
                        SkipRule(introSeconds: introSeconds, outroSeconds: outroSeconds, isEnabled: isEnabled),
                        for: showTitle
                    )
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            let r = SkipManager.shared.rule(for: showTitle)
            introSeconds = r.introSeconds
            outroSeconds = r.outroSeconds
            isEnabled = r.isEnabled
        }
    }
}

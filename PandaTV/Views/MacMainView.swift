import AppKit
import SwiftUI

enum MacTab: String, CaseIterable, Identifiable {
    case explore = "探索"
    case live = "直播"
    case search = "聚合搜尋"
    case downloads = "離線下載"
    case settings = "片源設定"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .explore: return "film.stack"
        case .live: return "tv.fill"
        case .search: return "magnifyingglass"
        case .downloads: return "arrow.down.circle.fill"
        case .settings: return "slider.horizontal.3"
        }
    }
}

struct MacPosterCard: View {
    let video: VideoItem
    var sourceCount: Int? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.secondary.opacity(0.15)
                .aspectRatio(2 / 3, contentMode: .fit)
                .overlay(
                    Group {
                        if let str = video.posterURL, let url = URL(string: str) {
                            AsyncImage(url: url) { phase in
                                switch phase {
                                case .success(let image):
                                    image.resizable().scaledToFill()
                                case .failure:
                                    Image(systemName: "film").foregroundColor(.secondary)
                                case .empty:
                                    ProgressView().scaleEffect(0.7)
                                @unknown default:
                                    EmptyView()
                                }
                            }
                        } else {
                            Image(systemName: "film").foregroundColor(.secondary)
                        }
                    }
                )
                .overlay(
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.75)],
                        startPoint: .center,
                        endPoint: .bottom
                    )
                )
                .overlay(
                    VStack {
                        if let count = sourceCount, count > 1 {
                            HStack {
                                Spacer()
                                Text("\(count) 源")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor)
                                    .foregroundColor(.white)
                                    .cornerRadius(10)
                                    .padding(6)
                            }
                        }
                        Spacer()
                        if let remarks = video.remarks, !remarks.isEmpty {
                            HStack {
                                Text(remarks)
                                    .font(.caption2.bold())
                                    .foregroundColor(.white)
                                    .lineLimit(1)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 4)
                                Spacer()
                            }
                        }
                    }
                )
                .clipped()
                .cornerRadius(10)

            Text(video.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Text(video.sourceName)
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
    }
}

struct MacMainView: View {
    @ObservedObject private var downloadManager = MacDownloadManager.shared

    @State private var selectedTab: MacTab = .explore
    @State private var detailSelection: (VideoItem, [VideoItem])? = nil
    @State private var activePlayer: MacPlayerRequest? = nil

    var body: some View {
        ZStack {
            if let playerReq = activePlayer {
                MacPlayerView(request: playerReq) {
                    activePlayer = nil
                }
            } else {
                HStack(spacing: 0) {
                    // macOS Native Sidebar
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: "play.tv.fill")
                                .font(.title2)
                                .foregroundColor(.accentColor)
                            Text("PandaTV")
                                .font(.title3.bold())
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 16)
                        .padding(.bottom, 10)

                        ForEach(MacTab.allCases) { tab in
                            Button(action: {
                                detailSelection = nil
                                selectedTab = tab
                            }) {
                                HStack(spacing: 10) {
                                    Image(systemName: tab.icon)
                                        .frame(width: 20)
                                    Text(tab.rawValue)
                                        .font(.body)
                                    Spacer()
                                    if tab == .downloads && !downloadManager.activeDownloads.isEmpty {
                                        Text("\(downloadManager.activeDownloads.count)")
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.accentColor)
                                            .foregroundColor(.white)
                                            .cornerRadius(8)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(selectedTab == tab && detailSelection == nil ? Color.accentColor.opacity(0.2) : Color.clear)
                                .cornerRadius(8)
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 8)
                        }

                        Spacer()

                        Text("macOS 12+ Universal")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .padding(14)
                    }
                    .frame(width: 196)
                    .background(Color(NSColor.controlBackgroundColor))

                    Divider()

                    // Main Content Pane
                    Group {
                        if let (video, variants) = detailSelection {
                            MacDetailView(
                                initialVideo: video,
                                variants: variants,
                                onBack: { detailSelection = nil },
                                onPlay: { v, g, idx in
                                    activePlayer = .online(video: v, group: g, startIndex: idx)
                                }
                            )
                        } else {
                            switch selectedTab {
                            case .explore:
                                MacExploreView(
                                    onOpenVideo: { v, vars in detailSelection = (v, vars) },
                                    onResume: { item in
                                        let hasLiveSource = SourceManager.shared.activeSources.contains(where: { $0.id == item.video.sourceID })
                                        if hasLiveSource,
                                           let grp = item.video.playGroups.first(where: { $0.name == item.groupName }) ?? item.video.preferredPlayGroup {
                                            let idx = min(item.episodeIndex, max(grp.episodes.count - 1, 0))
                                            activePlayer = .online(video: item.video, group: grp, startIndex: idx)
                                        } else {
                                            detailSelection = (item.video, [item.video])
                                        }
                                    }
                                )
                            case .live:
                                MacLiveView { ch in
                                    activePlayer = .live(channel: ch)
                                }
                            case .search:
                                MacSearchView { v, vars in
                                    detailSelection = (v, vars)
                                }
                            case .downloads:
                                MacDownloadsView { eps, idx in
                                    activePlayer = .offline(episodes: eps, startIndex: idx)
                                }
                            case .settings:
                                MacSettingsView()
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }
}

struct MacExploreView: View {
    let onOpenVideo: (VideoItem, [VideoItem]) -> Void
    let onResume: (WatchHistoryItem) -> Void

    @ObservedObject private var sourceManager = SourceManager.shared
    @ObservedObject private var historyManager = HistoryManager.shared
    @ObservedObject private var favoritesManager = FavoritesManager.shared

    @State private var selectedSourceID: String? = nil // nil = 全部資源（預設）
    @State private var selectedCategory: ExploreCategory = .latest
    @State private var selectedSort: ExploreSortOrder = .latest
    @State private var videos: [AggregatedVideo] = []
    @State private var currentPage = 1
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorText: String?

    private var selectedSource: VideoSource? {
        guard let id = selectedSourceID else { return nil }
        return sourceManager.activeSources.first(where: { $0.id == id })
    }

    private var targetSources: [VideoSource] {
        if let single = selectedSource { return [single] }
        return sourceManager.activeSources
    }

    private var taskKey: String {
        "\(selectedSource?.id ?? "ALL")_\(selectedCategory.rawValue)_\(selectedSort.rawValue)_\(sourceManager.activeSources.count)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Top controls: 5 Categories (最新上架/動漫/電影/電視劇/綜藝) + Sort + Source Picker (全部資源預設)
                HStack(spacing: 8) {
                    ForEach(ExploreCategory.allCases) { cat in
                        Button(cat.rawValue) { selectedCategory = cat }
                            .buttonStyle(.borderedProminent)
                            .tint(selectedCategory == cat ? .accentColor : Color.secondary.opacity(0.25))
                    }

                    Divider().frame(height: 18)

                    ForEach(ExploreSortOrder.allCases) { ord in
                        Button(ord.rawValue) { selectedSort = ord }
                            .buttonStyle(.bordered)
                            .tint(selectedSort == ord ? .accentColor : .secondary)
                    }

                    Spacer()

                    if !sourceManager.activeSources.isEmpty {
                        Menu(selectedSource?.name ?? "全部資源") {
                            Button(selectedSource == nil ? "✓ 全部資源（整合）" : "全部資源（整合）") {
                                selectedSourceID = nil
                            }
                            Divider()
                            ForEach(sourceManager.activeSources) { src in
                                let ms = sourceManager.latencyMap[src.id]
                                let suffix = ms.map { $0 < 0 ? " (逾時)" : " (\($0)ms)" } ?? ""
                                Button((selectedSource?.id == src.id ? "✓ \(src.name)" : src.name) + suffix) {
                                    selectedSourceID = src.id
                                }
                            }
                        }
                        .frame(width: 175)
                    }

                    Button(action: { Task { await loadInitial() } }) {
                        Image(systemName: "arrow.clockwise")
                    }
                }

                // Favorites Row
                if !favoritesManager.favoriteVideos.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("❤️ 我的收藏 / 追劇清單 (\(favoritesManager.favoriteVideos.count))")
                            .font(.headline)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 14) {
                                ForEach(favoritesManager.favoriteVideos) { v in
                                    Button(action: { onOpenVideo(v, [v]) }) {
                                        MacPosterCard(video: v).frame(width: 130)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }

                // Continue Watching Row
                if !historyManager.items.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("繼續觀看").font(.headline)
                            Spacer()
                            Button("清除全部") { historyManager.clearAll() }.font(.caption)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 14) {
                                ForEach(historyManager.items.prefix(20)) { item in
                                    ZStack(alignment: .topTrailing) {
                                        Button(action: { onResume(item) }) {
                                            VStack(alignment: .leading, spacing: 4) {
                                                MacPosterCard(video: item.video).frame(width: 130)
                                                ProgressView(value: item.progressRatio).frame(width: 130)
                                                Text("\(item.episodeTitle) · \(item.formattedPosition)")
                                                    .font(.caption2)
                                                    .foregroundColor(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        .buttonStyle(.plain)

                                        Button(action: { historyManager.remove(item) }) {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.system(size: 18))
                                                .foregroundColor(.white)
                                                .background(Circle().fill(Color.black.opacity(0.65)))
                                        }
                                        .buttonStyle(.plain)
                                        .padding(5)
                                        .help("刪除此觀看紀錄")
                                    }
                                }
                            }
                        }
                    }
                }

                // Main Grid
                if isLoading && videos.isEmpty {
                    HStack {
                        Spacer()
                        ProgressView("載入「\(selectedCategory.rawValue) · \(selectedSort.rawValue)」中…").padding(40)
                        Spacer()
                    }
                } else if let err = errorText, videos.isEmpty {
                    VStack(spacing: 10) {
                        Text(err).foregroundColor(.secondary)
                        Button("重試") { Task { await loadInitial() } }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(40)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 16)], spacing: 20) {
                        ForEach(videos) { agg in
                            Button(action: { onOpenVideo(agg.primary, agg.variants) }) {
                                MacPosterCard(
                                    video: agg.primary,
                                    sourceCount: agg.sourceCount > 1 ? agg.sourceCount : nil
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if !videos.isEmpty {
                        HStack {
                            Spacer()
                            if isLoadingMore {
                                ProgressView()
                            } else {
                                Button("載入更多") { Task { await loadMore() } }
                                    .buttonStyle(.borderedProminent)
                            }
                            Spacer()
                        }
                        .padding(.top, 8)
                    }
                }
            }
            .padding(20)
        }
        .task(id: taskKey) {
            await loadInitial()
        }
    }

    private func loadInitial() async {
        let srcs = targetSources
        guard !srcs.isEmpty else { videos = []; return }
        isLoading = true
        errorText = nil
        currentPage = 1
        do {
            videos = try await AppleCMSClient.shared.fetchExplore(
                sources: srcs,
                category: selectedCategory,
                sort: selectedSort,
                page: 1
            )
        } catch {
            errorText = "載入失敗：\(error.localizedDescription)"
        }
        isLoading = false
    }

    private func loadMore() async {
        let srcs = targetSources
        guard !srcs.isEmpty, !isLoadingMore else { return }
        isLoadingMore = true
        let next = currentPage + 1
        if let batch = try? await AppleCMSClient.shared.fetchExplore(
            sources: srcs,
            category: selectedCategory,
            sort: selectedSort,
            page: next
        ), !batch.isEmpty {
            let existing = Set(videos.map { $0.normalizedTitle })
            let unique = batch.filter { !existing.contains($0.normalizedTitle) }
            if !unique.isEmpty {
                videos.append(contentsOf: unique)
                currentPage = next
            }
        }
        isLoadingMore = false
    }
}

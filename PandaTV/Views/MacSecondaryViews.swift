import AppKit
import SwiftUI

// MARK: - Detail View

struct MacDetailView: View {
    @State private var currentVideo: VideoItem
    @State private var allVariants: [VideoItem]
    let onBack: () -> Void
    let onPlay: (VideoItem, PlaySourceGroup, Int) -> Void

    @ObservedObject private var downloadManager = MacDownloadManager.shared
    @ObservedObject private var favoritesManager = FavoritesManager.shared
    @ObservedObject private var historyManager = HistoryManager.shared
    @ObservedObject private var sourceManager = SourceManager.shared
    @State private var selectedGroupIndex = 0
    @State private var isRefreshing = false
    @State private var isSearchingAlternatives = false
    @State private var isPingingSources = false
    @State private var fallbackNotice: String?

    init(
        initialVideo: VideoItem,
        variants: [VideoItem],
        onBack: @escaping () -> Void,
        onPlay: @escaping (VideoItem, PlaySourceGroup, Int) -> Void
    ) {
        self._currentVideo = State(initialValue: initialVideo)
        self._allVariants = State(initialValue: variants.isEmpty ? [initialVideo] : variants)
        self.onBack = onBack
        self.onPlay = onPlay
    }

    private var activeGroup: PlaySourceGroup? {
        guard !currentVideo.playGroups.isEmpty else { return nil }
        return currentVideo.playGroups[min(selectedGroupIndex, currentVideo.playGroups.count - 1)]
    }

    private var savedRecord: ShowPlaybackRecord? {
        historyManager.showRecord(for: currentVideo.title)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Button(action: onBack) {
                        Label("返回", systemImage: "chevron.left")
                    }
                    Spacer()
                    let isFav = favoritesManager.isFavorite(currentVideo)
                    Button(action: { favoritesManager.toggle(currentVideo) }) {
                        Label(isFav ? "已收藏" : "加入收藏", systemImage: isFav ? "heart.fill" : "heart")
                    }
                }

                if let notice = fallbackNotice {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .foregroundColor(.green)
                        Text(notice)
                            .font(.subheadline)
                        Spacer()
                        Button("知道了") { fallbackNotice = nil }
                            .buttonStyle(.borderless)
                            .font(.caption)
                    }
                    .padding(10)
                    .background(Color.green.opacity(0.12))
                    .cornerRadius(8)
                }

                HStack(alignment: .top, spacing: 20) {
                    Color.secondary.opacity(0.15)
                        .frame(width: 150, height: 220)
                        .overlay(
                            Group {
                                if let s = currentVideo.posterURL, let url = URL(string: s) {
                                    AsyncImage(url: url) { img in img.resizable().scaledToFill() } placeholder: { ProgressView() }
                                }
                            }
                        )
                        .clipped()
                        .cornerRadius(12)

                    VStack(alignment: .leading, spacing: 8) {
                        Text(currentVideo.title).font(.title.bold())
                        if let r = currentVideo.remarks { Text(r).foregroundColor(.accentColor).font(.subheadline.bold()) }
                        let meta = [currentVideo.year, currentVideo.area, currentVideo.category]
                            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                        if !meta.isEmpty { Text(meta).foregroundColor(.secondary).font(.subheadline) }
                        if let rec = savedRecord {
                            Label("上次看到：\(rec.lastEpisodeTitle) · \(rec.formattedLastTimecode)", systemImage: "clock.arrow.circlepath")
                                .foregroundColor(.green)
                                .font(.subheadline.bold())
                        }
                        if let syn = currentVideo.synopsis, !syn.isEmpty {
                            Text(syn).font(.body).foregroundColor(.secondary).lineLimit(4)
                        }
                        Spacer(minLength: 6)
                        if let grp = activeGroup, !grp.episodes.isEmpty {
                            let idx = min(max(savedRecord?.lastEpisodeIndex ?? 0, 0), grp.episodes.count - 1)
                            HStack(spacing: 12) {
                                Button(action: { onPlay(currentVideo, grp, idx) }) {
                                    Label(
                                        savedRecord != nil ? "續看 \(savedRecord!.lastEpisodeTitle) · \(savedRecord!.formattedLastTimecode)" : "立即播放",
                                        systemImage: "play.fill"
                                    )
                                }
                                .buttonStyle(.borderedProminent)

                                Button("下載全部 (\(grp.episodes.count) 集)") {
                                    downloadManager.enqueueBatch(video: currentVideo, episodes: grp.episodes)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }

                // Always-visible source switcher with live latency & alternative discovery
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Text("切換片源（共 \(allVariants.count) 個）").font(.headline)
                        Spacer()
                        Button(action: { Task { await discoverAlternativeSources(autoSwitchIfDead: false) } }) {
                            HStack(spacing: 4) {
                                if isSearchingAlternatives {
                                    ProgressView().scaleEffect(0.55)
                                } else {
                                    Image(systemName: "magnifyingglass")
                                }
                                Text(isSearchingAlternatives ? "搜尋中…" : "搜尋其他片源")
                            }
                            .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isSearchingAlternatives)

                        Button(action: { Task { await pingVariantSources() } }) {
                            HStack(spacing: 4) {
                                if isPingingSources {
                                    ProgressView().scaleEffect(0.55)
                                } else {
                                    Image(systemName: "speedometer")
                                }
                                Text(isPingingSources ? "測速中…" : "測速")
                            }
                            .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isPingingSources)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(allVariants) { v in
                                let ms = sourceManager.latencyMap[v.sourceID]
                                Button(action: {
                                    currentVideo = v
                                    selectedGroupIndex = 0
                                    if v.playGroups.isEmpty {
                                        Task { await fetchCurrentDetailIfNeeded() }
                                    }
                                }) {
                                    HStack(spacing: 5) {
                                        Text(v.sourceName)
                                        if let ms = ms {
                                            Text(ms < 0 ? "逾時" : "\(ms)ms")
                                                .font(.caption2.bold())
                                                .foregroundColor(ms < 0 ? .red : (ms < 1200 ? .green : .orange))
                                        }
                                    }
                                }
                                .buttonStyle(.bordered)
                                .tint(v.id == currentVideo.id ? .accentColor : .secondary)
                            }
                        }
                    }
                }

                if currentVideo.playGroups.count > 1 {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("播放線路").font(.headline)
                        HStack(spacing: 8) {
                            ForEach(Array(currentVideo.playGroups.enumerated()), id: \.element.id) { idx, g in
                                Button(g.name) { selectedGroupIndex = idx }
                                    .buttonStyle(.bordered)
                                    .tint(idx == selectedGroupIndex ? .accentColor : .secondary)
                            }
                        }
                    }
                }

                if let grp = activeGroup {
                    Text("選集與離線下載").font(.headline)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
                        ForEach(Array(grp.episodes.enumerated()), id: \.element.id) { idx, ep in
                            let dl = downloadManager.item(for: ep.url)
                            let epProg = historyManager.episodeProgress(for: currentVideo.title, episodeIndex: idx)
                            let isLast = savedRecord?.lastEpisodeIndex == idx

                            HStack(spacing: 4) {
                                Button(action: { onPlay(currentVideo, grp, idx) }) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(ep.title)
                                            .font(.subheadline.weight(isLast ? .bold : .regular))
                                            .foregroundColor(isLast ? .accentColor : .primary)
                                            .lineLimit(1)
                                        if let p = epProg, p.positionSeconds > 5 {
                                            Text(p.formattedPosition).font(.caption2).foregroundColor(.secondary)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.plain)

                                Button(action: {
                                    if dl == nil {
                                        downloadManager.enqueue(video: currentVideo, episode: ep)
                                    } else if let ex = dl, ex.state == .failed || ex.state == .paused {
                                        downloadManager.retry(ex)
                                    }
                                }) {
                                    if dl?.state == .completed {
                                        Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                                    } else if dl?.state == .downloading || dl?.state == .queued {
                                        ProgressView().scaleEffect(0.6)
                                    } else {
                                        Image(systemName: "arrow.down.circle")
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(8)
                            .background(isLast ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.12))
                            .cornerRadius(8)
                        }
                    }
                } else if isRefreshing || isSearchingAlternatives {
                    ProgressView(isSearchingAlternatives ? "原片源無回應，正在自動搜尋可用片源…" : "載入集數中…")
                }
            }
            .padding(20)
        }
        .task {
            await ensureFullDetailLoaded()
        }
    }

    private func fetchCurrentDetailIfNeeded() async {
        guard currentVideo.playGroups.isEmpty,
              let src = sourceManager.sources.first(where: { $0.id == currentVideo.sourceID }) else { return }
        isRefreshing = true
        if let full = try? await AppleCMSClient.shared.fetchDetail(source: src, vodID: currentVideo.vodID) {
            currentVideo = full
            allVariants = allVariants.map { $0.id == full.id ? full : $0 }
        }
        isRefreshing = false
    }

    private func ensureFullDetailLoaded() async {
        let isSourceLive = sourceManager.activeSources.contains(where: { $0.id == currentVideo.sourceID })
        if currentVideo.playGroups.isEmpty {
            await fetchCurrentDetailIfNeeded()
        }
        let needsFallback = !isSourceLive || currentVideo.playGroups.isEmpty
        if needsFallback {
            if let existing = allVariants.first(where: { v in
                v.id != currentVideo.id &&
                !v.playGroups.isEmpty &&
                sourceManager.activeSources.contains(where: { $0.id == v.sourceID })
            }) {
                currentVideo = existing
                selectedGroupIndex = 0
                fallbackNotice = "原片源已失效，已自動切換至「\(existing.sourceName)」"
                await pingVariantSources()
            } else {
                await discoverAlternativeSources(autoSwitchIfDead: true)
            }
        } else {
            async let pingTask: Void = pingVariantSources()
            if allVariants.count <= 1 {
                await discoverAlternativeSources(autoSwitchIfDead: false)
            }
            await pingTask
        }
    }

    private func discoverAlternativeSources(autoSwitchIfDead: Bool) async {
        guard !isSearchingAlternatives else { return }
        isSearchingAlternatives = true
        defer { isSearchingAlternatives = false }

        let found = await AppleCMSClient.shared.findAlternativeSources(
            for: currentVideo.title,
            sources: sourceManager.activeSources,
            excludingSourceID: currentVideo.sourceID
        )
        var existingIDs = Set(allVariants.map(\.sourceID))
        var merged = allVariants
        for item in found {
            if existingIDs.insert(item.sourceID).inserted {
                merged.append(item)
            }
        }
        allVariants = merged

        if autoSwitchIfDead, let best = found.first {
            currentVideo = best
            selectedGroupIndex = 0
            fallbackNotice = "原片源已失效，已自動切換至「\(best.sourceName)」"
        }
        await pingVariantSources()
    }

    private func pingVariantSources() async {
        guard !isPingingSources else { return }
        isPingingSources = true
        defer { isPingingSources = false }

        let targetIDs = Set(allVariants.map(\.sourceID))
        let targets = sourceManager.sources.filter { targetIDs.contains($0.id) }
        await withTaskGroup(of: (String, Int).self) { group in
            for src in targets {
                group.addTask {
                    let ms = await AppleCMSClient.shared.ping(source: src) ?? -1
                    return (src.id, ms)
                }
            }
            for await (id, ms) in group {
                sourceManager.latencyMap[id] = ms
            }
        }
    }
}

// MARK: - Search View (Progressive Streaming Search)

struct MacSearchView: View {
    let onOpenVideo: (VideoItem, [VideoItem]) -> Void

    @ObservedObject private var sourceManager = SourceManager.shared
    @State private var query = ""
    @State private var rawResults: [VideoItem] = []
    @State private var results: [AggregatedVideo] = []
    @State private var isSearching = false
    @State private var doneCount = 0
    @State private var totalCount = 0
    @State private var searchTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TextField("輸入電影、影集、綜藝或動漫名稱（按 Enter 搜尋）", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { performSearch() }
                Button("搜尋") { performSearch() }
                    .buttonStyle(.borderedProminent)
            }
            .padding(16)

            if isSearching {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.7)
                    Text("並行搜尋中 \(doneCount)/\(totalCount) · 已找到 \(results.count) 部（有結果即時顯示）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            Divider()

            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 16)], spacing: 20) {
                    ForEach(results) { agg in
                        Button(action: { onOpenVideo(agg.primary, agg.variants) }) {
                            MacPosterCard(video: agg.primary, sourceCount: agg.sourceCount)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(20)
            }
        }
        .onDisappear { searchTask?.cancel() }
    }

    private func performSearch() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        searchTask?.cancel()
        let active = sourceManager.activeSources
        rawResults = []
        results = []
        doneCount = 0
        totalCount = active.count
        isSearching = true

        searchTask = Task {
            let stream = AppleCMSClient.shared.searchStream(sources: active, query: trimmed)
            for await (_, batch) in stream {
                if Task.isCancelled { break }
                doneCount += 1
                if !batch.isEmpty {
                    rawResults.append(contentsOf: batch)
                    results = AppleCMSClient.aggregateSearchResults(rawResults, query: trimmed)
                }
            }
            if !Task.isCancelled { isSearching = false }
        }
    }
}

// MARK: - Live TV View

struct MacLiveView: View {
    let onPlay: (LiveChannel) -> Void

    @ObservedObject private var sourceManager = SourceManager.shared
    @ObservedObject private var favoritesManager = FavoritesManager.shared

    @State private var selectedSourceID: String?
    @State private var channels: [LiveChannel] = []
    @State private var selectedGroup = "全部"
    @State private var searchText = ""
    @State private var isLoading = false
    private let favGroup = "⭐ 收藏"

    private var selectedSource: LiveSource? {
        if let id = selectedSourceID, let m = sourceManager.activeLiveSources.first(where: { $0.id == id }) { return m }
        return sourceManager.activeLiveSources.first
    }

    private var groups: [String] {
        var res: [String] = []
        if !favoritesManager.favoriteChannels.isEmpty { res.append(favGroup) }
        res.append("全部")
        var seen = Set<String>()
        for c in channels where seen.insert(c.group).inserted { res.append(c.group) }
        return Array(res.prefix(25))
    }

    private var filtered: [LiveChannel] {
        let base = selectedGroup == favGroup
            ? favoritesManager.favoriteChannels
            : channels.filter { selectedGroup == "全部" || $0.group == selectedGroup }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return base }
        return base.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.group.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TextField("搜尋電視頻道", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                Menu(selectedSource?.name ?? "選擇直播源") {
                    ForEach(sourceManager.activeLiveSources) { src in
                        Button(src.name) { selectedSourceID = src.id }
                    }
                }
                .frame(width: 190)
            }
            .padding(14)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(groups, id: \.self) { g in
                        Button(g) { selectedGroup = g }
                            .buttonStyle(.bordered)
                            .tint(selectedGroup == g ? .accentColor : .secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            Divider()

            if isLoading && channels.isEmpty {
                ProgressView("載入直播清單中…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filtered.prefix(300)) { ch in
                    HStack {
                        Button(action: { onPlay(ch) }) {
                            HStack {
                                Image(systemName: "play.tv.fill").foregroundColor(.accentColor)
                                Text(ch.name)
                                Spacer()
                                Text(ch.group).font(.caption).foregroundColor(.secondary)
                            }
                        }
                        .buttonStyle(.plain)

                        let isFav = favoritesManager.isFavorite(ch)
                        Button(action: { favoritesManager.toggle(ch) }) {
                            Image(systemName: isFav ? "star.fill" : "star")
                                .foregroundColor(isFav ? .yellow : .secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .task(id: selectedSource?.id) {
            guard let src = selectedSource, let url = URL(string: src.url) else { return }
            isLoading = true
            selectedGroup = "全部"
            if let (data, _) = try? await URLSession.shared.data(from: url),
               let text = String(data: data, encoding: .utf8) {
                channels = LivePlaylistParser.parse(text)
            }
            isLoading = false
        }
    }
}

// MARK: - Downloads View

struct MacDownloadsView: View {
    let onPlayOffline: ([DownloadItem], Int) -> Void

    @ObservedObject private var downloadManager = MacDownloadManager.shared
    @ObservedObject private var historyManager = HistoryManager.shared
    @State private var openedFolderID: String?

    var body: some View {
        if let fid = openedFolderID, let folder = downloadManager.completedFolders.first(where: { $0.id == fid }) {
            let record = historyManager.showRecord(for: folder.videoTitle)
            let resumeIdx = folder.episodes.firstIndex(where: { $0.episodeIndex == record?.lastEpisodeIndex }) ?? 0

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button(action: { openedFolderID = nil }) { Label("返回資料夾列表", systemImage: "chevron.left") }
                    Text(folder.videoTitle).font(.headline)
                    Spacer()
                    Button(action: { onPlayOffline(folder.episodes, resumeIdx) }) {
                        Label(
                            record != nil ? "繼續離線觀看 \(record!.lastEpisodeTitle) · \(record!.formattedLastTimecode)" : "離線連播全部",
                            systemImage: "play.fill"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding([.horizontal, .top], 16)

                List {
                    ForEach(Array(folder.episodes.enumerated()), id: \.element.id) { idx, ep in
                        HStack {
                            Button(action: { onPlayOffline(folder.episodes, idx) }) {
                                HStack {
                                    Image(systemName: "play.circle.fill").foregroundColor(.accentColor)
                                    Text(ep.episodeTitle)
                                    if let p = historyManager.episodeProgress(for: folder.videoTitle, episodeIndex: ep.episodeIndex), p.positionSeconds > 5 {
                                        Text("進度 \(p.formattedPosition)").font(.caption).foregroundColor(.accentColor)
                                    }
                                    Spacer()
                                    Text(ep.formattedSize).font(.caption).foregroundColor(.secondary)
                                }
                            }
                            .buttonStyle(.plain)

                            Button("Finder") { downloadManager.revealInFinder(ep) }.font(.caption)
                            Button("刪除") { downloadManager.delete(ep) }.font(.caption).foregroundColor(.red)
                        }
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("本機已使用空間：\(downloadManager.formattedTotalStorage)").font(.headline)
                    Spacer()
                    Button("在 Finder 打開下載資料夾") { downloadManager.openDownloadsFolderInFinder() }
                    if !downloadManager.completedDownloads.isEmpty {
                        Button("清空已下載") { downloadManager.deleteAllCompleted() }
                            .foregroundColor(.red)
                    }
                }
                .padding([.horizontal, .top], 16)

                List {
                    if !downloadManager.activeDownloads.isEmpty {
                        Section("下載佇列 (\(downloadManager.activeDownloads.count))") {
                            ForEach(downloadManager.activeDownloads) { item in
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(item.displayTitle).font(.subheadline)
                                        ProgressView(value: item.progress)
                                    }
                                    Text("\(Int(item.progress * 100))%").font(.caption)
                                    if item.state == .downloading {
                                        Button("暫停") { downloadManager.pause(item) }
                                    } else {
                                        Button("重試") { downloadManager.retry(item) }
                                    }
                                    Button("刪除") { downloadManager.delete(item) }.foregroundColor(.red)
                                }
                            }
                        }
                    }

                    Section("已下載劇集資料夾（離線自動連播）") {
                        if downloadManager.completedFolders.isEmpty {
                            Text("尚無已下載影片，所有下載將儲存於 ~/Movies/PandaTV/").foregroundColor(.secondary)
                        } else {
                            ForEach(downloadManager.completedFolders) { folder in
                                HStack {
                                    Button(action: { openedFolderID = folder.id }) {
                                        HStack {
                                            Image(systemName: "folder.fill").foregroundColor(.accentColor)
                                            VStack(alignment: .leading) {
                                                Text(folder.videoTitle).font(.headline)
                                                Text("已下載 \(folder.episodes.count) 集 · \(folder.formattedSize)").font(.caption).foregroundColor(.secondary)
                                            }
                                            Spacer()
                                        }
                                    }
                                    .buttonStyle(.plain)

                                    Button("刪除") { downloadManager.deleteFolder(folder) }.foregroundColor(.red)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Settings View

struct MacSettingsView: View {
    @ObservedObject private var sourceManager = SourceManager.shared
    @ObservedObject private var skipManager = SkipManager.shared
    @ObservedObject private var historyManager = HistoryManager.shared
    @ObservedObject private var cloudSync = CloudSyncManager.shared

    @State private var isTesting = false
    @State private var importText = ""
    @State private var banner: String?
    @State private var isRegisterMode = false
    @State private var authEmail = ""
    @State private var authPassword = ""
    @State private var authConfirmPassword = ""
    @State private var isAuthLoading = false
    @State private var authError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let b = banner {
                Text(b).font(.caption.bold()).foregroundColor(.green).padding(.horizontal, 16).padding(.top, 8)
            }

            List {
                Section("☁️ 雲端帳號同步（iPhone / Android / Mac）") {
                    if cloudSync.isSignedIn {
                        HStack(spacing: 12) {
                            Image(systemName: "person.crop.circle.fill")
                                .font(.title2)
                                .foregroundColor(.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(cloudSync.userEmail).font(.subheadline.weight(.semibold))
                                if let synced = cloudSync.lastSyncDate {
                                    Text("上次同步：\(synced.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                } else {
                                    Text("已登入，將自動同步觀看紀錄、集數進度與收藏")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            Spacer()
                            Button(cloudSync.isSyncing ? "同步中…" : "立即同步") {
                                Task {
                                    await cloudSync.syncAll(isInitialMerge: true)
                                    if cloudSync.lastError == nil {
                                        banner = "雲端同步完成"
                                    }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(cloudSync.isSyncing)

                            Button("登出") {
                                cloudSync.signOut()
                                banner = "已登出雲端帳號（本機資料保留）"
                            }
                            .foregroundColor(.red)
                        }
                        if let err = cloudSync.lastError {
                            Text(err).font(.caption).foregroundColor(.red)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            Picker("", selection: $isRegisterMode) {
                                Text("登入帳號").tag(false)
                                Text("註冊新帳號").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .frame(maxWidth: 260)

                            HStack(spacing: 8) {
                                TextField("Email 地址", text: $authEmail)
                                    .textFieldStyle(.roundedBorder)
                                SecureField("密碼（至少 6 碼）", text: $authPassword)
                                    .textFieldStyle(.roundedBorder)
                                if isRegisterMode {
                                    SecureField("再次輸入密碼", text: $authConfirmPassword)
                                        .textFieldStyle(.roundedBorder)
                                }
                                Button(isAuthLoading ? "處理中…" : (isRegisterMode ? "註冊並同步" : "登入並同步")) {
                                    submitCloudAuth()
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(isAuthLoading || authEmail.trimmingCharacters(in: .whitespaces).isEmpty || authPassword.isEmpty)
                            }

                            if let err = authError {
                                Text(err).font(.caption).foregroundColor(.red)
                            }
                            Text("登入後將透過 Google Cloud Firestore 跨裝置同步您的觀看紀錄、每集播放秒數、追劇收藏與跳過片頭設定。")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section("內地直連優化 / 自訂反代中轉（選填）") {
                    TextField("https://你的反代網域/?url=（留空直連）", text: $sourceManager.proxyPrefixURL)
                        .textFieldStyle(.roundedBorder)
                }

                Section("匯入 LibreTV / TVBox JSON") {
                    HStack {
                        TextField("貼上 JSON 或點右側從剪貼簿匯入", text: $importText)
                            .textFieldStyle(.roundedBorder)
                        Button("從剪貼簿匯入") {
                            let clip = NSPasteboard.general.string(forType: .string) ?? importText
                            if let res = try? sourceManager.importJSONText(clip) {
                                banner = "成功匯入 \(res.sources.count) 個片源"
                                importText = ""
                            } else {
                                banner = "JSON 格式無效"
                            }
                        }
                    }
                }

                Section("偏好與資料") {
                    Toggle("自動跳過片頭／片尾", isOn: $skipManager.globalAutoSkipEnabled)
                    HStack(spacing: 10) {
                        Button(sourceManager.isSyncingDailyPreset ? "更新每日片源中…" : "立即更新每日預設片源") {
                            Task {
                                if let res = await sourceManager.syncDailyPresetSources(force: true) {
                                    banner = "已更新每日預設片源：\(res.vodCount) 點播源、\(res.liveCount) 直播源"
                                } else {
                                    banner = "每日片源更新失敗，請檢查網路或反代設定"
                                }
                            }
                        }
                        .disabled(sourceManager.isSyncingDailyPreset)

                        Button("恢復預設片源") {
                            sourceManager.restoreDefaultSources()
                            banner = "已恢復預設片源（已移除所有 18+ 片源）"
                        }
                        Button("匯出 JSON 至剪貼簿") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(sourceManager.exportLibreTVJSON(), forType: .string)
                            banner = "已複製 JSON 至剪貼簿"
                        }
                        Button("清除觀看紀錄 (\(historyManager.items.count))") {
                            historyManager.clearAll()
                            banner = "已清除觀看紀錄"
                        }
                    }
                }

                Section {
                    HStack(spacing: 10) {
                        Button(isTesting ? "測速中…" : "一鍵測活") {
                            isTesting = true
                            Task {
                                await sourceManager.testAllSources()
                                isTesting = false
                            }
                        }
                        .disabled(isTesting)

                        if !sourceManager.latencyMap.isEmpty {
                            Button("停用逾時源") {
                                let c = sourceManager.disableTimedOutSources()
                                banner = "已停用 \(c) 個逾時片源"
                            }
                            Button("按速度排序") {
                                sourceManager.sortSourcesByLatency()
                                banner = "已按連線速度排序"
                            }
                        }
                    }

                    ForEach(sourceManager.sources) { src in
                        HStack {
                            Toggle("", isOn: Binding(
                                get: { src.isEnabled },
                                set: { _ in sourceManager.toggleSource(src) }
                            ))
                            .labelsHidden()
                            Text(src.name).font(.subheadline)
                            if !src.backupURLs.isEmpty {
                                Text("+\(src.backupURLs.count) 備用").font(.caption2).foregroundColor(.accentColor)
                            }
                            Spacer()
                            if let ms = sourceManager.latencyMap[src.id] {
                                Text(ms < 0 ? "逾時" : "\(ms) ms")
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(ms < 0 ? .red : (ms < 800 ? .green : .orange))
                            }
                            Button("刪除") { sourceManager.deleteSource(src) }.font(.caption).foregroundColor(.red)
                        }
                    }
                } header: {
                    Text("點播片源 (\(sourceManager.activeSources.count)/\(sourceManager.sources.count) 啟用)")
                }
            }
        }
    }

    private func submitCloudAuth() {
        authError = nil
        if isRegisterMode && authPassword != authConfirmPassword {
            authError = "兩次輸入的密碼不一致"
            return
        }
        isAuthLoading = true
        Task {
            do {
                if isRegisterMode {
                    try await cloudSync.signUp(email: authEmail, password: authPassword)
                    banner = "註冊成功，已同步本機紀錄至雲端"
                } else {
                    try await cloudSync.signIn(email: authEmail, password: authPassword)
                    banner = "登入成功，已完成跨裝置同步"
                }
                authPassword = ""
                authConfirmPassword = ""
            } catch {
                authError = error.localizedDescription
            }
            isAuthLoading = false
        }
    }
}

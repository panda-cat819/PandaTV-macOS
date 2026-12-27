import AppKit
import Foundation

struct MacDownloadFolder: Identifiable, Hashable {
    var id: String { normalizedTitle }
    let normalizedTitle: String
    let videoTitle: String
    let posterURL: String?
    let sourceName: String
    let episodes: [DownloadItem]

    var totalSizeBytes: Int64 {
        episodes.reduce(0) { $0 + $1.fileSizeBytes }
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: totalSizeBytes, countStyle: .file)
    }
}

/// Native macOS HLS (.m3u8 + segments + AES key) and MP4 offline downloader saving into ~/Movies/PandaTV/.
@MainActor
final class MacDownloadManager: ObservableObject {
    static let shared = MacDownloadManager()

    @Published var items: [DownloadItem] = []

    private var activeTasks: [String: Task<Void, Never>] = [:]
    private let storageKey = "pandatv_mac_downloads_v1"
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        config.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        ]
        self.session = URLSession(configuration: config)
        try? FileManager.default.createDirectory(at: downloadsRootURL(), withIntermediateDirectories: true)
        load()
        reconcileInterrupted()
    }

    func downloadsRootURL() -> URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return movies.appendingPathComponent("PandaTV", isDirectory: true)
    }

    var activeDownloads: [DownloadItem] {
        items.filter { $0.state != .completed }
    }

    var completedDownloads: [DownloadItem] {
        items.filter { $0.state == .completed && localPlayURL(for: $0) != nil }
    }

    var completedFolders: [MacDownloadFolder] {
        var map: [String: [DownloadItem]] = [:]
        var order: [String] = []
        for item in completedDownloads {
            let key = item.videoTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if map[key] == nil {
                order.append(key)
                map[key] = [item]
            } else {
                map[key]?.append(item)
            }
        }
        return order.compactMap { key in
            guard let list = map[key], let first = list.first else { return nil }
            let sorted = list.sorted { lhs, rhs in
                if lhs.episodeIndex != rhs.episodeIndex { return lhs.episodeIndex < rhs.episodeIndex }
                return lhs.episodeTitle.localizedStandardCompare(rhs.episodeTitle) == .orderedAscending
            }
            return MacDownloadFolder(
                normalizedTitle: key,
                videoTitle: first.videoTitle,
                posterURL: sorted.compactMap { $0.posterURL }.first,
                sourceName: first.sourceName,
                episodes: sorted
            )
        }
    }

    var totalStorageBytes: Int64 {
        items.reduce(0) { $0 + $1.fileSizeBytes }
    }

    var formattedTotalStorage: String {
        ByteCountFormatter.string(fromByteCount: totalStorageBytes, countStyle: .file)
    }

    func localPlayURL(for item: DownloadItem) -> URL? {
        guard let rel = item.relativeFilePath else { return nil }
        let url = downloadsRootURL().appendingPathComponent(rel)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func item(for streamURL: String) -> DownloadItem? {
        items.first { $0.streamURL == streamURL }
    }

    func completedDownload(for streamURL: String) -> DownloadItem? {
        items.first { $0.streamURL == streamURL && $0.state == .completed && localPlayURL(for: $0) != nil }
    }

    func revealInFinder(_ item: DownloadItem) {
        if let url = localPlayURL(for: item) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func openDownloadsFolderInFinder() {
        NSWorkspace.shared.open(downloadsRootURL())
    }

    func enqueue(video: VideoItem, episode: Episode) {
        if let existing = item(for: episode.url) {
            if existing.state == .failed || existing.state == .paused {
                retry(existing)
            }
            return
        }
        let newItem = DownloadItem(
            id: UUID().uuidString,
            videoID: video.id,
            videoTitle: video.title,
            episodeTitle: episode.title,
            episodeIndex: episode.index,
            sourceName: video.sourceName,
            posterURL: video.posterURL,
            streamURL: episode.url,
            mediaKind: episode.isHLS ? .hls : .directFile,
            state: .queued,
            progress: 0,
            fileSizeBytes: 0,
            bookmarkData: nil,
            relativeFilePath: nil,
            errorMessage: nil,
            createdAt: Date(),
            completedAt: nil
        )
        items.insert(newItem, at: 0)
        save()
        startDownload(for: newItem)
    }

    func enqueueBatch(video: VideoItem, episodes: [Episode]) {
        for ep in episodes {
            enqueue(video: video, episode: ep)
        }
    }

    func pause(_ item: DownloadItem) {
        activeTasks.removeValue(forKey: item.id)?.cancel()
        updateItem(id: item.id) { $0.state = .paused }
    }

    func retry(_ item: DownloadItem) {
        activeTasks.removeValue(forKey: item.id)?.cancel()
        updateItem(id: item.id) {
            $0.state = .queued
            $0.progress = 0
            $0.errorMessage = nil
        }
        if let refreshed = items.first(where: { $0.id == item.id }) {
            startDownload(for: refreshed)
        }
    }

    func delete(_ item: DownloadItem) {
        activeTasks.removeValue(forKey: item.id)?.cancel()
        let dir = downloadsRootURL().appendingPathComponent(item.id, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        items.removeAll { $0.id == item.id }
        save()
    }

    func deleteFolder(_ folder: MacDownloadFolder) {
        for ep in folder.episodes { delete(ep) }
    }

    func deleteAllCompleted() {
        for item in completedDownloads { delete(item) }
    }

    private func startDownload(for item: DownloadItem) {
        let itemID = item.id
        let streamURL = item.streamURL
        let isHLS = item.mediaKind == .hls
        let outDir = downloadsRootURL().appendingPathComponent(itemID, isDirectory: true)
        let session = self.session

        updateItem(id: itemID) { $0.state = .downloading; $0.errorMessage = nil }

        let task = Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
                if isHLS {
                    let relPath = try await Self.downloadHLS(
                        itemID: itemID,
                        rawURLString: streamURL,
                        outDir: outDir,
                        session: session
                    ) { progress, bytes in
                        Task { @MainActor in
                            MacDownloadManager.shared.updateItem(id: itemID) {
                                $0.progress = progress
                                $0.fileSizeBytes = bytes
                            }
                        }
                    }
                    let finalSize = Self.dirSize(at: outDir)
                    await MainActor.run {
                        MacDownloadManager.shared.updateItem(id: itemID) {
                            $0.state = .completed
                            $0.progress = 1.0
                            $0.fileSizeBytes = finalSize
                            $0.relativeFilePath = relPath
                            $0.completedAt = Date()
                            $0.errorMessage = nil
                        }
                        MacDownloadManager.shared.activeTasks.removeValue(forKey: itemID)
                    }
                } else {
                    guard let url = URL(string: streamURL) else { throw URLError(.badURL) }
                    let (tempURL, response) = try await session.download(from: url)
                    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        throw URLError(.badServerResponse)
                    }
                    let dest = outDir.appendingPathComponent("video.mp4")
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.moveItem(at: tempURL, to: dest)
                    let size = Self.dirSize(at: outDir)
                    await MainActor.run {
                        MacDownloadManager.shared.updateItem(id: itemID) {
                            $0.state = .completed
                            $0.progress = 1.0
                            $0.fileSizeBytes = size
                            $0.relativeFilePath = "\(itemID)/video.mp4"
                            $0.completedAt = Date()
                            $0.errorMessage = nil
                        }
                        MacDownloadManager.shared.activeTasks.removeValue(forKey: itemID)
                    }
                }
            } catch is CancellationError {
                await MainActor.run {
                    MacDownloadManager.shared.activeTasks.removeValue(forKey: itemID)
                }
            } catch {
                await MainActor.run {
                    MacDownloadManager.shared.updateItem(id: itemID) {
                        $0.state = .failed
                        $0.errorMessage = error.localizedDescription
                    }
                    MacDownloadManager.shared.activeTasks.removeValue(forKey: itemID)
                }
            }
        }
        activeTasks[itemID] = task
    }

    private nonisolated static func downloadHLS(
        itemID: String,
        rawURLString: String,
        outDir: URL,
        session: URLSession,
        onProgress: @escaping @Sendable (Double, Int64) -> Void
    ) async throws -> String {
        guard var mediaURL = URL(string: rawURLString) else { throw URLError(.badURL) }
        var (data, _) = try await session.data(from: mediaURL)
        var text = String(data: data, encoding: .utf8) ?? ""

        if text.contains("#EXT-X-STREAM-INF") {
            if let variantLine = text.components(separatedBy: .newlines)
                .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                .first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
               let resolved = URL(string: variantLine, relativeTo: mediaURL)?.absoluteURL {
                mediaURL = resolved
                (data, _) = try await session.data(from: mediaURL)
                text = String(data: data, encoding: .utf8) ?? ""
            }
        }

        var lines = text.components(separatedBy: .newlines)
        let keyRegex = try? NSRegularExpression(pattern: "URI=\"([^\"]+)\"")
        var segments: [(Int, URL, String)] = []
        var segIdx = 0
        var keyIdx = 0

        for i in lines.indices {
            let trimmed = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("#EXT-X-KEY"), let regex = keyRegex {
                let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
                if let match = regex.firstMatch(in: trimmed, range: range),
                   match.numberOfRanges >= 2,
                   let uriRange = Range(match.range(at: 1), in: trimmed),
                   let fullRange = Range(match.range(at: 0), in: trimmed),
                   let keyURL = URL(string: String(trimmed[uriRange]), relativeTo: mediaURL)?.absoluteURL {
                    let keyName = "key_\(keyIdx).key"
                    keyIdx += 1
                    let keyDest = outDir.appendingPathComponent(keyName)
                    if !FileManager.default.fileExists(atPath: keyDest.path) {
                        let (kData, _) = try await session.data(from: keyURL)
                        try kData.write(to: keyDest)
                    }
                    lines[i] = trimmed.replacingCharacters(in: fullRange, with: "URI=\"\(keyName)\"")
                }
            } else if !trimmed.hasPrefix("#"),
                      let segURL = URL(string: trimmed, relativeTo: mediaURL)?.absoluteURL {
                let segName = String(format: "seg_%05d.ts", segIdx)
                segIdx += 1
                segments.append((i, segURL, segName))
                lines[i] = segName
            }
        }

        guard !segments.isEmpty else {
            throw NSError(domain: "PandaTV", code: -1, userInfo: [NSLocalizedDescriptionKey: "M3U8 內找不到影片分片"])
        }

        let total = segments.count
        var doneCount = 0
        var totalBytes: Int64 = 0

        // Download in batches of 4 concurrent segments
        var cursor = 0
        while cursor < segments.count {
            try Task.checkCancellation()
            let end = min(cursor + 4, segments.count)
            let batch = Array(segments[cursor..<end])
            cursor = end

            let batchBytes = try await withThrowingTaskGroup(of: Int64.self) { group in
                for (_, segURL, segName) in batch {
                    group.addTask {
                        let dest = outDir.appendingPathComponent(segName)
                        if FileManager.default.fileExists(atPath: dest.path) {
                            let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path)
                            return (attrs?[.size] as? Int64) ?? 0
                        }
                        let (segData, _) = try await session.data(from: segURL)
                        try segData.write(to: dest)
                        return Int64(segData.count)
                    }
                }
                var sum: Int64 = 0
                for try await b in group { sum += b }
                return sum
            }
            doneCount += batch.count
            totalBytes += batchBytes
            onProgress(min(Double(doneCount) / Double(total), 0.99), totalBytes)
        }

        let indexDest = outDir.appendingPathComponent("index.m3u8")
        try lines.joined(separator: "\n").write(to: indexDest, atomically: true, encoding: .utf8)
        return "\(itemID)/index.m3u8"
    }

    private nonisolated static func dirSize(at url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    private func updateItem(id: String, mutate: (inout DownloadItem) -> Void) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[idx])
        save()
    }

    private func reconcileInterrupted() {
        var changed = false
        for idx in items.indices {
            if items[idx].state == .downloading || items[idx].state == .queued {
                items[idx].state = .paused
                changed = true
            }
        }
        if changed { save() }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([DownloadItem].self, from: data) else { return }
        items = decoded
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}

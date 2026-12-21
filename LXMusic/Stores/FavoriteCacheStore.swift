import Foundation
import Observation

/// Live cache status for an individual track in Favorites.
enum TrackCacheState: Equatable, Sendable {
    case notCached
    case queued
    case downloading(Double) // 0.0 ... 1.0
    case cached(quality: AudioQuality, fileSize: Int64)
    case failed(String)

    var isCached: Bool {
        if case .cached = self { return true }
        return false
    }

    var isInFlight: Bool {
        switch self {
        case .queued, .downloading: return true
        default: return false
        }
    }
}

/// Persistent disk record for a cached favorite track (audio + optional offline cover & lyrics).
struct CachedTrackRecord: Codable, Hashable, Sendable {
    let musicId: String
    let audioFileName: String
    let coverFileName: String?
    let lyricFileName: String?
    let quality: AudioQuality
    let fileSize: Int64
    let cachedAt: Date
}

/// Manages persistent offline audio, cover art, and lyric caching for tracks in "我的收藏".
/// Files are stored under `Application Support/LXMusicData/FavoriteCache` (excluded from iCloud backup)
/// so iOS does not purge them unexpectedly under temporary cache pressure.
@Observable
@MainActor
final class FavoriteCacheStore {
    private(set) var records: [String: CachedTrackRecord] = [:]
    private(set) var states: [String: TrackCacheState] = [:]
    private(set) var totalCachedSizeBytes: Int64 = 0

    var cachedCount: Int { records.count }

    var formattedTotalSize: String {
        FormatUtils.sizeFormate(totalCachedSizeBytes)
    }

    var activeDownloadCount: Int {
        activeTasks.count + pendingQueue.count
    }

    var isDownloadingAny: Bool {
        !activeTasks.isEmpty || !pendingQueue.isEmpty
    }

    let cacheDirectory: URL
    private var indexURL: URL { cacheDirectory.appendingPathComponent("index.json") }

    private let fm = FileManager.default
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    private let decoder = JSONDecoder()

    private let maxConcurrentDownloads = 2
    private var pendingQueue: [MusicInfo] = []
    private var activeTasks: [String: Task<Void, Never>] = [:]

    private unowned let settingsStore: SettingsStore
    private unowned let userApiStore: UserApiStore

    /// Optional URL resolver (wired to `PlayerController.resolvePlayURL` so downloads also benefit from cross-source fallback).
    var resolvePlayableURL: ((MusicInfo) async throws -> (url: String, quality: AudioQuality))?

    init(
        settingsStore: SettingsStore,
        userApiStore: UserApiStore,
        baseDirectory: URL? = nil
    ) {
        self.settingsStore = settingsStore
        self.userApiStore = userApiStore
        self.cacheDirectory = baseDirectory
            ?? PersistenceStore.shared.dataDirectory.appendingPathComponent("FavoriteCache", isDirectory: true)

        prepareDirectory()
        loadIndexFromDisk()
    }

    private func prepareDirectory() {
        try? fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        var dirURL = cacheDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dirURL.setResourceValues(values)
    }

    // MARK: - Lookup APIs (O(1) Synchronous)

    func state(for musicId: String) -> TrackCacheState {
        states[musicId] ?? .notCached
    }

    func isCached(_ musicId: String) -> Bool {
        cachedAudioURL(for: musicId) != nil
    }

    func cachedAudioURL(for musicId: String) -> URL? {
        guard let record = records[musicId] else { return nil }
        let url = cacheDirectory.appendingPathComponent(record.audioFileName)
        guard fm.fileExists(atPath: url.path) else { return nil }
        return url
    }

    func cachedQuality(for musicId: String) -> AudioQuality? {
        records[musicId]?.quality
    }

    func cachedCoverURL(for musicId: String) -> URL? {
        guard let name = records[musicId]?.coverFileName else { return nil }
        let url = cacheDirectory.appendingPathComponent(name)
        return fm.fileExists(atPath: url.path) ? url : nil
    }

    func cachedLyric(for musicId: String) -> LyricInfo? {
        guard let name = records[musicId]?.lyricFileName else { return nil }
        let url = cacheDirectory.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url),
              let info = try? decoder.decode(LyricInfo.self, from: data) else {
            return nil
        }
        return info
    }

    func cachedCount(in tracks: [MusicInfo]) -> Int {
        tracks.reduce(0) { acc, item in
            acc + (records[item.id] != nil ? 1 : 0)
        }
    }

    // MARK: - Enqueue & Lifecycle Actions

    func enqueue(_ track: MusicInfo, force: Bool = false) {
        guard track.source != .local else { return }
        if !force, isCached(track.id) { return }
        if activeTasks[track.id] != nil { return }
        if pendingQueue.contains(where: { $0.id == track.id }) { return }
        guard userApiStore.activeScript != nil && userApiStore.runtimeStatus.isInitialized else {
            return
        }

        states[track.id] = .queued
        pendingQueue.append(track)
        pumpQueue()
    }

    func enqueueAll(_ tracks: [MusicInfo]) {
        guard userApiStore.activeScript != nil && userApiStore.runtimeStatus.isInitialized else {
            return
        }
        for track in tracks {
            guard track.source != .local else { continue }
            if isCached(track.id) { continue }
            if activeTasks[track.id] != nil { continue }
            if pendingQueue.contains(where: { $0.id == track.id }) { continue }
            states[track.id] = .queued
            pendingQueue.append(track)
        }
        pumpQueue()
    }

    func cancelAllPending() {
        for item in pendingQueue {
            if records[item.id] == nil {
                states.removeValue(forKey: item.id)
            }
        }
        pendingQueue.removeAll()
        for (id, task) in activeTasks {
            task.cancel()
            if records[id] == nil {
                states.removeValue(forKey: id)
            }
        }
        activeTasks.removeAll()
    }

    func removeCache(for musicId: String) {
        removeCaches(for: [musicId])
    }

    func removeCaches(for musicIds: Set<String>) {
        guard !musicIds.isEmpty else { return }
        pendingQueue.removeAll { musicIds.contains($0.id) }
        for id in musicIds {
            if let task = activeTasks.removeValue(forKey: id) {
                task.cancel()
            }
            if let rec = records.removeValue(forKey: id) {
                deleteFiles(for: rec)
            }
            states.removeValue(forKey: id)
        }
        recalculateTotalSize()
        persistIndex()
        pumpQueue()
    }

    func pruneCachesNotIn(_ validIds: Set<String>) {
        let staleIds = Set(records.keys).subtracting(validIds)
        if !staleIds.isEmpty {
            removeCaches(for: staleIds)
        }
    }

    func clearAllCaches() {
        cancelAllPending()
        for rec in records.values {
            deleteFiles(for: rec)
        }
        records.removeAll()
        states.removeAll()
        totalCachedSizeBytes = 0
        try? fm.removeItem(at: indexURL)
    }

    // MARK: - Direct Store Helper (used by download pipeline & tests)

    @discardableResult
    func storeDownloadedFiles(
        musicId: String,
        audioTempURL: URL,
        audioExtension: String,
        quality: AudioQuality,
        coverData: Data? = nil,
        lyricInfo: LyricInfo? = nil
    ) throws -> CachedTrackRecord {
        prepareDirectory()
        let key = CryptoUtils.md5Hex(musicId)
        let audioFileName = "\(key).\(audioExtension)"
        let audioDestURL = cacheDirectory.appendingPathComponent(audioFileName)

        if let old = records[musicId] {
            deleteFiles(for: old)
        }
        if fm.fileExists(atPath: audioDestURL.path) {
            try? fm.removeItem(at: audioDestURL)
        }
        try fm.moveItem(at: audioTempURL, to: audioDestURL)

        let audioSize = (try? fm.attributesOfItem(atPath: audioDestURL.path)[.size] as? Int64) ?? 0
        guard audioSize > 0 else {
            try? fm.removeItem(at: audioDestURL)
            throw MusicSDKError.apiError("下载的音频文件为空")
        }

        var coverFileName: String? = nil
        if let coverData, !coverData.isEmpty {
            let cName = "\(key)_cover.jpg"
            let cURL = cacheDirectory.appendingPathComponent(cName)
            if (try? coverData.write(to: cURL, options: .atomic)) != nil {
                coverFileName = cName
            }
        }

        var lyricFileName: String? = nil
        if let lyricInfo, !lyricInfo.isEmpty {
            let lName = "\(key)_lyric.json"
            let lURL = cacheDirectory.appendingPathComponent(lName)
            if let data = try? encoder.encode(lyricInfo),
               (try? data.write(to: lURL, options: .atomic)) != nil {
                lyricFileName = lName
            }
        }

        let record = CachedTrackRecord(
            musicId: musicId,
            audioFileName: audioFileName,
            coverFileName: coverFileName,
            lyricFileName: lyricFileName,
            quality: quality,
            fileSize: audioSize,
            cachedAt: Date()
        )
        records[musicId] = record
        states[musicId] = .cached(quality: quality, fileSize: audioSize)
        recalculateTotalSize()
        persistIndex()
        return record
    }

    // MARK: - Queue Execution

    private func pumpQueue() {
        while activeTasks.count < maxConcurrentDownloads, !pendingQueue.isEmpty {
            let next = pendingQueue.removeFirst()
            if activeTasks[next.id] != nil { continue }
            let trackId = next.id
            let task = Task { [weak self] in
                await self?.performCacheDownload(for: next)
                await MainActor.run { [weak self] in
                    self?.activeTasks.removeValue(forKey: trackId)
                    self?.pumpQueue()
                }
            }
            activeTasks[trackId] = task
        }
    }

    private func performCacheDownload(for track: MusicInfo) async {
        states[track.id] = .downloading(0)

        do {
            // 1. Resolve playable audio URL & quality (prefer wired resolver with cross-source fallback)
            let urlString: String
            let quality: AudioQuality
            if let resolver = resolvePlayableURL {
                let resolved = try await resolver(track)
                urlString = resolved.url
                quality = resolved.quality
            } else {
                let supported = userApiStore.supportedQualities(for: track.source)
                let targetQuality = AudioQuality.resolvePlayQuality(
                    preferred: settingsStore.settings.playQuality,
                    musicInfo: track,
                    supportedBySource: supported
                )
                quality = targetQuality
                if let cachedUrl = PersistenceStore.shared.getCachedMusicUrl(musicId: track.id, quality: targetQuality) {
                    urlString = cachedUrl
                } else {
                    let fetched = try await userApiStore.requestMusicUrl(source: track.source, quality: targetQuality, musicInfo: track)
                    PersistenceStore.shared.saveCachedMusicUrl(musicId: track.id, quality: targetQuality, url: fetched)
                    urlString = fetched
                }
            }

            try Task.checkCancellation()
            guard let audioURL = URL(string: urlString) else {
                throw MusicSDKError.apiError("无效的音频链接")
            }

            // 2. Fetch cover & lyrics in parallel with streaming audio download
            async let coverTask: Data? = Self.fetchCoverData(for: track)
            async let lyricTask: LyricInfo? = Self.fetchLyricInfo(for: track)

            let downloadResult = try await Self.downloadAudioToTempFile(from: audioURL) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.activeTasks[track.id] != nil else { return }
                    self.states[track.id] = .downloading(progress)
                }
            }

            try Task.checkCancellation()

            // Guard against small HTML error pages masquerading as audio
            let downloadedSize = (try? fm.attributesOfItem(atPath: downloadResult.tempURL.path)[.size] as? Int64) ?? 0
            guard downloadedSize >= 4096 else {
                try? fm.removeItem(at: downloadResult.tempURL)
                throw MusicSDKError.apiError("音频文件异常，缓存失败")
            }

            let ext = Self.inferAudioExtension(
                url: audioURL,
                mimeType: downloadResult.mimeType,
                quality: quality
            )

            let (coverData, lyricInfo) = await (coverTask, lyricTask)
            try Task.checkCancellation()

            try storeDownloadedFiles(
                musicId: track.id,
                audioTempURL: downloadResult.tempURL,
                audioExtension: ext,
                quality: quality,
                coverData: coverData,
                lyricInfo: lyricInfo
            )
        } catch is CancellationError {
            if records[track.id] == nil {
                states.removeValue(forKey: track.id)
            }
        } catch {
            if records[track.id] == nil {
                states[track.id] = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: - Persistence & Disk Helpers

    private func loadIndexFromDisk() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? decoder.decode([String: CachedTrackRecord].self, from: data) else {
            records = [:]
            states = [:]
            totalCachedSizeBytes = 0
            return
        }

        var valid: [String: CachedTrackRecord] = [:]
        var newStates: [String: TrackCacheState] = [:]
        var didDropMissing = false

        for (id, rec) in decoded {
            let path = cacheDirectory.appendingPathComponent(rec.audioFileName).path
            if fm.fileExists(atPath: path) {
                valid[id] = rec
                newStates[id] = .cached(quality: rec.quality, fileSize: rec.fileSize)
            } else {
                didDropMissing = true
            }
        }

        records = valid
        states = newStates
        recalculateTotalSize()
        if didDropMissing {
            persistIndex()
        }
    }

    private func persistIndex() {
        if let data = try? encoder.encode(records) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    private func deleteFiles(for record: CachedTrackRecord) {
        try? fm.removeItem(at: cacheDirectory.appendingPathComponent(record.audioFileName))
        if let cover = record.coverFileName {
            try? fm.removeItem(at: cacheDirectory.appendingPathComponent(cover))
        }
        if let lyric = record.lyricFileName {
            try? fm.removeItem(at: cacheDirectory.appendingPathComponent(lyric))
        }
    }

    private func recalculateTotalSize() {
        var total: Int64 = 0
        for rec in records.values {
            total += rec.fileSize
            if let cover = rec.coverFileName {
                let p = cacheDirectory.appendingPathComponent(cover).path
                total += (try? fm.attributesOfItem(atPath: p)[.size] as? Int64) ?? 0
            }
            if let lyric = rec.lyricFileName {
                let p = cacheDirectory.appendingPathComponent(lyric).path
                total += (try? fm.attributesOfItem(atPath: p)[.size] as? Int64) ?? 0
            }
        }
        totalCachedSizeBytes = total
    }

    // MARK: - Static Network & Format Helpers

    static func inferAudioExtension(url: URL, mimeType: String?, quality: AudioQuality) -> String {
        if let mime = mimeType?.lowercased() {
            if mime.contains("flac") { return "flac" }
            if mime.contains("mpeg") || mime.contains("mp3") { return "mp3" }
            if mime.contains("mp4") || mime.contains("aac") || mime.contains("m4a") { return "m4a" }
            if mime.contains("wav") { return "wav" }
            if mime.contains("ogg") { return "ogg" }
        }
        let pathExt = url.pathExtension.lowercased()
        let allowedExts: Set<String> = ["mp3", "flac", "m4a", "aac", "wav", "ape", "ogg"]
        if allowedExts.contains(pathExt) {
            return pathExt
        }
        switch quality {
        case .flac, .flac24bit: return "flac"
        case .wav: return "wav"
        case .ape: return "ape"
        default: return "mp3"
        }
    }

    private struct DownloadResult: Sendable {
        let tempURL: URL
        let mimeType: String?
    }

    private static func downloadAudioToTempFile(
        from url: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> DownloadResult {
        var request = URLRequest(url: url, timeoutInterval: 90)
        request.setValue(HTTPClient.defaultUserAgent, forHTTPHeaderField: "User-Agent")

        let delegate = StreamingDownloadDelegate(onProgress: onProgress)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (tempLocation, response) = try await session.download(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: tempLocation)
            throw MusicSDKError.httpStatus(http.statusCode, "音频下载失败")
        }

        // Move out of ephemeral URLSession temp location before session finishes
        let stableTemp = FileManager.default.temporaryDirectory
            .appendingPathComponent("lx_dl_\(UUID().uuidString).tmp")
        try FileManager.default.moveItem(at: tempLocation, to: stableTemp)
        return DownloadResult(tempURL: stableTemp, mimeType: response.mimeType)
    }

    private static func fetchCoverData(for track: MusicInfo) async -> Data? {
        var picStr = track.meta.picUrl
        if (picStr == nil || picStr?.isEmpty == true),
           let sdk = MusicSDKRegistry.shared.sdk(for: track.source) {
            picStr = try? await sdk.getPic(musicInfo: track)
        }
        guard let picStr, !picStr.isEmpty, let url = URL(string: picStr) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(HTTPClient.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              !data.isEmpty else {
            return nil
        }
        return data
    }

    private static func fetchLyricInfo(for track: MusicInfo) async -> LyricInfo? {
        if let cached = PersistenceStore.shared.getCachedLyric(musicId: track.id, source: track.source) {
            return cached
        }
        guard let sdk = MusicSDKRegistry.shared.sdk(for: track.source),
              let info = try? await sdk.getLyric(musicInfo: track),
              RegexHelper.test(#"\[\d{1,2}:.*\d{1,4}\]"#, in: info.lyric) else {
            return nil
        }
        PersistenceStore.shared.saveCachedLyric(musicId: track.id, info: info)
        return info
    }
}

private final class StreamingDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var lastReportedProgress: Double = -1

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let ratio = min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0), 1)
        let shouldReport: Bool = lock.withLock {
            if ratio - lastReportedProgress >= 0.03 || ratio >= 1.0 {
                lastReportedProgress = ratio
                return true
            }
            return false
        }
        if shouldReport {
            onProgress(ratio)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // Handled by async `session.download(for:)`
    }
}

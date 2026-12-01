import CryptoKit
import Foundation
import Observation
import SwiftUI

/// 받지 않고 바로 듣기(임시 재생).
/// 확장은 곡 주소를 주지 않고 파일로만 받아 주므로, 곡을 앱 캐시 폴더에 받아 두고 받는 즉시 튼다.
/// 보관함·연결 폴더에는 넣지 않고, 정한 용량을 넘으면 오래 안 들은 곡부터 지운다.
@MainActor
@Observable
final class StreamCache {
    static let shared = StreamCache()

    /// 대기열에 넣을 때 쓰는 경로 앞머리. `LibraryPaths.url(forRelative:)`가 캐시 폴더로 바꾼다.
    nonisolated static let pathPrefix = "@stream/"

    nonisolated static var root: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("TuneStream", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    nonisolated static func isStream(_ relativePath: String) -> Bool {
        relativePath.hasPrefix(pathPrefix)
    }

    struct Entry: Codable, Identifiable, Hashable {
        var key: String
        var track: ProviderTrack
        var providerName: String
        var quality: String
        var fileName: String
        var title: String
        var artist: String
        var album: String
        var duration: Double
        var artworkFile: String?
        var bytes: Int64
        var lastPlayedAt: Date

        var id: String { key }
        var fileURL: URL { StreamCache.root.appendingPathComponent(fileName) }
    }

    enum QualityMode: String, CaseIterable, Identifiable {
        case fast, same
        var id: String { rawValue }
        var title: String {
            switch self {
            case .fast: "빠르게 (손실 압축)"
            case .same: "받기 음질과 같게"
            }
        }
    }

    enum TapAction: String, CaseIterable, Identifiable {
        case play, download
        var id: String { rawValue }
        var title: String {
            switch self {
            case .play: "바로 재생"
            case .download: "받기"
            }
        }
    }

    static let qualityKey = "stream.quality"
    static let limitKey = "stream.limitMB"
    static let tapActionKey = "stream.tapAction"
    static let limitChoices = [500, 1000, 2000, 5000]

    private(set) var entries: [String: Entry] = [:]
    /// 지금 받고 있는 곡(행에 진행 표시를 띄운다)
    private(set) var loadingID: String?
    private(set) var progress: Double = 0

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var box: ProviderClientBox?
    @ObservationIgnored private let saveQueue = DispatchQueue(label: "tune.stream-cache.save", qos: .utility)

    private init() {
        load()
    }

    var totalBytes: Int64 { entries.values.reduce(0) { $0 + $1.bytes } }

    var limitBytes: Int64 {
        let mb = UserDefaults.standard.object(forKey: Self.limitKey) as? Int ?? 1000
        return Int64(mb) * 1024 * 1024
    }

    static var tapAction: TapAction {
        TapAction(rawValue: UserDefaults.standard.string(forKey: tapActionKey) ?? "") ?? .play
    }

    func entry(forRelativePath path: String) -> Entry? {
        guard Self.isStream(path) else { return nil }
        let name = String(path.dropFirst(Self.pathPrefix.count))
        return entries.values.first { $0.fileName == name }
    }

    // MARK: - 재생

    /// 검색 결과의 곡 하나를 바로 튼다.
    func play(_ track: ProviderTrack, store: ExtensionStore, toasts: ToastCenter) {
        play([track], startAt: 0, store: store, toasts: toasts)
    }

    /// 앨범·플레이리스트처럼 여러 곡을 이어서 튼다. 누른 곡부터 받아 틀고,
    /// 재생 중인 곡보다 두 곡 앞까지만 미리 받아 대기열 뒤에 붙인다.
    func play(_ tracks: [ProviderTrack], startAt start: Int, store: ExtensionStore, toasts: ToastCenter) {
        guard tracks.indices.contains(start) else { return }
        let list = Array(tracks[start...])
        // 같은 곡을 연달아 누르면(받는 중) 무시한다.
        if let loadingID, loadingID == list.first?.id, task != nil { return }
        cancelLoading()
        task = Task { [weak self] in
            await self?.runSession(list, store: store, toasts: toasts)
        }
    }

    func cancelLoading() {
        box?.cancel()
        task?.cancel()
        box = nil
        task = nil
        loadingID = nil
        progress = 0
    }

    private static let prefetchAhead = 2

    private func runSession(_ tracks: [ProviderTrack], store: ExtensionStore, toasts: ToastCenter) async {
        var appended: [UUID] = []
        var skipped = 0
        defer {
            if !Task.isCancelled {
                task = nil
                loadingID = nil
                progress = 0
            }
        }
        for track in tracks {
            guard !Task.isCancelled else { return }
            if !appended.isEmpty {
                // 사용자가 다른 곡을 틀었으면(대기열에서 우리 곡이 사라짐) 이어 받기를 멈춘다.
                guard await waitForRoom(appended) else { return }
            }
            guard let entry = await entry(for: track, store: store, toasts: toasts, quiet: !appended.isEmpty) else {
                guard !Task.isCancelled else { return }
                skipped += 1
                continue
            }
            guard !Task.isCancelled else { return }
            var updated = entry
            updated.lastPlayedAt = .now
            entries[entry.key] = updated
            save()
            let item = QueueItem(stream: updated)
            if appended.isEmpty {
                PlayerEngine.shared.play(items: [item])
            } else {
                guard let last = appended.last, PlayerEngine.shared.queue.contains(where: { $0.uid == last }) else { return }
                PlayerEngine.shared.append(items: [item])
            }
            appended.append(item.uid)
        }
        if skipped > 0, !appended.isEmpty, tracks.count > 1 {
            toasts.show("재생하지 못한 곡 \(skipped)곡은 건너뛰었어요", symbol: "forward.end")
        }
    }

    /// 재생 중인 곡이 우리가 붙인 곡 중 끝에서 `prefetchAhead`곡 안으로 올 때까지 기다린다.
    /// 우리 곡이 더 이상 재생 중이 아니면 false.
    private func waitForRoom(_ appended: [UUID]) async -> Bool {
        while !Task.isCancelled {
            guard let current = PlayerEngine.shared.current?.uid,
                  let position = appended.firstIndex(of: current) else { return false }
            if appended.count - 1 - position < Self.prefetchAhead { return true }
            try? await Task.sleep(for: .seconds(1))
        }
        return false
    }

    /// 받아 둔 곡이면 바로, 아니면 받아서 캐시에 넣는다.
    private func entry(for track: ProviderTrack, store: ExtensionStore, toasts: ToastCenter, quiet: Bool) async -> Entry? {
        let key = Self.key(for: track)
        if let entry = entries[key], FileManager.default.fileExists(atPath: entry.fileURL.path) {
            return entry
        }
        loadingID = track.id
        progress = 0
        defer {
            if loadingID == track.id {
                loadingID = nil
                progress = 0
            }
            box = nil
        }
        // 정보 전용 확장(Spotify, 멜론 등)의 곡이면 받을 수 있는 확장에서 같은 곡을 찾는다.
        var source = track
        guard var installed = store.installedExtension(id: track.providerID) else { return nil }
        if !installed.manifest.isDownloadProvider {
            guard let match = await ProviderMatching.first(track: track, store: store) else {
                if !Task.isCancelled, !quiet {
                    toasts.show("재생할 수 있는 확장에서 이 곡을 찾지 못했어요", symbol: "exclamationmark.circle")
                }
                return nil
            }
            installed = match.installed
            source = match.track
        }
        guard !Task.isCancelled else { return nil }

        let quality = Self.streamQuality(for: installed, store: store)
        let staging = ExtensionPaths.staging(for: UUID())
        defer { try? FileManager.default.removeItem(at: staging) }
        let clientBox = ProviderClientBox()
        self.box = clientBox
        let loadingTrackID = track.id
        do {
            let environment = try store.providerEnvironment(for: installed)
            let onProgress: @Sendable (Double) -> Void = { value in
                Task { @MainActor in
                    guard StreamCache.shared.loadingID == loadingTrackID else { return }
                    StreamCache.shared.progress = max(0, min(1, value))
                }
            }
            var result = try await DownloadManager.performDownload(
                environment: environment,
                staging: staging,
                track: source,
                quality: quality,
                output: staging.appendingPathComponent("track.flac"),
                box: clientBox,
                progress: onProgress,
                logger: { _, _ in }
            )
            guard !clientBox.isCancelled, !Task.isCancelled else { return nil }
            let downloadedPath = result.filePath
            if let remuxed = try await Task.detached(priority: .userInitiated, operation: {
                try OpusRemux.convertIfNeeded(URL(fileURLWithPath: downloadedPath))
            }).value {
                result.filePath = remuxed.path
            }

            let file = URL(fileURLWithPath: result.filePath)
            let ext = file.pathExtension.isEmpty ? "m4a" : file.pathExtension.lowercased()
            let fileName = "\(Self.fileStem(for: key)).\(ext)"
            let destination = Self.root.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: file, to: destination)
            guard await MetadataReader.isPlayable(destination) else {
                try? FileManager.default.removeItem(at: destination)
                throw ProviderError.downloadFailed("받은 파일을 재생할 수 없어요.")
            }

            let meta = result.metadata
            let cover = await Self.artwork(meta.coverURL ?? track.coverURL)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
            let entry = Entry(
                key: key,
                track: track,
                providerName: installed.title,
                quality: quality,
                fileName: fileName,
                title: meta.title.isEmpty ? track.title : meta.title,
                artist: meta.artist.isEmpty ? track.artist : meta.artist,
                album: meta.album.isEmpty ? track.album : meta.album,
                duration: Double(track.durationMs) / 1000,
                artworkFile: cover.flatMap { ArtworkStore.save($0) },
                bytes: bytes,
                lastPlayedAt: .now
            )
            entries[key] = entry
            evictIfNeeded()
            return entry
        } catch {
            guard !clientBox.isCancelled, !Task.isCancelled else { return nil }
            if !quiet {
                toasts.show("바로 재생하지 못했어요 · \(ExtensionErrorText.localized(error))", symbol: "exclamationmark.circle")
            }
            return nil
        }
    }

    // MARK: - 보관함에 저장

    /// 임시로 듣던 곡을 정식으로 받는다(설정한 받기 음질, 태그, 저장 위치 그대로).
    func saveToLibrary(_ entry: Entry, store: ExtensionStore, downloads: DownloadManager, toasts: ToastCenter) {
        guard let installed = store.installedExtension(id: entry.track.providerID) else {
            toasts.show("이 곡을 찾은 확장이 지워졌어요", symbol: "exclamationmark.circle")
            return
        }
        if installed.manifest.isDownloadProvider {
            downloads.enqueue(track: entry.track, extension: installed)
            toasts.show("보관함에 받는 중 · \(entry.title)", symbol: "arrow.down.circle.fill")
        } else {
            Task { @MainActor in
                guard let match = await ProviderMatching.first(track: entry.track, store: store) else {
                    toasts.show("받을 수 있는 확장에서 이 곡을 찾지 못했어요", symbol: "exclamationmark.circle")
                    return
                }
                downloads.enqueue(track: match.track, extension: match.installed)
                toasts.show("보관함에 받는 중 · \(entry.title)", symbol: "arrow.down.circle.fill")
            }
        }
    }

    // MARK: - 정리

    func clear() {
        cancelLoading()
        let playing = playingFileNames()
        for entry in entries.values where !playing.contains(entry.fileName) {
            try? FileManager.default.removeItem(at: entry.fileURL)
            entries[entry.key] = nil
        }
        save()
    }

    /// 용량을 넘으면 오래 안 들은 곡부터 지운다. 대기열에 있는 곡은 남긴다.
    func evictIfNeeded() {
        var total = totalBytes
        let limit = limitBytes
        guard total > limit else { save(); return }
        let playing = playingFileNames()
        for entry in entries.values.sorted(by: { $0.lastPlayedAt < $1.lastPlayedAt }) where total > limit {
            guard !playing.contains(entry.fileName) else { continue }
            try? FileManager.default.removeItem(at: entry.fileURL)
            entries[entry.key] = nil
            total -= entry.bytes
        }
        save()
    }

    private func playingFileNames() -> Set<String> {
        let player = PlayerEngine.shared
        let paths = (player.queue + player.history).map(\.relativePath).filter(Self.isStream)
        return Set(paths.map { String($0.dropFirst(Self.pathPrefix.count)) })
    }

    // MARK: - 음질

    /// 빠르게: 확장이 손실 압축 음질을 주면 그중 가장 좋은 것(목록 앞쪽). 없으면 받기 음질.
    static func streamQuality(for installed: InstalledExtension, store: ExtensionStore) -> String {
        let fallback = store.defaultQuality(for: installed)
        let mode = QualityMode(rawValue: UserDefaults.standard.string(forKey: qualityKey) ?? "") ?? .fast
        guard mode == .fast else { return fallback }
        let options = installed.manifest.qualityOptions
        if let lossy = options.first(where: { $0.kind?.lowercased() == "lossy" }) { return lossy.id }
        let hints = ["320", "aac", "mp3", "opus", "high"]
        if let guess = options.first(where: { option in
            option.kind?.lowercased() != "spatial" && hints.contains { option.id.lowercased().contains($0) }
        }) { return guess.id }
        return fallback
    }

    // MARK: - 저장

    private static func key(for track: ProviderTrack) -> String { track.id }

    private static func fileStem(for key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// 같은 곡은 늘 같은 ID로 재생 기록에 쌓이게 한다.
    nonisolated static func stableID(for key: String) -> UUID {
        let bytes = Array(SHA256.hash(data: Data(("stream:" + key).utf8)).prefix(16))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private static func artwork(_ urlString: String?) async -> Data? {
        guard let urlString, let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Tune/\(ExtensionStore.appVersion) (iOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count < 8 * 1024 * 1024 else { return nil }
        return data
    }

    private static var indexURL: URL { root.appendingPathComponent("index.json") }

    private func load() {
        guard let data = try? Data(contentsOf: Self.indexURL),
              let decoded = try? JSONDecoder().decode([Entry].self, from: data) else { return }
        // 시스템이 캐시를 비웠으면 파일이 없는 항목은 버린다.
        entries = Dictionary(
            decoded.filter { FileManager.default.fileExists(atPath: $0.fileURL.path) }.map { ($0.key, $0) },
            uniquingKeysWith: { a, _ in a }
        )
    }

    private func save() {
        let snapshot = Array(entries.values)
        let url = Self.indexURL
        saveQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}

extension QueueItem {
    init(stream entry: StreamCache.Entry) {
        self.init(
            previewFile: entry.fileURL,
            title: entry.title,
            artist: entry.artist,
            album: entry.album,
            artworkFile: entry.artworkFile,
            duration: entry.duration
        )
        trackID = StreamCache.stableID(for: entry.key)
        relativePath = StreamCache.pathPrefix + entry.fileName
        albumArtist = entry.track.albumArtist.isEmpty ? entry.artist : entry.track.albumArtist
    }
}

import Foundation
import Observation
import SwiftData
import UIKit

/// 언제 동기화를 예약했는지 (디바운스 간격을 정하는 데만 쓴다)
enum PickleSyncReason {
    case library
    case favorite
    case playStart
    case play
    case foreground
    case manual
}

/// 피클(Pickle)과 Tune을 잇는 중심부.
/// - 보관함·좋아요·최근 재생 기록이 바뀌면 디바운스해서 `POST /api/sync`로 조용히 올린다.
/// - 피클이 올린 추천곡을 `GET /api/recommendations`로 받아 오고, 설치된 다운로드 확장으로 검색해 대기열에 넣는다.
@MainActor
@Observable
final class PickleSyncCenter {
    static let shared = PickleSyncCenter()

    enum Keys {
        static let url = "pickleSyncURL"
        static let autoSync = "pickleSyncAuto"
        static let lastSyncAt = "pickleSyncLastAt"
        static let queuedJobs = "pickleSyncQueuedJobs"
        /// SideStore 서명 빌드에서 키체인에 못 넣을 때만 쓰는 기기 저장소 자리.
        static let fallbackToken = "pickleSyncTokenFallback"
    }

    // MARK: 설정 (설정 화면이 읽고 쓴다)

    var serverURL: String {
        didSet {
            guard serverURL != oldValue else { return }
            UserDefaults.standard.set(serverURL, forKey: Keys.url)
        }
    }

    var autoSyncEnabled: Bool {
        didSet { UserDefaults.standard.set(autoSyncEnabled, forKey: Keys.autoSync) }
    }

    /// 토큰이 저장돼 있는지 (값 자체는 화면에 보여 주지 않는다)
    private(set) var hasToken = false
    private(set) var lastSyncAt: Date?
    private(set) var lastSyncError: String?
    private(set) var isSyncing = false

    // MARK: 추천곡

    private(set) var recommendations: [PickleRecommendation] = []
    private(set) var recommendationsUpdatedAt: String?
    private(set) var recommendationsError: String?
    private(set) var isLoadingRecommendations = false

    // MARK: 내부

    @ObservationIgnored private var token = ""
    @ObservationIgnored private var context: ModelContext?
    @ObservationIgnored private weak var downloads: DownloadManager?
    @ObservationIgnored private weak var extensionStore: ExtensionStore?
    /// 정규화한 제목 → 아티스트들. "이미 보관함에 있음"을 빠르게 확인하려고 들고 있는다.
    @ObservationIgnored private var ownedTitles: [String: [String]] = [:]
    /// 추천곡 id → 그 곡을 받으려고 넣은 다운로드 작업 id
    @ObservationIgnored private var queuedJobs: [String: UUID] = [:]
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var syncAgainAfterCurrent = false

    private init() {
        let defaults = UserDefaults.standard
        serverURL = defaults.string(forKey: Keys.url) ?? ""
        autoSyncEnabled = defaults.object(forKey: Keys.autoSync) as? Bool ?? true
        lastSyncAt = defaults.object(forKey: Keys.lastSyncAt) as? Date
        queuedJobs = Self.loadQueuedJobs()
        token = PickleKeychain.readToken() ?? defaults.string(forKey: Keys.fallbackToken) ?? ""
        hasToken = !token.isEmpty
    }

    /// 주소와 토큰이 모두 있어 서버와 이야기할 수 있는 상태
    var isConfigured: Bool {
        hasToken && PickleAPI.endpoint(serverURL, path: "/health") != nil
    }

    var normalizedServerURL: String { PickleAPI.normalizeBase(serverURL) }

    // MARK: - 토큰

    /// 설정 화면에서 입력한 토큰을 기기에 저장한다. (코드에는 남지 않는다)
    @discardableResult
    func saveToken(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return false }
        token = value
        hasToken = true
        if PickleKeychain.saveToken(value) {
            UserDefaults.standard.removeObject(forKey: Keys.fallbackToken)
        } else {
            // SideStore로 다시 서명한 빌드는 키체인 권한이 없을 수 있어 기기 저장소에 둔다.
            UserDefaults.standard.set(value, forKey: Keys.fallbackToken)
        }
        return true
    }

    func clearToken() {
        token = ""
        hasToken = false
        PickleKeychain.deleteToken()
        UserDefaults.standard.removeObject(forKey: Keys.fallbackToken)
    }

    // MARK: - 연결

    func attach(context: ModelContext, downloads: DownloadManager, extensionStore: ExtensionStore) {
        self.context = context
        self.downloads = downloads
        self.extensionStore = extensionStore
        rebuildOwnedIndex(context: context)
        reconcileJobs()
    }

    // MARK: - 동기화 (앱 → 서버)

    enum SyncResult {
        case success(Date)
        case failure(String)
        case notConfigured
        case alreadyRunning
    }

    /// 바뀐 내용을 잠시 모았다가 조용히 올린다. 실패해도 화면에 알리지 않는다.
    func scheduleSync(reason: PickleSyncReason, delay: Duration? = nil) {
        guard autoSyncEnabled, hasToken,
              PickleAPI.endpoint(serverURL, path: "/health") != nil else { return }
        let wait: Duration = delay ?? {
            switch reason {
            case .playStart: return .seconds(6)
            case .foreground, .library: return .seconds(3)
            default: return .seconds(2)
            }
        }()
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            _ = await self.syncNow(manual: false)
        }
    }

    /// 지금 바로 올린다. 설정 화면의 "지금 동기화"는 manual: true.
    @discardableResult
    func syncNow(context explicitContext: ModelContext? = nil, manual: Bool = false) async -> SyncResult {
        guard hasToken, PickleAPI.endpoint(serverURL, path: "/health") != nil else { return .notConfigured }
        guard let context = explicitContext ?? self.context else {
            return .failure("보관함을 열 수 없어요")
        }
        if isSyncing {
            // 이미 올리는 중이면 끝난 뒤 한 번 더 올린다.
            syncAgainAfterCurrent = true
            return .alreadyRunning
        }
        isSyncing = true
        defer { isSyncing = false }

        let payload = makePayload(context: context)
        rebuildOwnedIndex(context: context)
        do {
            _ = try await PickleAPI.sync(base: serverURL, token: token, payload: payload)
            let now = Date()
            lastSyncAt = now
            lastSyncError = nil
            UserDefaults.standard.set(now, forKey: Keys.lastSyncAt)
            if syncAgainAfterCurrent {
                syncAgainAfterCurrent = false
                scheduleSync(reason: .library, delay: .seconds(1))
            }
            return .success(now)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            lastSyncError = message
            return .failure(message)
        }
    }

    private func makePayload(context: ModelContext) -> PickleSyncPayload {
        let tracks = (try? context.fetch(FetchDescriptor<Track>())) ?? []
        let albums = (try? context.fetch(FetchDescriptor<Album>())) ?? []
        let artists = (try? context.fetch(FetchDescriptor<Artist>())) ?? []
        let playlists = (try? context.fetch(FetchDescriptor<Playlist>())) ?? []
        var eventDescriptor = FetchDescriptor<PlayEvent>(sortBy: [SortDescriptor(\PlayEvent.date, order: .reverse)])
        eventDescriptor.fetchLimit = 120
        let events = (try? context.fetch(eventDescriptor)) ?? []

        var genreCounts: [String: Int] = [:]
        var artistStats: [String: PickleSyncPayload.ArtistStat] = [:]
        var playTotal = 0
        var durationTotal = 0.0
        var favoriteCount = 0
        for track in tracks {
            for genre in Self.splitGenres(track.genre) {
                genreCounts[genre, default: 0] += 1
            }
            let artistName = track.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !artistName.isEmpty {
                var stat = artistStats[artistName] ?? PickleSyncPayload.ArtistStat(name: artistName, trackCount: 0, playCount: 0, favoriteCount: 0)
                stat.trackCount += 1
                stat.playCount += track.playCount
                stat.favoriteCount += track.isFavorite ? 1 : 0
                artistStats[artistName] = stat
            }
            playTotal += track.playCount
            durationTotal += track.duration
            if track.isFavorite { favoriteCount += 1 }
        }

        let topGenres = genreCounts
            .map { PickleSyncPayload.GenreStat(name: $0.key, count: $0.value) }
            .sorted { ($0.count, $0.name) > ($1.count, $1.name) }
            .prefix(20)
            .map { $0 }
        let topArtists = artistStats.values
            .sorted { ($0.playCount, $0.trackCount, $0.favoriteCount) > ($1.playCount, $1.trackCount, $1.favoriteCount) }
            .prefix(30)
            .map { $0 }

        let favorites = tracks
            .filter(\.isFavorite)
            .sorted { $0.addedAt > $1.addedAt }
            .prefix(500)
            .map { PickleSyncPayload.TrackInfo(title: $0.title, artist: $0.artistName, album: $0.albumTitle, genre: $0.genre) }

        let recentPlays = events.map {
            PickleSyncPayload.PlayInfo(
                title: $0.trackTitle, artist: $0.artistName, album: $0.albumTitle,
                genre: $0.genre, playedAt: $0.date, seconds: $0.seconds
            )
        }

        let recentlyAdded = tracks
            .sorted { $0.addedAt > $1.addedAt }
            .prefix(30)
            .map { PickleSyncPayload.TrackInfo(title: $0.title, artist: $0.artistName, album: $0.albumTitle, genre: $0.genre) }

        let library = tracks
            .sorted {
                ($0.artistName.libraryKey, $0.albumTitle.libraryKey, $0.discNumber, $0.trackNumber, $0.title.libraryKey)
                    < ($1.artistName.libraryKey, $1.albumTitle.libraryKey, $1.discNumber, $1.trackNumber, $1.title.libraryKey)
            }
            .prefix(3000)
            .map {
                PickleSyncPayload.LibraryTrack(
                    title: $0.title, artist: $0.artistName, album: $0.albumTitle, genre: $0.genre,
                    durationSeconds: $0.duration, isFavorite: $0.isFavorite, playCount: $0.playCount,
                    lastPlayedAt: $0.lastPlayedAt, addedAt: $0.addedAt
                )
            }

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return PickleSyncPayload(
            syncedAt: Date(),
            appVersion: version,
            device: "iOS \(UIDevice.current.systemVersion)",
            summary: .init(
                trackCount: tracks.count, albumCount: albums.count, artistCount: artists.count,
                playlistCount: playlists.count, favoriteCount: favoriteCount,
                totalDurationSeconds: durationTotal, totalPlayCount: playTotal
            ),
            topGenres: topGenres,
            topArtists: topArtists,
            favorites: favorites,
            recentPlays: recentPlays,
            recentlyAdded: recentlyAdded,
            library: library
        )
    }

    /// "Rock; Indie"처럼 여러 장르가 한 칸에 있으면 나눠서 센다.
    static func splitGenres(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == ";" || $0 == "／" || $0 == "/" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: - 추천곡 (서버 → 앱)

    /// 피클이 올린 추천곡 목록을 새로 받는다. quiet면 실패해도 조용히 넘어간다.
    func refreshRecommendations(quiet: Bool = false) async {
        guard isConfigured else { return }
        guard !isLoadingRecommendations else { return }
        isLoadingRecommendations = true
        defer { isLoadingRecommendations = false }
        if let context { rebuildOwnedIndex(context: context) }
        reconcileJobs()
        do {
            let response = try await PickleAPI.recommendations(base: serverURL, token: token)
            recommendations = response.items.filter { $0.status != "dismissed" }
            recommendationsUpdatedAt = response.updatedAt
            recommendationsError = nil
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if !quiet || recommendations.isEmpty {
                recommendationsError = message
            }
        }
    }

    /// 추천곡 상태를 서버에 알린다. 화면에는 바로 반영한다.
    func acknowledge(ids: [String], status: String) {
        guard hasToken, !ids.isEmpty else { return }
        for index in recommendations.indices where ids.contains(recommendations[index].id) {
            recommendations[index].status = status
        }
        let base = serverURL
        let token = self.token
        Task.detached {
            try? await PickleAPI.ack(base: base, token: token, ids: ids, status: status)
        }
    }

    // MARK: - 보관함 대조

    /// 이미 보관함에 있는 추천곡인지 (제목이 같고 아티스트가 맞거나 비어 있을 때)
    func isOwned(_ rec: PickleRecommendation) -> Bool {
        let title = TextMatch.normalize(rec.title)
        guard !title.isEmpty, let artists = ownedTitles[title] else { return false }
        let artist = TextMatch.normalize(rec.artist)
        if artist.isEmpty { return !artists.isEmpty }
        return artists.contains { candidate in
            candidate.isEmpty || candidate == artist || candidate.contains(artist) || artist.contains(candidate)
                || TextMatch.similarity(candidate, artist) >= 0.6
        }
    }

    private func rebuildOwnedIndex(context: ModelContext) {
        let tracks = (try? context.fetch(FetchDescriptor<Track>())) ?? []
        var index: [String: [String]] = [:]
        for track in tracks {
            let title = TextMatch.normalize(track.title)
            guard !title.isEmpty else { continue }
            index[title, default: []].append(TextMatch.normalize(track.artistName))
        }
        ownedTitles = index
    }

    /// 이 추천곡을 받으려고 넣은 다운로드 작업 (대기·진행 중일 때만)
    func activeJob(for rec: PickleRecommendation) -> DownloadJob? {
        guard let downloads else { return nil }
        if let jobID = queuedJobs[rec.id], let job = downloads.jobs.first(where: { $0.id == jobID }) {
            return job.isActive ? job : nil
        }
        let title = TextMatch.normalize(rec.title)
        return downloads.jobs.first { job in
            guard job.isActive, TextMatch.normalize(job.title) == title else { return false }
            let artist = TextMatch.normalize(rec.artist)
            return artist.isEmpty || TextMatch.similarity(TextMatch.normalize(job.artist), artist) >= 0.5
        }
    }

    /// 끝난 작업(완료·실패)을 추천곡 상태에 반영한다.
    func reconcileJobs() {
        guard let downloads, !queuedJobs.isEmpty else { return }
        var changed = false
        var completed: [String] = []
        for (recID, jobID) in Array(queuedJobs) {
            guard let job = downloads.jobs.first(where: { $0.id == jobID }) else {
                queuedJobs.removeValue(forKey: recID)
                changed = true
                continue
            }
            switch job.status {
            case .completed:
                completed.append(recID)
                queuedJobs.removeValue(forKey: recID)
                changed = true
            case .failed, .cancelled:
                queuedJobs.removeValue(forKey: recID)
                changed = true
            default:
                break
            }
        }
        if changed { saveQueuedJobs() }
        if !completed.isEmpty { acknowledge(ids: completed, status: "downloaded") }
    }

    // MARK: - 원터치 다운로드

    struct DownloadOutcome {
        enum Kind { case owned, queued, notFound, noExtension, failed }
        var kind: Kind
        var message: String
        var title: String
    }

    /// 추천곡 한 곡을 지금 쓰는 다운로드 확장에서 찾아 대기열에 넣는다.
    /// 이미 보관함에 있으면 받지 않고 표시만 한다.
    func enqueueDownload(_ rec: PickleRecommendation) async -> DownloadOutcome {
        let title = rec.title
        if let context { rebuildOwnedIndex(context: context) }
        reconcileJobs()
        if isOwned(rec) {
            if rec.status != "skipped" { acknowledge(ids: [rec.id], status: "skipped") }
            return DownloadOutcome(kind: .owned, message: "이미 보관함에 있어요 · \(title)", title: title)
        }
        guard let extensionStore, let downloads else {
            return DownloadOutcome(kind: .failed, message: "다운로드 기능을 열 수 없어요", title: title)
        }
        if let active = activeJob(for: rec) {
            queuedJobs[rec.id] = active.id
            saveQueuedJobs()
            return DownloadOutcome(kind: .queued, message: "이미 대기 중이에요 · \(title)", title: title)
        }
        let providers = extensionStore.compatibleInstallableExtensions
        guard !providers.isEmpty else {
            return DownloadOutcome(kind: .noExtension, message: "음원을 받으려면 다운로드 확장이 필요해요", title: title)
        }

        let wanted = ProviderTrack(providerID: "", trackID: "", title: rec.title, artist: rec.artist, album: rec.album)
        let queries = recommendationQueries(for: rec)
        for provider in providers {
            for query in queries {
                guard let results = try? await ExtensionSearch.search(query: query, extension: provider, store: extensionStore, limit: 15) else { continue }
                guard let candidate = bestMatch(for: wanted, in: results.tracks) else { continue }
                guard let installed = extensionStore.installedExtension(id: candidate.providerID) else { continue }
                let jobID = downloads.enqueue(track: candidate, extension: installed)
                queuedJobs[rec.id] = jobID
                saveQueuedJobs()
                acknowledge(ids: [rec.id], status: "queued")
                return DownloadOutcome(kind: .queued, message: "대기열에 넣었어요 · \(candidate.title)", title: title)
            }
        }
        let names = providers.map(\.title).joined(separator: ", ")
        return DownloadOutcome(kind: .notFound, message: "\(names)에서 곡을 찾지 못했어요 · \(title)", title: title)
    }

    struct BatchOutcome {
        var queued = 0
        var owned = 0
        var notFound = 0
        var noExtension = false

        var message: String {
            if noExtension { return "음원을 받으려면 다운로드 확장이 필요해요" }
            var parts: [String] = []
            if queued > 0 { parts.append("\(queued)곡을 대기열에 넣었어요") }
            if owned > 0 { parts.append("이미 보관함에 있는 곡 \(owned)곡") }
            if notFound > 0 { parts.append("찾지 못한 곡 \(notFound)곡") }
            return parts.isEmpty ? "받을 추천곡이 없어요" : parts.joined(separator: " · ")
        }
    }

    /// 보관함에 없고 아직 받지 않은 추천곡을 모두 받는다.
    func enqueueAll(_ items: [PickleRecommendation], progress: @escaping @MainActor (Int, Int) -> Void = { _, _ in }) async -> BatchOutcome {
        var outcome = BatchOutcome()
        if let context { rebuildOwnedIndex(context: context) }
        var targets: [PickleRecommendation] = []
        for rec in items {
            if isOwned(rec) {
                outcome.owned += 1
            } else if activeJob(for: rec) != nil {
                continue
            } else if rec.status == "downloaded" {
                continue
            } else {
                targets.append(rec)
            }
        }
        for (index, rec) in targets.enumerated() {
            if Task.isCancelled { break }
            progress(index, targets.count)
            let result = await enqueueDownload(rec)
            switch result.kind {
            case .queued: outcome.queued += 1
            case .owned: outcome.owned += 1
            case .notFound, .failed: outcome.notFound += 1
            case .noExtension:
                outcome.noExtension = true
                progress(targets.count, targets.count)
                return outcome
            }
        }
        progress(targets.count, targets.count)
        return outcome
    }

    private func recommendationQueries(for rec: PickleRecommendation) -> [String] {
        var queries: [String] = []
        let custom = rec.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { queries.append(custom) }
        let combined = [rec.title, rec.artist]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !combined.isEmpty, !queries.contains(combined) { queries.append(combined) }
        let titleOnly = rec.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !titleOnly.isEmpty, !queries.contains(titleOnly) { queries.append(titleOnly) }
        return queries
    }

    /// 검색 결과 중 제목이 확실히 같고 아티스트가 맞는 곡 하나를 고른다.
    private func bestMatch(for wanted: ProviderTrack, in tracks: [ProviderTrack]) -> ProviderTrack? {
        let wantArtist = wanted.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        var best: (track: ProviderTrack, score: Double)?
        for candidate in tracks {
            let titleScore = TextMatch.similarity(wanted.title, candidate.title)
            guard titleScore >= 0.62 else { continue }
            let artistScore = wantArtist.isEmpty ? 0.5 : TextMatch.similarity(wantArtist, candidate.artist)
            guard wantArtist.isEmpty || artistScore >= 0.3 else { continue }
            let score = titleScore * 0.65 + artistScore * 0.35
            if best == nil || score > best!.score {
                best = (candidate, score)
            }
        }
        return best?.track
    }

    // MARK: - 다운로드 작업 매핑 저장

    private static func loadQueuedJobs() -> [String: UUID] {
        guard let raw = UserDefaults.standard.dictionary(forKey: Keys.queuedJobs) as? [String: String] else { return [:] }
        var result: [String: UUID] = [:]
        for (key, value) in raw {
            if let id = UUID(uuidString: value) { result[key] = id }
        }
        return result
    }

    private func saveQueuedJobs() {
        let raw = queuedJobs.mapValues { $0.uuidString }
        UserDefaults.standard.set(raw, forKey: Keys.queuedJobs)
    }
}

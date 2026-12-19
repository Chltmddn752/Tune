import Foundation
import Observation
import SwiftData
import UIKit

@MainActor
@Observable
final class DownloadManager {
    static let shared = DownloadManager()

    var jobs: [DownloadJob] = []
    var activeJobID: UUID?
    /// 대기·진행 중인 곡 수. 탭 배지는 이것만 보게 해서, 진행률이 바뀔 때마다 앱 전체가 다시 그려지지 않게 한다.
    private(set) var activeCount = 0
    var lastMessage: String?

    @ObservationIgnored private var modelContext: ModelContext?
    @ObservationIgnored private var currentBox: ProviderClientBox?
    @ObservationIgnored private var lastSave = Date.distantPast
    /// 목록 저장은 메인 스레드 밖에서 한다(곡이 많으면 JSON 만들기가 화면을 멈추게 함).
    @ObservationIgnored private let saveQueue = DispatchQueue(label: "tune.download-jobs.save", qos: .utility)
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// 진행 중인 다운로드 하나의 활동 기록
    @ObservationIgnored private var activityID: UUID?

    private init() {
        load()
    }

    var activeJob: DownloadJob? {
        guard let activeJobID else { return nil }
        return jobs.first { $0.id == activeJobID }
    }

    var finishedJobs: [DownloadJob] {
        jobs.filter { $0.status == .completed || $0.status == .failed || $0.status == .cancelled }
    }

    func attach(context: ModelContext) {
        modelContext = context
        if jobs.contains(where: { $0.status == .running }) {
            recoverInterruptedJobs()
        }
        startNext()
    }

    // MARK: - Queue

    @discardableResult
    func enqueue(track: ProviderTrack, extension installed: InstalledExtension, quality: String? = nil,
                 playlist: DownloadPlaylistTarget? = nil) -> UUID {
        if let index = jobs.firstIndex(where: {
            $0.providerID == installed.id && $0.trackID == track.trackID && $0.isActive
        }) {
            // 이미 받는 중인 곡도 플레이리스트에는 들어가게 표시만 붙인다.
            if let playlist, jobs[index].playlistTarget == nil {
                jobs[index].playlistTarget = playlist
                saveNow()
            } else if playlist == nil {
                lastMessage = "이미 대기열에 있어요."
            }
            return jobs[index].id
        }
        let job = DownloadJob(
            id: UUID(),
            providerID: installed.id,
            providerName: installed.title,
            trackID: track.trackID,
            title: track.title,
            artist: track.artist,
            album: track.album,
            albumArtist: track.albumArtist,
            durationMs: track.durationMs,
            coverURL: track.coverURL,
            isrc: track.isrc,
            quality: quality ?? ExtensionStore.shared.defaultQuality(for: installed),
            status: .queued,
            progress: 0,
            statusText: "대기 중",
            error: nil,
            createdAt: .now,
            finishedAt: nil,
            relativePath: nil,
            preparedContext: track.preparedContext,
            tagWarning: nil,
            playlistTarget: playlist
        )
        jobs.insert(job, at: 0)
        saveNow()
        // 보관함 연결 전에 눌렀으면 대기열에만 두고, 연결되면 시작한다.
        if modelContext != nil { startNext() }
        return job.id
    }

    /// 이미 대기·진행 중인 작업에 플레이리스트 자리를 붙인다. 같은 플레이리스트면 그대로 둔다.
    func attachPlaylistTarget(_ target: DownloadPlaylistTarget, to jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard jobs[index].isActive else { return }
        if let existing = jobs[index].playlistTarget, existing.playlistID == target.playlistID { return }
        jobs[index].playlistTarget = target
        saveNow()
    }

    func cancel(_ jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard jobs[index].isActive else { return }
        if jobs[index].status == .queued {
            jobs[index].status = .cancelled
            jobs[index].statusText = "취소됨"
            jobs[index].finishedAt = .now
            saveNow()
            return
        }
        jobs[index].status = .cancelled
        jobs[index].statusText = "취소 중"
        jobs[index].error = "사용자가 취소했어요."
        currentBox?.cancel()
        saveNow()
    }

    func retry(_ jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard jobs[index].status != .running else { return }
        jobs[index].status = .queued
        jobs[index].progress = 0
        jobs[index].statusText = "대기 중"
        jobs[index].error = nil
        jobs[index].finishedAt = nil
        jobs[index].relativePath = nil
        jobs[index].tagWarning = nil
        saveNow()
        if modelContext != nil { startNext() }
    }

    func remove(_ jobID: UUID) {
        if activeJobID == jobID {
            currentBox?.cancel()
            currentBox = nil
            endBackgroundTask()
            activeJobID = nil
            failActivity("목록에서 뺐어요")
        }
        try? FileManager.default.removeItem(at: ExtensionPaths.downloads.appendingPathComponent(jobID.uuidString))
        jobs.removeAll { $0.id == jobID }
        saveNow()
        if activeJobID == nil { startNext() }
    }

    func clearFinished() {
        jobs.removeAll { !$0.isActive }
        saveNow()
    }

    func startNext() {
        guard activeJobID == nil else { return }
        // jobs는 최신순이라, 가장 먼저 넣은 곡(뒤쪽)부터 받는다.
        guard let index = jobs.lastIndex(where: { $0.status == .queued }) else { return }
        let job = jobs[index]
        jobs[index].status = .running
        jobs[index].statusText = "준비 중"
        jobs[index].progress = 0
        activeJobID = job.id
        activityID = ActivityCenter.shared.begin(
            title: "다운로드", symbol: "arrow.down.circle", total: 100, detail: job.title,
            onCancel: { [weak self] in self?.cancel(job.id) }
        )
        saveNow()
        Task { await run(job) }
    }

    // MARK: - Worker

    private func run(_ job: DownloadJob) async {
        guard let context = modelContext else {
            finish(job.id, error: "보관함을 열 수 없어요.")
            return
        }
        guard let installed = ExtensionStore.shared.installedExtension(id: job.providerID) else {
            finish(job.id, error: "확장을 찾을 수 없어요. 다시 설치해 주세요.")
            return
        }

        let staging = ExtensionPaths.staging(for: job.id)
        let output = staging.appendingPathComponent("track.flac")
        let box = ProviderClientBox()
        var movedFile: URL?
        currentBox = box
        beginBackgroundTask()

        do {
            let environment = try ExtensionStore.shared.providerEnvironment(for: installed)
            let track = ProviderTrack(
                providerID: job.providerID,
                trackID: job.trackID,
                title: job.title,
                artist: job.artist,
                album: job.album,
                albumArtist: job.albumArtist,
                durationMs: job.durationMs,
                coverURL: job.coverURL,
                isrc: job.isrc,
                preparedContext: job.preparedContext
            )
            let jobID = job.id
            let progress: @Sendable (Double) -> Void = { value in
                Task { @MainActor in
                    DownloadManager.shared.updateProgress(jobID, value: value)
                }
            }
            let logger: @Sendable (String, String) -> Void = { level, message in
                #if DEBUG
                print("[Extension \(environment.installed.id)] \(level): \(message)")
                #endif
            }

            var result = try await Self.performDownload(
                environment: environment,
                staging: staging,
                track: track,
                quality: job.quality,
                output: output,
                box: box,
                progress: progress,
                logger: logger
            )
            guard !box.isCancelled,
                  jobs.contains(where: { $0.id == job.id && $0.status != .cancelled }) else {
                finish(job.id, error: "사용자가 취소했어요.", cancelled: true)
                return
            }

            // 유튜브 뮤직처럼 WebM/Ogg 속 Opus로 오면 iOS가 못 틀어서, 음질 그대로 CAF로 옮겨 담는다.
            let downloadedPath = result.filePath
            if let remuxed = try await Task.detached(priority: .userInitiated, operation: {
                try OpusRemux.convertIfNeeded(URL(fileURLWithPath: downloadedPath))
            }).value {
                result.filePath = remuxed.path
            }

            let destination = try moveToLibrary(result, job: job)
            movedFile = destination
            // 보관함 폴더를 지켜보는 감시자가 같은 파일을 먼저 집어가지 않게 잠깐 가린다.
            LibraryImporter.suppressedPaths.insert(destination.standardizedFileURL.path)
            defer {
                LibraryImporter.suppressedPaths.remove(destination.standardizedFileURL.path)
            }

            let artwork = await artworkData(result.metadata.coverURL ?? job.coverURL)
            let tagResult = await MetadataWriter.write(
                tags(from: result.metadata, job: job, cover: artwork),
                to: destination
            )
            guard await MetadataReader.isPlayable(destination) else {
                throw ProviderError.downloadFailed("내려받은 파일을 재생할 수 없어요.")
            }
            guard !box.isCancelled, jobs.contains(where: { $0.id == job.id && $0.status != .cancelled }) else {
                if let movedFile { try? FileManager.default.removeItem(at: movedFile) }
                finish(job.id, error: "사용자가 취소했어요.", cancelled: true)
                return
            }
            let importer = LibraryImporter()
            guard let imported = await importer.importDownloaded(
                file: destination,
                metadata: result.metadata,
                artworkData: artwork,
                context: context
            ) else {
                throw ProviderError.downloadFailed("보관함에 넣지 못했어요.")
            }
            movedFile = nil

            // 플레이리스트 전체 받기로 넣은 곡이면 그 플레이리스트의 원래 자리에 넣는다.
            if let target = jobs.first(where: { $0.id == job.id })?.playlistTarget ?? job.playlistTarget {
                PlaylistDownloads.add(trackID: imported.id, target: target, context: context)
                PlaylistSync.scheduleSync(context: context)
            }

            if let index = jobs.firstIndex(where: { $0.id == job.id }) {
                jobs[index].status = .completed
                jobs[index].progress = 1
                jobs[index].statusText = "완료"
                jobs[index].relativePath = imported.relativePath
                jobs[index].finishedAt = .now
                jobs[index].error = nil
                jobs[index].tagWarning = tagResult.warning
            }
            let completedMessage = DownloadSettings.shared.isUsingFallback
                ? "\(imported.title) 다운로드 완료 · 연결 폴더를 열 수 없어 Tune 폴더에 저장했어요"
                : "\(imported.title) 다운로드 완료"
            lastMessage = completedMessage
            finishActivity(completedMessage)
            // 피클 동기화: 새로 받은 곡이 보관함에 들어오면 올린다(추천곡 상태도 여기서 완료로 바뀐다).
            PickleSyncCenter.shared.reconcileJobs()
            PickleSyncCenter.shared.scheduleSync(reason: .library)
            try? FileManager.default.removeItem(at: staging)
            finishWorker(job.id)
        } catch {
            if let movedFile { try? FileManager.default.removeItem(at: movedFile) }
            finish(job.id, error: error.localizedDescription)
        }
    }

    nonisolated static func performDownload(
        environment: ProviderEnvironment,
        staging: URL,
        track: ProviderTrack,
        quality: String,
        output: URL,
        box: ProviderClientBox,
        progress: @escaping @Sendable (Double) -> Void,
        logger: @escaping @Sendable (String, String) -> Void
    ) async throws -> ProviderDownloadResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let client = try ProviderClient(
                        environment: environment,
                        staging: staging,
                        progress: progress,
                        logger: logger
                    )
                    box.set(client)
                    let result = try client.download(track, quality: quality, output: output)
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func updateProgress(_ jobID: UUID, value: Double) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard jobs[index].status == .running else { return }
        // 0.25초마다 오는 값을 그대로 넣으면 목록을 보는 화면이 계속 다시 그려진다. 숫자가 바뀔 때만 넣는다.
        let clamped = max(0, min(1, value))
        let text = "\(Int((clamped * 100).rounded()))%"
        guard text != jobs[index].statusText else { return }
        jobs[index].progress = clamped
        jobs[index].statusText = text
        if let activityID {
            ActivityCenter.shared.update(activityID, completed: Int(jobs[index].progress * 100), total: 100,
                                         detail: "\(jobs[index].title) · \(jobs[index].statusText)")
        }
    }

    private func finish(_ jobID: UUID, error: String, cancelled: Bool = false) {
        if let index = jobs.firstIndex(where: { $0.id == jobID }) {
            if cancelled || jobs[index].status == .cancelled {
                jobs[index].status = .cancelled
                jobs[index].statusText = "취소됨"
            } else {
                jobs[index].status = .failed
                jobs[index].statusText = "실패"
            }
            jobs[index].error = error
            jobs[index].finishedAt = .now
        }
        if cancelled { finishActivity("취소했어요") } else { failActivity(error) }
        try? FileManager.default.removeItem(at: ExtensionPaths.downloads.appendingPathComponent(jobID.uuidString))
        finishWorker(jobID)
    }

    private func finishActivity(_ message: String) {
        guard let activityID else { return }
        ActivityCenter.shared.finish(activityID, message: message)
        self.activityID = nil
    }

    private func failActivity(_ message: String) {
        guard let activityID else { return }
        ActivityCenter.shared.fail(activityID, message: message)
        self.activityID = nil
    }

    private func finishWorker(_ jobID: UUID) {
        guard activeJobID == jobID else {
            // 이미 목록에서 뺐거나 다음 작업이 시작됐으면 새 작업의 상태를 건드리지 않는다.
            saveNow()
            return
        }
        endBackgroundTask()
        currentBox = nil
        activeJobID = nil
        saveNow()
        startNext()
    }

    private func moveToLibrary(_ result: ProviderDownloadResult, job: DownloadJob) throws -> URL {
        let source = URL(fileURLWithPath: result.filePath)
        guard FileManager.default.fileExists(atPath: source.path) else { throw ProviderError.outputMissing }

        let fileExtension = source.pathExtension.isEmpty ? "m4a" : source.pathExtension.lowercased()
        let artist = result.metadata.artist.isEmpty ? job.artist : result.metadata.artist
        let title = result.metadata.title.isEmpty ? job.title : result.metadata.title
        let album = result.metadata.album.isEmpty ? job.album : result.metadata.album
        // 설정한 저장 위치·폴더 구조·파일 이름 규칙으로 최종 자리를 정한다.
        // 확장은 스테이징 폴더까지만 쓰고, 사용자 폴더로 옮기는 건 앱이 한다.
        let destination = DownloadSettings.shared.destination(for: DownloadSettings.Placement(
            artist: artist,
            album: album,
            title: title,
            trackNumber: result.metadata.trackNumber,
            fileExtension: fileExtension
        ))
        try FileManager.default.moveItem(at: source, to: destination)
        return destination
    }

    private func tags(from metadata: DownloadedMetadata, job: DownloadJob, cover: Data?) -> MetadataWriter.Tags {
        var tags = MetadataWriter.Tags()
        tags.title = metadata.title.isEmpty ? job.title : metadata.title
        tags.artist = metadata.artist.isEmpty ? job.artist : metadata.artist
        tags.album = metadata.album.isEmpty ? job.album : metadata.album
        tags.albumArtist = metadata.albumArtist.isEmpty
            ? (tags.artist.isEmpty ? job.albumArtist : tags.artist)
            : metadata.albumArtist
        tags.trackNumber = metadata.trackNumber
        tags.trackTotal = nil
        tags.discNumber = metadata.discNumber
        tags.discTotal = nil
        tags.year = metadata.year
        tags.genre = metadata.genre ?? ""
        tags.isrc = metadata.isrc ?? job.isrc ?? ""
        tags.cover = cover
        return tags
    }

    private func artworkData(_ urlString: String?) async -> Data? {
        guard let urlString, let url = URL(string: urlString) else { return nil }
        // 유튜브 영상 썸네일이면 큰 것부터 받아 검은 띠를 떼고 정사각형으로 자른다.
        let isYouTubeThumbnail = YouTubeArtwork.videoID(in: url) != nil
        for candidate in YouTubeArtwork.candidates(for: url) {
            guard let data = await imageData(candidate) else { continue }
            guard isYouTubeThumbnail else { return data }
            let square = await Task.detached(priority: .utility) { YouTubeArtwork.squareCover(from: data) }.value
            return square ?? data
        }
        return nil
    }

    private func imageData(_ url: URL) async -> Data? {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Tune/\(ExtensionStore.appVersion) (iOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count < 8 * 1024 * 1024 else { return nil }
        return data
    }

    static func safeFilename(_ value: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.newlines).union(.controlCharacters)
        var result = value.components(separatedBy: invalid).joined(separator: " ")
        result = result.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        result = result.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if result.isEmpty { result = "다운로드" }
        if result.count > 120 { result = String(result.prefix(120)).trimmingCharacters(in: .whitespaces) }
        return result
    }

    // MARK: - Persistence

    private static var jobsURL: URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tune", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent("download-jobs.json")
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.jobsURL),
              let decoded = try? JSONDecoder().decode([DownloadJob].self, from: data) else {
            jobs = []
            return
        }
        jobs = decoded
        recoverInterruptedJobs()
        refreshActiveCount()
    }

    private func recoverInterruptedJobs() {
        var changed = false
        for index in jobs.indices where jobs[index].status == .running {
            jobs[index].status = .failed
            jobs[index].statusText = "중단됨"
            jobs[index].error = "앱이 다시 시작되어 멈췄어요. 다시 시도해 주세요."
            jobs[index].progress = 0
            jobs[index].finishedAt = .now
            changed = true
        }
        if activeJobID != nil { activeJobID = nil }
        if changed { saveNow() }
        currentBox = nil
    }

    private func saveNow() {
        refreshActiveCount()
        let snapshot = jobs
        let url = Self.jobsURL
        lastSave = Date()
        saveQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    private func refreshActiveCount() {
        let count = jobs.reduce(0) { $0 + ($1.isActive ? 1 : 0) }
        if count != activeCount { activeCount = count }
    }

    // MARK: - Background task

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "TuneDownload") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask() }
        }
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
        UIApplication.shared.isIdleTimerDisabled = false
    }
}

final class ProviderClientBox: @unchecked Sendable {
    private let lock = NSLock()
    private var client: ProviderClient?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func set(_ client: ProviderClient) {
        lock.lock()
        self.client = client
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { client.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = client
        lock.unlock()
        current?.cancel()
    }
}

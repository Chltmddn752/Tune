import SwiftUI

/// 홈 화면의 '피클 추천' 줄.
/// 피클이 서버에 올린 추천곡과 추천 이유를 보여 주고, '받기'·'모두 받기'로 다운로드 대기열에 넣는다.
struct PickleRecommendationsSection: View {
    @Environment(PickleSyncCenter.self) private var pickle
    @Environment(DownloadCoordinator.self) private var coordinator
    @Environment(ToastCenter.self) private var toasts
    @Environment(Router.self) private var router
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var isDownloadingAll = false
    @State private var batchProgress: (done: Int, total: Int)?
    @State private var isRefreshing = false

    var body: some View {
        let padding = Spacing.screen(sizeClass)
        VStack(alignment: .leading, spacing: 10) {
            header(padding: padding)

            if !pickle.recommendations.isEmpty {
                // 받은 곡이 어떤 플레이리스트로 묶이는지 미리 알려 준다(확장 플레이리스트 받기 안내와 같은 자리).
                Text("받은 곡과 이미 보관함에 있는 곡은 '\(pickle.recommendationPlaylistName)' 플레이리스트로 묶여요.")
                    .font(.m3BodySmall)
                    .foregroundStyle(Color.m3OnSurfaceVariant)
                    .padding(.horizontal, padding + 6)
            }

            if pickle.recommendations.isEmpty {
                emptyCard(padding: padding)
            } else {
                VStack(spacing: 10) {
                    ForEach(pickle.recommendations) { rec in
                        PickleRecommendationRow(rec: rec, isBatchRunning: isDownloadingAll)
                    }
                }
                .padding(.horizontal, padding)
            }

            if let message = footerText {
                Text(message)
                    .font(.m3BodySmall)
                    .foregroundStyle(Color.m3OnSurfaceVariant)
                    .padding(.horizontal, padding + 6)
            }
        }
        .task {
            if pickle.recommendations.isEmpty {
                await pickle.refreshRecommendations(quiet: true)
            }
        }
    }

    private var footerText: String? {
        if let batchProgress {
            return "받는 곡을 찾는 중… \(batchProgress.done)/\(batchProgress.total)"
        }
        if let error = pickle.recommendationsError, !pickle.recommendations.isEmpty {
            return "새 추천을 불러오지 못했어요: \(error)"
        }
        return nil
    }

    private func header(padding: CGFloat) -> some View {
        HStack(alignment: .center, spacing: Spacing.s) {
            Text("피클 추천")
                .font(.m3(24, .semibold))
                .foregroundStyle(Color.m3OnSurface)
                .lineLimit(1)
            Spacer(minLength: Spacing.s)

            Button {
                refresh()
            } label: {
                if isRefreshing || pickle.isLoadingRecommendations {
                    ProgressView()
                        .frame(width: 32, height: 32)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.m3OnSurfaceVariant)
                        .frame(width: 32, height: 32)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("피클 추천 새로 고침")

            if !downloadable.isEmpty {
                Button {
                    downloadAll()
                } label: {
                    Text(isDownloadingAll ? "찾는 중…" : "모두 받기")
                        .font(.m3LabelMedium.weight(.semibold))
                        .foregroundStyle(Color.m3OnPrimary)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(Color.m3Primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isDownloadingAll)
            }
        }
        .padding(.horizontal, padding)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    /// 목록에 보이는 것 중 아직 받지 않았고 보관함에도 없는 추천곡
    private var downloadable: [PickleRecommendation] {
        pickle.recommendations.filter { rec in
            !pickle.isOwned(rec) && pickle.activeJob(for: rec) == nil && rec.status != "downloaded"
        }
    }

    @ViewBuilder
    private func emptyCard(padding: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if pickle.isLoadingRecommendations {
                HStack(spacing: Spacing.s) {
                    ProgressView()
                    Text("피클이 추천한 곡을 불러오는 중…")
                        .font(.m3BodyMedium)
                        .foregroundStyle(Color.m3OnSurfaceVariant)
                }
            } else if let error = pickle.recommendationsError {
                VStack(alignment: .leading, spacing: 8) {
                    Text("추천곡을 불러오지 못했어요")
                        .font(.m3BodyLarge.weight(.semibold))
                        .foregroundStyle(Color.m3OnSurface)
                    Text(error)
                        .font(.m3BodySmall)
                        .foregroundStyle(Color.m3OnSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("다시 시도") { refresh() }
                        .font(.m3LabelLarge.weight(.bold))
                        .foregroundStyle(Color.m3Primary)
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("아직 추천곡이 없어요")
                        .font(.m3BodyLarge.weight(.semibold))
                        .foregroundStyle(Color.m3OnSurface)
                    Text("피클이 취향을 보고 골라 올린 곡이 여기에 나와요.")
                        .font(.m3BodySmall)
                        .foregroundStyle(Color.m3OnSurfaceVariant)
                }
            }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .m3Card(.m3SurfaceContainerHigh, radius: 24)
        .padding(.horizontal, padding)
    }

    private func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        Task { @MainActor in
            await pickle.refreshRecommendations()
            isRefreshing = false
            if let error = pickle.recommendationsError {
                toasts.show("추천곡을 불러오지 못했어요 · \(error)", symbol: "exclamationmark.triangle")
            }
        }
    }

    private func downloadAll() {
        guard !isDownloadingAll else { return }
        let items = downloadable
        guard !items.isEmpty else { return }
        isDownloadingAll = true
        batchProgress = (0, items.count)
        Task { @MainActor in
            let outcome = await pickle.enqueueAll(items) { done, total in
                batchProgress = (done, total)
            }
            isDownloadingAll = false
            batchProgress = nil
            if outcome.noExtension {
                toasts.show(outcome.message, symbol: "exclamationmark.circle", actionTitle: "설치") {
                    coordinator.showSetupSheet = true
                }
            } else if let playlistID = outcome.playlistID, outcome.queued > 0 || outcome.playlistAdded > 0 {
                // 받은 곡과 이미 있던 곡은 '피클 추천' 플레이리스트 하나로 묶인다.
                toasts.show(outcome.playlistMessage, symbol: "music.note.list", actionTitle: "열기") {
                    router.open(.playlist(playlistID))
                }
            } else {
                toasts.show(outcome.message, symbol: outcome.queued > 0 ? "arrow.down.circle.fill" : "info.circle")
            }
        }
    }
}

/// 추천곡 한 줄: 제목·아티스트·추천 이유 + 받기 버튼(또는 보관함/받는 중 표시)
private struct PickleRecommendationRow: View {
    let rec: PickleRecommendation
    var isBatchRunning = false

    @Environment(PickleSyncCenter.self) private var pickle
    @Environment(DownloadCoordinator.self) private var coordinator
    @Environment(ToastCenter.self) private var toasts
    @Environment(Router.self) private var router
    @State private var isBusy = false

    var body: some View {
        let owned = pickle.isOwned(rec)
        let job = pickle.activeJob(for: rec)

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(rec.title)
                        .font(.m3BodyLarge.weight(.semibold))
                        .foregroundStyle(Color.m3OnSurface)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.m3BodySmall)
                        .foregroundStyle(Color.m3OnSurfaceVariant)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                trailing(owned: owned, job: job)
            }

            if !rec.reason.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.caption)
                        .foregroundStyle(Color.m3Primary)
                        .padding(.top, 2)
                    Text(rec.reason)
                        .font(.m3BodySmall)
                        .foregroundStyle(Color.m3OnSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let job, job.isActive {
                VStack(alignment: .leading, spacing: 4) {
                    M3LinearProgress(progress: job.progress)
                    Text("\(job.providerName) · \(job.statusText)")
                        .font(.caption)
                        .foregroundStyle(Color.m3OnSurfaceVariant)
                        .lineLimit(1)
                }
            }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .m3Card(.m3SurfaceContainerHigh, radius: 24)
    }

    private var subtitle: String {
        [rec.displayArtist, rec.album]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    @ViewBuilder
    private func trailing(owned: Bool, job: DownloadJob?) -> some View {
        if owned {
            Label("보관함", systemImage: "checkmark.circle.fill")
                .font(.m3LabelMedium.weight(.semibold))
                .foregroundStyle(Color.m3OnSurfaceVariant)
                .lineLimit(1)
        } else if let job, job.isActive {
            Text("\(Int((job.progress * 100).rounded()))%")
                .font(.m3LabelLarge.monospacedDigit())
                .foregroundStyle(Color.m3Primary)
        } else if rec.status == "downloaded" {
            Label("받았어요", systemImage: "checkmark.circle.fill")
                .font(.m3LabelMedium.weight(.semibold))
                .foregroundStyle(Color.m3OnSurfaceVariant)
                .lineLimit(1)
        } else if isBusy {
            ProgressView()
                .frame(width: 64, height: 36)
        } else {
            Button {
                download()
            } label: {
                Text("받기")
                    .font(.m3LabelLarge.weight(.bold))
                    .foregroundStyle(Color.m3OnPrimary)
                    .padding(.horizontal, 18)
                    .frame(height: 36)
                    .background(Color.m3Primary, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isBatchRunning)
            .opacity(isBatchRunning ? 0.5 : 1)
            .accessibilityLabel("\(rec.title) 받기")
        }
    }

    private func download() {
        guard !isBusy else { return }
        isBusy = true
        Task { @MainActor in
            let outcome = await pickle.enqueueDownload(rec)
            isBusy = false
            switch outcome.kind {
            case .queued:
                if let playlistID = outcome.playlistID {
                    // 한 곡만 받아도 같은 '피클 추천' 플레이리스트에 들어간다.
                    toasts.show("\(outcome.message) · '\(pickle.recommendationPlaylistName)'에 담아요",
                                symbol: "arrow.down.circle.fill", actionTitle: "열기") {
                        router.open(.playlist(playlistID))
                    }
                } else {
                    toasts.show(outcome.message, symbol: "arrow.down.circle.fill")
                }
            case .owned:
                toasts.show(outcome.message, symbol: "checkmark.circle")
            case .noExtension:
                toasts.show(outcome.message, symbol: "exclamationmark.circle", actionTitle: "설치") {
                    coordinator.showSetupSheet = true
                }
            case .notFound, .failed:
                toasts.show(outcome.message, symbol: "exclamationmark.circle")
            }
        }
    }
}

import SwiftData
import SwiftUI

/// 설정 > 피클 동기화 화면의 내용.
/// - 동기화 주소(Cloudflare Worker URL)와 토큰을 입력한다. 토큰은 키체인에만 저장되고 코드에는 없다.
/// - "지금 동기화"로 보관함·좋아요·최근 재생을 바로 올리고, 마지막으로 올린 시각을 보여 준다.
struct PickleSyncSection: View {
    @Environment(PickleSyncCenter.self) private var pickle
    @Environment(ExtensionStore.self) private var extensionStore
    @Environment(\.modelContext) private var modelContext
    @Environment(ToastCenter.self) private var toasts

    @State private var tokenDraft = ""
    @State private var isRefreshingRecommendations = false

    var body: some View {
        @Bindable var pickle = pickle

        M3SectionTitle(title: "피클 동기화")
        M3Group {
            VStack(alignment: .leading, spacing: 10) {
                M3Row("동기화 주소",
                      subtitle: "Cloudflare Worker 주소 (https://…workers.dev)",
                      systemImage: "link")
                TextField("https://tune-sync.….workers.dev", text: $pickle.serverURL)
                    .font(.m3BodyLarge)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 14)
                    .frame(height: 48)
                    .background(Color.m3SurfaceContainerHighest, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .submitLabel(.done)
                    .onSubmit { pickle.serverURL = pickle.normalizedServerURL }
            }

            VStack(alignment: .leading, spacing: 10) {
                M3Row("동기화 토큰",
                      subtitle: pickle.hasToken ? "저장됨 · 바꾸려면 새 토큰을 입력하세요" : "금고의 TUNE_SYNC_TOKEN 값을 붙여넣으세요",
                      systemImage: pickle.hasToken ? "key.fill" : "key")
                SecureField(pickle.hasToken ? "새 토큰 (비워 두면 그대로)" : "토큰", text: $tokenDraft)
                    .font(.m3BodyLarge)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 14)
                    .frame(height: 48)
                    .background(Color.m3SurfaceContainerHighest, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .submitLabel(.done)
                    .onSubmit { saveToken() }
                HStack(spacing: Spacing.l) {
                    Button("토큰 저장") { saveToken() }
                        .font(.m3LabelLarge.weight(.bold))
                        .foregroundStyle(tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                         ? Color.m3OnSurfaceVariant.opacity(0.5) : Color.m3Primary)
                        .disabled(tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if pickle.hasToken {
                        Button("토큰 지우기", role: .destructive) {
                            pickle.clearToken()
                            tokenDraft = ""
                            toasts.show("동기화 토큰을 지웠어요", symbol: "key.slash")
                        }
                        .font(.m3LabelLarge.weight(.semibold))
                        .foregroundStyle(Color.m3Error)
                    }
                }
            }

            Toggle(isOn: $pickle.autoSyncEnabled) {
                M3Row("자동 동기화",
                      subtitle: "곡 추가·삭제, 좋아요, 재생, 앱을 다시 열 때 조용히 올려요",
                      systemImage: "arrow.triangle.2.circlepath")
            }
            .toggleStyle(M3ToggleStyle())

            Button {
                runManualSync()
            } label: {
                M3Row(title: "지금 동기화",
                      subtitle: pickle.lastSyncError.map { "마지막 시도 실패: \($0)" }
                        ?? "보관함·좋아요·최근 재생을 서버로 올려요",
                      systemImage: "icloud.and.arrow.up") {
                    if pickle.isSyncing {
                        ProgressView()
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Color.m3OnSurfaceVariant.opacity(0.6))
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(pickle.isSyncing)

            valueRow("연결 상태", value: pickle.isConfigured ? "연결됨" : "주소와 토큰을 넣어 주세요", systemImage: "dot.radiowaves.left.and.right")
            valueRow("마지막 동기화", value: lastSyncLabel, systemImage: "clock.arrow.circlepath")
        }
        M3Footnote(text: "동기화 주소와 토큰은 이 기기에만 저장돼요(토큰은 키체인). 토큰은 서버 Worker의 SYNC_TOKEN 시크릿과 같은 값이어야 해요. 자동 동기화는 실패해도 화면에 알리지 않고 조용히 다시 시도해요.")

        M3SectionTitle(title: "피클 추천")
        M3Group {
            downloadExtensionPicker
            valueRow("받은 추천곡", value: "\(pickle.recommendations.count)곡", systemImage: "sparkles")
            Button {
                refreshRecommendations()
            } label: {
                M3Row(title: "추천곡 새로 불러오기",
                      subtitle: pickle.recommendationsError.map { "불러오지 못했어요: \($0)" }
                        ?? "피클이 올린 추천곡을 홈 화면 '피클 추천'에 채워요",
                      systemImage: "arrow.triangle.2.circlepath") {
                    if isRefreshingRecommendations || pickle.isLoadingRecommendations {
                        ProgressView()
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Color.m3OnSurfaceVariant.opacity(0.6))
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(!pickle.isConfigured || isRefreshingRecommendations || pickle.isLoadingRecommendations)
        }
        M3Footnote(text: "추천곡은 홈 화면의 '피클 추천'에서 받기·모두 받기로 바로 다운로드 대기열에 넣을 수 있어요. 이미 보관함에 있는 곡은 받지 않고 표시만 해요. 받을 때는 고른 다운로드 확장(기본: 유튜브 뮤직)을 먼저 쓰고, 거기서 찾지 못한 곡만 다른 확장으로 넘어가요.")
    }

    // MARK: 다운로드 확장

    private var downloadProviders: [InstalledExtension] {
        extensionStore.compatibleInstallableExtensions
    }

    /// 저장해 둔 확장이 지금은 쓸 수 없으면 '자동'으로 보여 준다(저장값 자체는 지우지 않는다).
    private var downloadExtensionSelection: Binding<String> {
        Binding(
            get: { pickle.preferredDownloadProvider(in: downloadProviders)?.id ?? "" },
            set: { pickle.preferredDownloadExtensionID = $0 }
        )
    }

    private var downloadExtensionTitle: String {
        pickle.preferredDownloadProvider(in: downloadProviders)?.title ?? "자동 (유튜브 우선)"
    }

    private var downloadExtensionSubtitle: String {
        if let provider = pickle.preferredDownloadProvider(in: downloadProviders) {
            return "\(provider.title)에서 먼저 찾고, 없을 때만 다른 확장을 써요"
        }
        if !pickle.preferredDownloadExtensionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "고른 확장이 지금은 설치돼 있지 않아 자동(유튜브 우선)으로 찾아요"
        }
        if downloadProviders.isEmpty {
            return "설치된 다운로드 확장이 없어요 · 확장을 설치하면 여기서 고를 수 있어요"
        }
        return "유튜브 뮤직 확장에서 먼저 찾고, 없을 때만 다른 다운로드 확장을 써요"
    }

    /// 추천곡을 받을 때 먼저 쓸 다운로드 확장 선택 메뉴 (자동 = 유튜브 우선 / 설치된 다운로드 확장)
    private var downloadExtensionPicker: some View {
        Picker(selection: downloadExtensionSelection) {
            Text("자동 (유튜브 우선)").tag("")
            ForEach(downloadProviders) { provider in
                Text(provider.title).tag(provider.id)
            }
        } label: {
            M3Row(title: "추천 다운로드 확장",
                  subtitle: downloadExtensionSubtitle,
                  systemImage: "puzzlepiece.extension") {
                HStack(spacing: 4) {
                    Text(downloadExtensionTitle)
                        .font(.m3BodyMedium.weight(.semibold))
                        .foregroundStyle(Color.m3Primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.m3OnSurfaceVariant.opacity(0.6))
                }
            }
        }
        .pickerStyle(.menu)
        .accessibilityLabel("추천 다운로드 확장")
    }

    private var lastSyncLabel: String {
        guard let date = pickle.lastSyncAt else { return "아직 없음" }
        return date.formatted(date: .abbreviated, time: .standard)
    }

    private func valueRow(_ title: String, value: String, systemImage: String? = nil) -> some View {
        M3Row(title: title, systemImage: systemImage) {
            Text(value)
                .font(.m3BodyMedium)
                .foregroundStyle(Color.m3OnSurfaceVariant)
                .multilineTextAlignment(.trailing)
        }
    }

    private func saveToken() {
        let value = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        pickle.saveToken(value)
        tokenDraft = ""
        toasts.show("동기화 토큰을 저장했어요", symbol: "key.fill")
    }

    private func runManualSync() {
        pickle.serverURL = pickle.normalizedServerURL
        guard pickle.isConfigured else {
            toasts.show("동기화 주소와 토큰을 먼저 넣어 주세요", symbol: "exclamationmark.circle")
            return
        }
        Task { @MainActor in
            let result = await pickle.syncNow(context: modelContext, manual: true)
            switch result {
            case .success:
                toasts.show("피클 서버에 동기화했어요", symbol: "checkmark.icloud.fill")
            case .failure(let message):
                toasts.show("동기화하지 못했어요 · \(message)", symbol: "exclamationmark.triangle")
            case .notConfigured:
                toasts.show("동기화 주소와 토큰을 먼저 넣어 주세요", symbol: "exclamationmark.circle")
            case .alreadyRunning:
                toasts.show("지금 동기화하는 중이에요", symbol: "clock")
            }
        }
    }

    private func refreshRecommendations() {
        guard pickle.isConfigured else {
            toasts.show("동기화 주소와 토큰을 먼저 넣어 주세요", symbol: "exclamationmark.circle")
            return
        }
        isRefreshingRecommendations = true
        Task { @MainActor in
            await pickle.refreshRecommendations()
            isRefreshingRecommendations = false
            if let error = pickle.recommendationsError {
                toasts.show("추천곡을 불러오지 못했어요 · \(error)", symbol: "exclamationmark.triangle")
            } else {
                toasts.show(pickle.recommendations.isEmpty
                            ? "아직 피클이 올린 추천곡이 없어요"
                            : "추천곡 \(pickle.recommendations.count)곡을 불러왔어요",
                            symbol: "sparkles")
            }
        }
    }
}

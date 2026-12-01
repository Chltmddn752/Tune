import SwiftUI

/// 설정 › 다운로드의 "바로 재생" 묶음. 캐시 용량이 바뀔 때 설정 화면 전체가 다시 그려지지 않게 따로 둔다.
struct StreamSettingsSection: View {
    @AppStorage(StreamCache.tapActionKey) private var tapAction = StreamCache.TapAction.play.rawValue
    @AppStorage(StreamCache.qualityKey) private var quality = StreamCache.QualityMode.fast.rawValue
    @AppStorage(StreamCache.limitKey) private var limitMB = 1000
    private var cache: StreamCache { StreamCache.shared }

    var body: some View {
        M3SectionTitle(title: "바로 재생")
        M3Group {
            VStack(alignment: .leading, spacing: 12) {
                M3Row("검색 결과 곡을 누르면", systemImage: "hand.tap")
                chips(StreamCache.TapAction.allCases.map { ($0.rawValue, $0.title) }, selection: $tapAction)
            }
            VStack(alignment: .leading, spacing: 12) {
                M3Row("바로 재생 음질", subtitle: "빠르게는 확장이 주는 손실 압축 음질로 받아 기다림이 짧아요",
                      systemImage: "waveform")
                chips(StreamCache.QualityMode.allCases.map { ($0.rawValue, $0.title) }, selection: $quality)
            }
            VStack(alignment: .leading, spacing: 12) {
                M3Row("임시 저장 공간", subtitle: "지금 \(format(cache.totalBytes)) · \(cache.entries.count)곡",
                      systemImage: "internaldrive")
                chips(StreamCache.limitChoices.map { (String($0), $0 >= 1000 ? "\($0 / 1000)GB" : "\($0)MB") },
                      selection: Binding(get: { String(limitMB) }, set: { limitMB = Int($0) ?? 1000 }))
            }
            Button(role: .destructive) {
                cache.clear()
            } label: {
                M3Row("임시 저장한 곡 지우기", systemImage: "trash")
            }
            .buttonStyle(.plain)
            .disabled(cache.entries.isEmpty)
        }
        .onChange(of: limitMB) { _, _ in cache.evictIfNeeded() }
        M3Footnote(text: "바로 재생한 곡은 보관함에 넣지 않고 앱 캐시에만 둬요. 용량을 넘으면 오래 안 들은 곡부터 지워요. 마음에 들면 재생 화면의 … 메뉴에서 보관함에 저장할 수 있어요.")
    }

    private func chips(_ items: [(String, String)], selection: Binding<String>) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(items, id: \.0) { item in
                    M3FilterChip(title: item.1, isSelected: selection.wrappedValue == item.0) {
                        selection.wrappedValue = item.0
                    }
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

import Foundation
import SwiftData

/// 피클 추천곡을 Tune 플레이리스트 하나로 묶는다.
/// 확장 플레이리스트 통째로 받기(`PlaylistDownloads`)와 같은 방식으로,
/// 이미 보관함에 있는 곡은 바로 담고, 새로 받는 곡은 다운로드가 끝났을 때 그 자리에 들어간다.
@MainActor
enum PicklePlaylist {
    /// 서버 note가 비어 있을 때 쓰는 이름
    static let defaultName = "피클 추천"
    /// 이 기능이 만든 플레이리스트라는 표시 (Playlist.detail)
    static let detail = "피클 추천"
    /// 플레이리스트 이름으로 쓰기엔 긴 note는 앞부분만 쓴다.
    static let maxNameLength = 40

    /// 서버가 준 note로 플레이리스트 이름을 정한다.
    /// - 비어 있으면 "피클 추천"
    /// - 줄바꿈·연속 공백은 한 칸으로 줄인다
    /// - 너무 길면 " (" 같은 꼬리 설명 앞까지 자르고, 그래도 길면 앞부분 + "…"
    static func name(note: String?) -> String {
        let collapsed = (note ?? "")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return defaultName }
        if collapsed.count <= maxNameLength { return collapsed }

        var head = collapsed
        for separator in [" (", "(", " — ", " – ", " - ", " · "] {
            guard let range = head.range(of: separator) else { continue }
            let part = String(head[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            if part.count >= 4 {
                head = part
                break
            }
        }
        if head.count <= maxNameLength { return head }
        let prefix = String(head.prefix(maxNameLength)).trimmingCharacters(in: .whitespaces)
        return prefix + "…"
    }

    /// 같은 이름의 피클 추천 플레이리스트가 있으면 그대로 쓰고(빠진 곡은 나중에 채운다),
    /// 없으면 새로 만든다.
    static func prepare(note: String?, context: ModelContext) -> Playlist {
        let wanted = name(note: note)
        let playlists = (try? context.fetch(FetchDescriptor<Playlist>())) ?? []
        if let existing = playlists.first(where: { $0.name == wanted && $0.detail == detail })
            ?? playlists.first(where: { $0.name == wanted && $0.detail.isEmpty }) {
            if existing.detail.isEmpty {
                existing.detail = detail
                try? context.save()
            }
            return existing
        }
        let playlist = Playlist(name: wanted, detail: detail)
        context.insert(playlist)
        try? context.save()
        return playlist
    }

    /// 플레이리스트 끝에 새로 넣을 때 쓸 순서 번호
    static func nextOrder(in playlist: Playlist) -> Int {
        (playlist.entries.map(\.order).max() ?? -1) + 1
    }
}

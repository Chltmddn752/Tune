import Foundation

// MARK: - 앱 → 서버 (POST /api/sync) 로 올리는 취향 스냅샷

/// Tune 보관함의 요약·좋아요·최근 재생·상위 장르/아티스트를 한 번에 올리는 JSON.
/// 서버(Cloudflare Worker `tune-sync`)의 `POST /api/sync`가 이 모양을 그대로 저장한다.
struct PickleSyncPayload: Encodable, Sendable {
    struct Summary: Encodable, Sendable {
        var trackCount: Int
        var albumCount: Int
        var artistCount: Int
        var playlistCount: Int
        var favoriteCount: Int
        var totalDurationSeconds: Double
        var totalPlayCount: Int
    }

    struct GenreStat: Encodable, Sendable {
        var name: String
        var count: Int
    }

    struct ArtistStat: Encodable, Sendable {
        var name: String
        var trackCount: Int
        var playCount: Int
        var favoriteCount: Int
    }

    struct TrackInfo: Encodable, Sendable {
        var title: String
        var artist: String
        var album: String
        var genre: String
    }

    struct PlayInfo: Encodable, Sendable {
        var title: String
        var artist: String
        var album: String
        var genre: String
        var playedAt: Date
        var seconds: Double
    }

    struct LibraryTrack: Encodable, Sendable {
        var title: String
        var artist: String
        var album: String
        var genre: String
        var durationSeconds: Double
        var isFavorite: Bool
        var playCount: Int
        var lastPlayedAt: Date?
        var addedAt: Date
    }

    var schema = 1
    var syncedAt: Date
    var appVersion: String
    var device: String
    var summary: Summary
    var topGenres: [GenreStat]
    var topArtists: [ArtistStat]
    var favorites: [TrackInfo]
    var recentPlays: [PlayInfo]
    var recentlyAdded: [TrackInfo]
    var library: [LibraryTrack]
}

// MARK: - 서버 → 앱

/// 피클이 올린 추천곡 한 곡 (`GET /api/recommendations`의 items)
struct PickleRecommendation: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var artist: String
    var album: String
    var reason: String
    var query: String
    var status: String
    var statusAt: String?
    var addedAt: String?
    var updatedAt: String?

    init(
        id: String,
        title: String,
        artist: String = "",
        album: String = "",
        reason: String = "",
        query: String = "",
        status: String = "new",
        statusAt: String? = nil,
        addedAt: String? = nil,
        updatedAt: String? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.reason = reason
        self.query = query
        self.status = status
        self.statusAt = statusAt
        self.addedAt = addedAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        artist = try container.decodeIfPresent(String.self, forKey: .artist) ?? ""
        album = try container.decodeIfPresent(String.self, forKey: .album) ?? ""
        reason = try container.decodeIfPresent(String.self, forKey: .reason) ?? ""
        query = try container.decodeIfPresent(String.self, forKey: .query) ?? ""
        status = try container.decodeIfPresent(String.self, forKey: .status) ?? "new"
        statusAt = try container.decodeIfPresent(String.self, forKey: .statusAt)
        addedAt = try container.decodeIfPresent(String.self, forKey: .addedAt)
        updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt)
    }

    var displayArtist: String { artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "아티스트 미상" : artist }
}

struct PickleRecommendationsResponse: Decodable, Sendable {
    var ok: Bool?
    var updatedAt: String?
    /// 피클이 추천 묶음과 함께 남긴 메모. '피클 추천' 플레이리스트 이름으로 쓴다.
    var note: String?
    var count: Int?
    var pendingCount: Int?
    var items: [PickleRecommendation]
}

struct PickleSyncResponse: Decodable, Sendable {
    var ok: Bool?
    var updatedAt: String?
    var syncCount: Int?
}

struct PickleAckResponse: Decodable, Sendable {
    var ok: Bool?
    var updated: Int?
    var status: String?
}

struct PickleErrorResponse: Decodable, Sendable {
    var ok: Bool?
    var error: String?
    var message: String?
}

/// 피클 동기화가 오가는 서버 오류
enum PickleAPIError: LocalizedError {
    case invalidURL
    case http(status: Int, code: String?, message: String?)
    case transport(String)
    case decoding

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "동기화 주소가 올바르지 않아요 (https://로 시작하는 주소)"
        case .http(let status, let code, let message):
            if status == 401 {
                return "토큰이 올바르지 않아요"
            }
            if status == 503, code == "server_not_configured" {
                return "서버에 동기화 토큰이 설정되지 않았어요"
            }
            if let message, !message.isEmpty { return message }
            if let code, !code.isEmpty { return "서버 오류 (\(code))" }
            return "서버가 \(status)을(를) 돌려줬어요"
        case .transport(let message):
            return "서버에 닿지 못했어요: \(message)"
        case .decoding:
            return "서버 응답을 읽지 못했어요"
        }
    }
}

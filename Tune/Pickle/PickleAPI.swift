import Foundation

/// 피클 동기화 서버(Cloudflare Worker `tune-sync`)와 이야기하는 HTTP 클라이언트.
/// 모든 요청은 `Authorization: Bearer <동기화 토큰>`으로 보호된다.
enum PickleAPI {
    /// "tune-sync.example.workers.dev/" 같은 입력을 "https://tune-sync.example.workers.dev"로 다듬는다.
    static func normalizeBase(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        guard !value.isEmpty else { return "" }
        if !value.lowercased().hasPrefix("http://") && !value.lowercased().hasPrefix("https://") {
            value = "https://" + value
        }
        if value.lowercased().hasSuffix("/api") { value.removeLast(4) }
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    static func endpoint(_ base: String, path: String) -> URL? {
        let normalized = normalizeBase(base)
        guard !normalized.isEmpty, let url = URL(string: normalized + path), url.host != nil else { return nil }
        return url
    }

    // MARK: 요청

    /// 보관함 요약·좋아요·최근 재생 등을 올린다.
    static func sync(base: String, token: String, payload: PickleSyncPayload) async throws -> PickleSyncResponse {
        var request = try makeRequest(base: base, token: token, path: "/api/sync", method: "POST")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        request.httpBody = try encoder.encode(payload)
        let data = try await perform(request)
        return try decode(PickleSyncResponse.self, from: data)
    }

    /// 피클이 올린 추천곡 목록을 받아 온다.
    static func recommendations(base: String, token: String) async throws -> PickleRecommendationsResponse {
        let request = try makeRequest(base: base, token: token, path: "/api/recommendations", method: "GET")
        let data = try await perform(request)
        return try decode(PickleRecommendationsResponse.self, from: data)
    }

    /// 추천곡 상태를 알린다("queued" · "downloaded" · "skipped" · "dismissed").
    @discardableResult
    static func ack(base: String, token: String, ids: [String], status: String) async throws -> PickleAckResponse {
        var request = try makeRequest(base: base, token: token, path: "/api/recommendations/ack", method: "POST")
        let body: [String: Any] = ["ids": ids, "status": status]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data = try await perform(request)
        return try decode(PickleAckResponse.self, from: data)
    }

    // MARK: 공통

    private static func makeRequest(base: String, token: String, path: String, method: String) throws -> URLRequest {
        guard let url = endpoint(base, path: path) else { throw PickleAPIError.invalidURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if method == "POST" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private static func perform(_ request: URLRequest) async throws -> Data {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw PickleAPIError.transport("응답을 읽지 못했어요")
            }
            guard (200..<300).contains(http.statusCode) else {
                let error = try? JSONDecoder().decode(PickleErrorResponse.self, from: data)
                throw PickleAPIError.http(status: http.statusCode, code: error?.error, message: error?.message)
            }
            return data
        } catch let error as PickleAPIError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PickleAPIError.transport(error.localizedDescription)
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw PickleAPIError.decoding
        }
    }
}

import Foundation

/// Anthropic OAuth uç noktalarıyla konuşan ince istemci. Durum tutmaz.
///
/// Sabitler Claude Code 2.1.257 binary'sinden doğrulandı: client ID, token URL'si
/// (platform.claude.com), beta başlığı ve varsayılan scope listesi.
struct OAuthClient: Sendable {
    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let tokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let betaHeader = "oauth-2025-04-20"
    /// Claude Code'un birinci taraf oturumlar için istediği scope kümesi
    static let defaultScopes = ["user:profile", "user:inference", "user:sessions:claude_code", "user:mcp_servers"]

    enum FetchResult: Equatable, Sendable {
        case success(Data)
        case unauthorized
        /// 429: try again after `retryAfter` seconds (the Retry-After header), if given
        case rateLimited(retryAfter: TimeInterval?)
        /// 5xx: the server's problem, worth retrying later; it may say when, too
        case serverError(Int, retryAfter: TimeInterval?)
        case failure(String)
    }

    enum RefreshError: Error, Equatable {
        /// Refresh token artık geçersiz; tek çare yeniden giriş
        case invalidGrant(status: Int, OAuthErrorBody?)
        /// İstenen scope kümesi bu token için reddedildi
        case invalidScope
        /// The token endpoint refused the refresh (4xx other than 429). Retrying the same
        /// refresh token won't change the answer; the user has to log in again.
        case rejected(status: Int, OAuthErrorBody?)
        /// 429: try again after `retryAfter` seconds (the Retry-After header), if given
        case rateLimited(retryAfter: TimeInterval?)
        /// 5xx or another unexpected status: the server's problem, worth retrying later
        case http(Int, OAuthErrorBody?)
        case transport(String)
        case decode

        /// True when only a new login can fix it, so retrying is pointless
        var needsLogin: Bool {
            switch self {
            case .invalidGrant, .rejected: return true
            default: return false
            }
        }

        /// Short, untranslated detail for the UI and the log: status, OAuth error code and
        /// the server's description. Never contains a token.
        var detail: String {
            switch self {
            case .invalidGrant(let status, let body): return Self.describe(status: status, body, fallbackCode: "invalid_grant")
            case .invalidScope: return Self.describe(status: 400, nil, fallbackCode: "invalid_scope")
            case .rejected(let status, let body): return Self.describe(status: status, body, fallbackCode: nil)
            case .rateLimited(let retryAfter):
                if let retryAfter { return "HTTP 429, retry after \(Int(retryAfter.rounded(.up))) s" }
                return "HTTP 429"
            case .http(let status, let body): return Self.describe(status: status, body, fallbackCode: nil)
            case .transport(let message): return message
            case .decode: return "unreadable token response"
            }
        }

        private static func describe(status: Int, _ body: OAuthErrorBody?, fallbackCode: String?) -> String {
            var parts = ["HTTP \(status)"]
            if let code = body?.code ?? fallbackCode { parts.append(code) }
            if let description = body?.description, !description.isEmpty { parts.append(description) }
            return parts.joined(separator: ": ")
        }
    }

    /// The error part of a failed token response. OAuth servers answer
    /// `{"error":"invalid_grant","error_description":"..."}`; Anthropic's API style is
    /// `{"error":{"type":"...","message":"..."}}`. Both are read.
    struct OAuthErrorBody: Equatable, Sendable {
        let code: String?
        let description: String?

        /// Longest description kept, so an HTML error page can't flood the menu
        static let maxDescription = 200

        init(code: String?, description: String?) {
            self.code = code
            self.description = description
        }

        init?(data: Data) {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            var code: String?
            var description: String?
            if let error = object["error"] as? String {
                code = error
                description = object["error_description"] as? String
            } else if let error = object["error"] as? [String: Any] {
                code = error["type"] as? String
                description = error["message"] as? String
            }
            if code == nil, description == nil { return nil }
            self.code = code
            self.description = description.map { String($0.prefix(Self.maxDescription)) }
        }
    }

    /// Turns a non-200 token response into the error the caller acts on
    static func refreshError(status: Int, data: Data, retryAfterHeader: String?) -> RefreshError {
        let body = OAuthErrorBody(data: data)
        // No JSON body: fall back to a text search, as before
        let code = body?.code ?? {
            let text = String(decoding: data.prefix(4096), as: UTF8.self)
            if text.contains("invalid_grant") { return "invalid_grant" }
            if text.contains("invalid_scope") { return "invalid_scope" }
            return nil
        }()
        if code == "invalid_scope" { return .invalidScope }
        if code == "invalid_grant" { return .invalidGrant(status: status, body) }
        switch status {
        case 429:
            return .rateLimited(retryAfter: parseRetryAfter(retryAfterHeader))
        case 400..<500:
            return .rejected(status: status, body)
        default:
            return .http(status, body)
        }
    }

    /// Longest wait accepted from a server; anything above it is treated as a mistake
    static let maxRetryAfter: TimeInterval = 86_400

    /// Seconds only. Anything else (an HTTP date, negative, over a day, NaN) gives nil, and
    /// the caller falls back to its own backoff. So does 0, which the usage API sends with
    /// some 429s: it names no wait, and showing "retry after 0 s" would be wrong.
    static func parseRetryAfter(_ header: String?) -> TimeInterval? {
        guard let header, let seconds = TimeInterval(header.trimmingCharacters(in: .whitespaces)),
              seconds > 0, seconds <= maxRetryAfter else { return nil }
        return seconds
    }

    /// Classifies the usage endpoint's answer
    static func usageResult(status: Int, data: Data, retryAfterHeader: String?) -> FetchResult {
        switch status {
        case 200: return .success(data)
        case 401: return .unauthorized
        case 429: return .rateLimited(retryAfter: parseRetryAfter(retryAfterHeader))
        case 500..<600: return .serverError(status, retryAfter: parseRetryAfter(retryAfterHeader))
        default: return .failure(L("error.http", status))
        }
    }

    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    /// Kayıtlı scope'ları varsayılanlarla birleştirir, sıra korunur, tekrar yok
    static func mergedScopes(stored: [String]) -> [String] {
        var seen = Set<String>()
        return (defaultScopes + stored).filter { seen.insert($0).inserted }
    }

    func fetchUsage(token: String) async -> FetchResult {
        var request = URLRequest(url: Self.usageURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.betaHeader, forHTTPHeaderField: "anthropic-beta")
        request.timeoutInterval = 10

        do {
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            return Self.usageResult(
                status: http?.statusCode ?? 0,
                data: data,
                retryAfterHeader: http?.value(forHTTPHeaderField: "Retry-After")
            )
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    func refresh(refreshToken: String, scopes: [String]) async throws -> TokenRefreshResponse {
        let body: [String: String] = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": Self.clientID,
            "scope": scopes.joined(separator: " "),
        ]

        var request = URLRequest(url: Self.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(body)
        // Claude Code 30 saniye bekliyor; token uç noktası bazen yavaş yanıt veriyor
        request.timeoutInterval = 30

        let data: Data
        let status: Int
        let retryAfter: String?
        do {
            let (received, response) = try await session.data(for: request)
            data = received
            let http = response as? HTTPURLResponse
            status = http?.statusCode ?? 0
            retryAfter = http?.value(forHTTPHeaderField: "Retry-After")
        } catch {
            throw RefreshError.transport(error.localizedDescription)
        }

        guard status == 200 else {
            throw Self.refreshError(status: status, data: data, retryAfterHeader: retryAfter)
        }

        do {
            return try JSONDecoder().decode(TokenRefreshResponse.self, from: data)
        } catch {
            throw RefreshError.decode
        }
    }
}

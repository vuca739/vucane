import Foundation
import GoogleSignIn

final class OAuthClient {
    struct DeviceCodeResponse {
        let deviceCode: String
        let userCode: String
        let verificationURL: String
        let interval: Int
        let clientId: String
        let clientSecret: String
    }
    struct PollConfig {
        let deviceCode: String
        let clientId: String
        let clientSecret: String
        let interval: Int
    }
    static let shared = OAuthClient()
    private let deviceCodeURL = AppURLs.YouTubeOAuth.deviceCode
    let tokenURL = AppURLs.YouTubeOAuth.token
    private let scope =
        "http://gdata.youtube.com " +
        "https://www.googleapis.com/auth/youtube-paid-content"
    let keychainService = "com.ytvlite.oauth"
    let keychainAccount = "youtube"
    var tokens: OAuthTokens?
    var isSignedIn: Bool { tokens != nil }
    var isAnonymous: Bool {
        get {
            tokens == nil && UserDefaults.standard.bool(
                forKey: UserDefaultsKeys.Auth.isAnonymous
            )
        }
        set {
            UserDefaults.standard.set(
                newValue,
                forKey: UserDefaultsKeys.Auth.isAnonymous
            )
        }
    }
    /// A RAW transport (no AuthorizingTransport) — OAuth's own token requests
    /// must never trigger the 401-refresh cross-cut, which would recurse.
    private let transport: HTTPTransport
    private init(transport: HTTPTransport = URLSessionTransport()) {
        self.transport = transport
        tokens = loadFromKeychain()
    }

    /// Stores credentials issued by the native Google Sign-In SDK. The SDK
    /// keeps its own refresh state in Keychain; OAuthClient mirrors the
    /// current access token for the existing YouTube transport layer.
    func saveGoogleSignIn(_ user: GIDGoogleUser) {
        let expiry = user.accessToken.expirationDate
            ?? Date().addingTimeInterval(3600)
        let value = OAuthTokens(
            accessToken: user.accessToken.tokenString,
            refreshToken: user.refreshToken.tokenString,
            expiryDate: expiry,
            clientId: "693116293901-rb379ujc7k818n4c4fqae4jkqtame205.apps.googleusercontent.com",
            clientSecret: "",
            usesGoogleSignIn: true
        )
        tokens = value
        isAnonymous = false
        saveToKeychain(value)
        AppLog.auth("native Google sign-in token saved")
    }
}

extension OAuthClient {
    static func match(
        pattern: String,
        in string: String,
        group: Int
    ) -> String? {
        let fullRange = NSRange(string.startIndex..., in: string)
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let result = regex.firstMatch(in: string, range: fullRange),
              let range = Range(result.range(at: group), in: string)
        else {
            return nil
        }
        return String(string[range])
    }
    func makePostRequest(
        urlString: String,
        body: [String: Any]
    ) -> HTTPRequest? {
        guard let url = URL(string: urlString) else {
            return nil
        }
        return HTTPRequest(
            method: .post,
            url: url,
            headers: [HTTPHeader.contentType: HTTPHeaderValue.contentTypeJSON],
            body: try? JSONSerialization.data(withJSONObject: body)
        )
    }
    func performRequest(
        _ request: HTTPRequest,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        // OAuth endpoints return meaningful bodies on non-2xx (e.g. the polling
        // "authorization_pending" 4xx), so the body is surfaced for any status.
        transport.send(request, cancellationToken: nil) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let response):
                completion(.success(response.data))
            }
        }
    }
}

extension OAuthClient {
    func requestDeviceCode(
        completion: @escaping (Result<DeviceCodeResponse, Error>) -> Void
    ) {
        fetchClientCredentials { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let (clientId, clientSecret)):
                self.doRequestDeviceCode(
                    clientId: clientId,
                    clientSecret: clientSecret,
                    completion: completion
                )
            }
        }
    }
    private func doRequestDeviceCode(
        clientId: String,
        clientSecret: String,
        completion: @escaping (Result<DeviceCodeResponse, Error>) -> Void
    ) {
        let body: [String: Any] = [
            "client_id": clientId,
            "scope": scope,
            "device_id": UUID().uuidString,
            "device_model": "ytlr::"
        ]
        guard let request = makePostRequest(
            urlString: deviceCodeURL,
            body: body
        ) else {
            return
        }
        performRequest(request) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let data):
                self.parseDeviceCodeResponse(
                    data: data,
                    clientId: clientId,
                    clientSecret: clientSecret,
                    completion: completion
                )
            }
        }
    }
    private func parseDeviceCodeResponse(
        data: Data,
        clientId: String,
        clientSecret: String,
        completion: @escaping (Result<DeviceCodeResponse, Error>) -> Void
    ) {
        guard let json = try? JSONSerialization.jsonObject(
            with: data
        ) as? [String: Any],
              let deviceCode = json["device_code"] as? String,
              let userCode = json["user_code"] as? String,
              let verURL = json["verification_url"] as? String,
              let interval = json["interval"] as? Int
        else {
            let raw = String(data: data, encoding: .utf8) ?? "nil"
            AppLog.auth("requestDeviceCode failed: \(raw)")
            completion(.failure(APIError.decodingFailed))
            return
        }
        let response = DeviceCodeResponse(
            deviceCode: deviceCode,
            userCode: userCode,
            verificationURL: verURL,
            interval: interval,
            clientId: clientId,
            clientSecret: clientSecret
        )
        completion(.success(response))
    }
}

extension OAuthClient {
    func validToken(
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        guard let tokens else {
            if !isAnonymous {
                NotificationCenter.default.post(
                    name: .authorizationRequired,
                    object: nil
                )
            }
            completion(.failure(APIError.unauthorized))
            return
        }
        if !tokens.isExpired {
            AppLog.auth("using cached token")
            completion(.success(tokens.accessToken))
            return
        }
        doRefresh(tokens: tokens, completion: completion)
    }
    func doRefresh(
        tokens: OAuthTokens,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        if tokens.usesGoogleSignIn == true {
            GIDSignIn.sharedInstance.restorePreviousSignIn { [weak self] user, error in
                guard let self, let user, error == nil else {
                    completion(.failure(error ?? APIError.unauthorized))
                    return
                }
                user.refreshTokensIfNeeded { refreshedUser, refreshError in
                    guard let refreshedUser, refreshError == nil else {
                        completion(.failure(refreshError ?? APIError.unauthorized))
                        return
                    }
                    self.saveGoogleSignIn(refreshedUser)
                    completion(.success(refreshedUser.accessToken.tokenString))
                }
            }
            return
        }
        let body: [String: Any] = [
            "client_id": tokens.clientId,
            "client_secret": tokens.clientSecret,
            "refresh_token": tokens.refreshToken,
            "grant_type": "refresh_token"
        ]
        guard let request = makePostRequest(
            urlString: tokenURL,
            body: body
        ) else {
            return
        }
        performRequest(request) { [weak self] result in
            switch result {
            case .failure(let error):
                AppLog.auth(
                    "refresh request failed: \(error.localizedDescription)"
                )
                completion(.failure(error))
            case .success(let data):
                self?.handleRefreshResponse(
                    data: data,
                    tokens: tokens,
                    completion: completion
                )
            }
        }
    }
    private func handleRefreshResponse(
        data: Data,
        tokens: OAuthTokens,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        guard let json = try? JSONSerialization.jsonObject(
            with: data
        ) as? [String: Any]
        else {
            let raw = String(data: data, encoding: .utf8) ?? "<non-utf8>"
            AppLog.auth(
                "refresh failed: unparseable response: \(raw.prefix(300))"
            )
            completion(.failure(APIError.decodingFailed))
            return
        }
        guard let accessToken = json["access_token"] as? String,
              let expiresIn = json["expires_in"] as? Int
        else {
            let code = json["error"] as? String ?? "unknown"
            let detail = json["error_description"] as? String ?? ""
            AppLog.auth("refresh rejected: \(code) \(detail)")
            completion(.failure(APIError.decodingFailed))
            return
        }
        var updated = tokens
        updated.accessToken = accessToken
        updated.expiryDate = Date().addingTimeInterval(
            TimeInterval(expiresIn)
        )
        self.tokens = updated
        saveToKeychain(updated)
        AppLog.auth("token refreshed")
        completion(.success(accessToken))
    }
    func signOut() {
        tokens = nil
        isAnonymous = false
        deleteFromKeychain()
    }
}

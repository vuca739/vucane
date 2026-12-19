import Foundation

struct OAuthTokens: Codable {
    var accessToken: String
    var refreshToken: String
    var expiryDate: Date
    var clientId: String
    var clientSecret: String
    var usesGoogleSignIn: Bool = false
    var isExpired: Bool { expiryDate.timeIntervalSinceNow < 60 }

    private enum CodingKeys: String, CodingKey {
        case accessToken
        case refreshToken
        case expiryDate
        case clientId
        case clientSecret
        case usesGoogleSignIn
    }

    init(
        accessToken: String,
        refreshToken: String,
        expiryDate: Date,
        clientId: String,
        clientSecret: String,
        usesGoogleSignIn: Bool = false
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiryDate = expiryDate
        self.clientId = clientId
        self.clientSecret = clientSecret
        self.usesGoogleSignIn = usesGoogleSignIn
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = try container.decode(String.self, forKey: .accessToken)
        refreshToken = try container.decode(String.self, forKey: .refreshToken)
        expiryDate = try container.decode(Date.self, forKey: .expiryDate)
        clientId = try container.decode(String.self, forKey: .clientId)
        clientSecret = try container.decode(String.self, forKey: .clientSecret)
        usesGoogleSignIn = try container.decodeIfPresent(
            Bool.self,
            forKey: .usesGoogleSignIn
        ) ?? false
    }
}

extension Notification.Name {
    static let authorizationRequired = Notification.Name(
        "authorizationRequired"
    )
    static let userDidSignOut = Notification.Name(
        "userDidSignOut"
    )
    static let tokenDidRefresh = Notification.Name(
        "tokenDidRefresh"
    )
    static let showShortsSettingDidChange = Notification.Name(
        "showShortsSettingDidChange"
    )
}

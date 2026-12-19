import Foundation

struct OAuthTokens: Codable {
    // Keep the synthesized storage keys unchanged for existing Keychain tokens.
    // These explicit values are intentionally identical to the property names.
    // swiftlint:disable redundant_string_enum_value
    private enum CodingKeys: String, CodingKey {
        case accessToken = "accessToken"
        case refreshToken = "refreshToken"
        case expiryDate = "expiryDate"
        case clientId = "clientId"
        case clientSecret = "clientSecret"
        case usesGoogleSignIn = "usesGoogleSignIn"
    }
    // swiftlint:enable redundant_string_enum_value

    var accessToken: String
    var refreshToken: String
    var expiryDate: Date
    var clientId: String
    var clientSecret: String
    var usesGoogleSignIn: Bool = false
    var isExpired: Bool { expiryDate.timeIntervalSinceNow < 60 }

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

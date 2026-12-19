import Foundation
import GoogleSignIn

extension OAuthClient {
    /// Stores native Google credentials alongside the app's existing token.
    /// Google Sign-In retains its refresh state in its own Keychain entries.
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

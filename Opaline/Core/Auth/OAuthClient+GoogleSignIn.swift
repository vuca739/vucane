import Foundation
import GoogleSignIn

extension OAuthClient {
    /// Stores native Google credentials alongside the app's existing token.
    /// Google Sign-In retains its refresh state in its own Keychain entries.
    func saveGoogleSignIn(_ user: GIDGoogleUser) {
        let expiry = user.accessToken.expirationDate
            ?? Date().addingTimeInterval(3_600)
        let value = OAuthTokens(
            accessToken: user.accessToken.tokenString,
            refreshToken: user.refreshToken.tokenString,
            expiryDate: expiry,
            clientId: Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String ?? "",
            clientSecret: "",
            usesGoogleSignIn: true
        )
        tokens = value
        isAnonymous = false
        saveToKeychain(value)
        AppLog.auth("native Google sign-in token saved")
    }
    func refreshGoogleSignIn(
        completion: @escaping (Result<String, Error>) -> Void
    ) {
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
    }
}

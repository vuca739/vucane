import UIKit
import GoogleSignIn

extension AuthViewController {
    @objc
    func startTVLogin() {
        googleButton.isHidden = true
        tvLoginButton.isHidden = true
        statusLabel.text = "auth.fetchingCode".localized
        spinner.startAnimating()
        startAuth()
    }

    @objc
    func signInWithGoogle() {
        googleButton.isEnabled = false
        tvLoginButton.isEnabled = false
        statusLabel.text = "Connecting to Google…"
        spinner.startAnimating()
        let scopes = [
            "https://www.googleapis.com/auth/youtube",
            "https://www.googleapis.com/auth/youtube-paid-content"
        ]
        GIDSignIn.sharedInstance.signIn(
            withPresenting: self,
            hint: nil,
            additionalScopes: scopes
        ) { [weak self] result, error in
            self?.handleGoogleSignInResult(result, error: error)
        }
    }

    private func handleGoogleSignInResult(
        _ result: GIDSignInResult?,
        error: Error?
    ) {
        guard let user = result?.user, error == nil else {
            finishGoogleSignIn(
                error?.localizedDescription ?? "Google sign-in was cancelled."
            )
            return
        }
        user.refreshTokensIfNeeded { [weak self] refreshedUser, refreshError in
            guard let self else {
                return
            }
            guard let refreshedUser, refreshError == nil else {
                self.finishGoogleSignIn(
                    refreshError?.localizedDescription
                        ?? "Could not refresh Google credentials."
                )
                return
            }
            OAuthClient.shared.saveGoogleSignIn(refreshedUser)
            OAuthClient.shared.isAnonymous = false
            UserProfileStore.shared.load()
            self.onAuthorized?()
        }
    }

    private func finishGoogleSignIn(_ message: String) {
        spinner.stopAnimating()
        googleButton.isEnabled = true
        tvLoginButton.isEnabled = true
        statusLabel.text = message
    }
}

import UIKit
import WebKit

/// The live chat as a panel in the watch screen's sliding sheet. It shows
/// YouTube's own chat page, so the viewer can read and — once signed in to
/// Google inside the panel — post, exactly as on the web.
///
/// Nothing is loaded until the viewer opens the panel.
final class LiveChatPanelController: NSObject {
    let sheet: PlayerSheetView

    private let container = LiveChatWebContainer()
    private let reloadButton = UIButton(type: .system)
    private var videoId: String?
    private var hasLoaded = false

    override init() {
        sheet = PlayerSheetView(list: container)
        super.init()
        container.webView.navigationDelegate = self
        container.webView.uiDelegate = self
        reloadButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .medium)
        reloadButton.setTitle("player.livechat.reload".localized, for: .normal)
        reloadButton.addTarget(
            self, action: #selector(reloadTapped), for: .touchUpInside
        )
        sheet.setHeaderButtons([reloadButton])
        sheet.isHidden = true
        setStatus("player.livechat.title".localized)
    }

    func applyTheme(_ theme: ThemeManager) {
        sheet.applyTheme(theme)
        reloadButton.setTitleColor(theme.accent, for: .normal)
    }

    func setStatus(_ text: String) {
        sheet.titleLabel.text = text
    }

    /// Remembers which stream's chat to show; the page loads on first open.
    func prepare(videoId: String) {
        reset()
        self.videoId = videoId
    }

    /// Loads the chat page the first time the panel is shown.
    func loadIfNeeded() {
        guard !hasLoaded, let videoId else {
            return
        }
        hasLoaded = true
        load(videoId: videoId)
    }

    /// Drops the page, so a hidden chat makes no more requests.
    func reset() {
        videoId = nil
        hasLoaded = false
        container.webView.loadHTMLString("", baseURL: nil)
    }

    @objc
    private func reloadTapped() {
        guard let videoId else {
            return
        }
        hasLoaded = true
        load(videoId: videoId)
    }

    private func load(videoId: String) {
        var components = URLComponents(string: "https://www.youtube.com/live_chat")
        components?.queryItems = [
            URLQueryItem(name: "v", value: videoId),
            URLQueryItem(name: "is_popout", value: "1"),
            URLQueryItem(name: "dark_theme", value: "1")
        ]
        guard let url = components?.url else {
            return
        }
        setStatus("player.livechat.connecting".localized)
        container.webView.load(URLRequest(url: url))
    }
}

// MARK: - Web delegates

extension LiveChatPanelController: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        setStatus("player.livechat.title".localized)
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation?,
        withError error: Error
    ) {
        setStatus("player.livechat.failed".localized)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation?,
        withError error: Error
    ) {
        setStatus("player.livechat.failed".localized)
    }

    /// Links that ask for a new window (sign-in, for one) open in place.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }
}

// MARK: - Container

/// A scroll view only so the sheet can host it; the web view inside does
/// its own scrolling.
private final class LiveChatWebContainer: UIScrollView {
    /// Fits the page to the panel's width, enlarges the text and asks for
    /// YouTube's dark theme, so the chat reads like the rest of the screen.
    private static let pageScript = """
    (function () {
        var root = document.documentElement;
        root.setAttribute('dark', 'true');

        // Put viewport metadata in the document head. Appending it directly
        // to <html> is not consistently honored by WebKit.
        var head = document.head || root;
        var meta = head.querySelector('meta[name="viewport"]');
        if (!meta) {
            meta = document.createElement('meta');
            meta.name = 'viewport';
            head.appendChild(meta);
        }
        meta.content = 'width=device-width, initial-scale=1, maximum-scale=1';

        // Scale the chat content, not the root viewport: zooming <html>
        // can clip the right edge and break the embedded chat's scrolling.
        var style = document.getElementById('opaline-chat-theme');
        if (!style) {
            style = document.createElement('style');
            style.id = 'opaline-chat-theme';
            head.appendChild(style);
        }
        style.textContent =
            'html, body { background: #000 !important; }'
            + 'body { zoom: 1.25; min-height: 100vh; }';
    })();
    """

    let webView: WKWebView

    init() {
        let configuration = WKWebViewConfiguration()
        // Looks like Safari, so Google's sign-in page accepts it.
        configuration.applicationNameForUserAgent =
            "Version/16.0 Mobile/15E148 Safari/604.1"
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: Self.pageScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init(frame: .zero)
        isScrollEnabled = false
        backgroundColor = .black
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: frameLayoutGuide.topAnchor),
            webView.bottomAnchor.constraint(equalTo: frameLayoutGuide.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: frameLayoutGuide.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: frameLayoutGuide.trailingAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("Not implemented")
    }
}

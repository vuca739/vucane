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
    /// Fits the page to the panel's width and keeps the chat at a modest
    /// scale so message text is not clipped at the right edge.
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
            'html { zoom: 1.45; background: #000 !important; }'
            + 'body { background: #000 !important; }';

        // Hide only the live-chat gift/donation actions. YouTube renders
        // parts of the composer in shadow roots, so apply the same targeted
        // pass there as those controls are added asynchronously.
        var observedRoots = new WeakSet();
        var scanScheduled = false;
        function scanChatRoot(scope, insideComposer) {
            if (!scope || !scope.querySelectorAll) return;
            var composerScope = insideComposer;
            if (scope.host && scope.host.matches
                && scope.host.matches('yt-live-chat-message-input-renderer')) {
                composerScope = true;
            }
            if (!observedRoots.has(scope)) {
                observedRoots.add(scope);
                new MutationObserver(function (records) {
                    var relevant = composerScope || records.some(function (record) {
                        var target = record.target.nodeType === 1
                            ? record.target
                            : record.target.parentElement;
                        if (target && target.closest
                            && target.closest('yt-live-chat-message-input-renderer')) {
                            return true;
                        }
                        return Array.prototype.some.call(record.addedNodes, function (node) {
                            return node.nodeType === 1 && (
                                (node.matches
                                    && node.matches('yt-live-chat-message-input-renderer'))
                                || (node.querySelector
                                    && node.querySelector('yt-live-chat-message-input-renderer'))
                            );
                        });
                    });
                    if (relevant) scheduleChatScan();
                }).observe(scope, {
                    childList: true,
                    subtree: true,
                    attributes: true,
                    attributeFilter: ['aria-label', 'title', 'data-tooltip-text']
                });
            }

            var chatStyle = scope.querySelector('#opaline-chat-controls-theme');
            if (!chatStyle) {
                chatStyle = document.createElement('style');
                chatStyle.id = 'opaline-chat-controls-theme';
                (scope.head || scope).appendChild(chatStyle);
            }
            var chatCSS =
                '#input-panel, #input-panel-background, #picker-buttons,'
                + ' #message-input, yt-live-chat-message-input-renderer'
                + ' { background-color: #000 !important; }'
                + ' yt-live-chat-text-message-renderer #message,'
                + ' yt-live-chat-text-message-renderer #message *,'
                + ' yt-live-chat-paid-message-renderer #message,'
                + ' yt-live-chat-paid-message-renderer #message *,'
                + ' yt-live-chat-membership-item-renderer #message,'
                + ' yt-live-chat-membership-item-renderer #message *'
                + ' { font-size: 13px !important; line-height: 1.35 !important; }'
                + ' yt-live-chat-text-message-renderer #author-name,'
                + ' yt-live-chat-text-message-renderer #author-name *,'
                + ' yt-live-chat-author-chip #author-name,'
                + ' yt-live-chat-author-chip #author-name *'
                + ' { font-size: 12px !important; }'
                + ' yt-live-chat-text-message-renderer #timestamp'
                + ' { font-size: 10px !important; }'
                + ' yt-live-chat-text-message-renderer'
                + ' { padding-top: 3px !important; padding-bottom: 3px !important; }';
            if (chatStyle.textContent !== chatCSS) {
                chatStyle.textContent = chatCSS;
            }

            var controls = scope.querySelectorAll(
                'button, [role="button"], yt-icon-button, yt-button-shape,'
                + ' tp-yt-paper-button, ytd-button-renderer'
            );
            var actionLabel =
                /gift|donat|super chat|super sticker|\\bthanks\\b|
                tặng quà|quà tặng|quyên góp|ủng hộ/i;
            controls.forEach(function (control) {
                var label = [
                    control.getAttribute('aria-label') || '',
                    control.getAttribute('title') || '',
                    control.getAttribute('data-tooltip-text') || '',
                    control.innerText || control.textContent || ''
                ].join(' ');
                if (actionLabel.test(label)) {
                    control.style.setProperty('display', 'none', 'important');
                }
            });

            scope.querySelectorAll('*').forEach(function (element) {
                if (element.shadowRoot) {
                    var nestedComposer = composerScope || (
                        element.matches
                        && element.matches('yt-live-chat-message-input-renderer')
                    );
                    scanChatRoot(element.shadowRoot, nestedComposer);
                }
            });
        }

        function scheduleChatScan() {
            if (scanScheduled) return;
            scanScheduled = true;
            window.requestAnimationFrame(function () {
                scanScheduled = false;
                scanChatRoot(document);
            });
        }
        scanChatRoot(document);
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

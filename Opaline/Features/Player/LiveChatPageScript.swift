import Foundation

/// JavaScript injected into YouTube's live-chat page.
enum LiveChatPageScript {
    static let source = """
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

        // Keep the page at its natural size. Message text is enlarged inside
        // each renderer's own shadow root below, avoiding viewport clipping.
        var style = document.getElementById('opaline-chat-theme');
        if (!style) {
            style = document.createElement('style');
            style.id = 'opaline-chat-theme';
            head.appendChild(style);
        }
        style.textContent =
            'html, body { background: #000 !important; }';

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
                            && target.closest(
                                'yt-live-chat-message-input-renderer,'
                                + ' yt-live-chat-text-message-renderer,'
                                + ' yt-live-chat-paid-message-renderer,'
                                + ' yt-live-chat-membership-item-renderer'
                            )) {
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
                + ' yt-live-chat-text-message-renderer'
                + ' { padding-top: 3px !important; padding-bottom: 3px !important; }';

            // A shadow-root stylesheet cannot select through its host. Target
            // the renderer's internal #message node in that renderer's scope.
            var rendererHosts = [
                'yt-live-chat-text-message-renderer',
                'yt-live-chat-paid-message-renderer',
                'yt-live-chat-membership-item-renderer'
            ];
            var hostName = scope.host && scope.host.localName;
            if (rendererHosts.indexOf(hostName) !== -1) {
                chatCSS +=
                    ' #message { font-size: 1.3em !important;'
                    + ' line-height: 1.35 !important; }'
                    + ' #message * { font-size: inherit !important; }';
            } else if (!scope.host) {
                // Fallback for versions that render message markup in light DOM.
                chatCSS +=
                    ' yt-live-chat-text-message-renderer #message,'
                    + ' yt-live-chat-paid-message-renderer #message,'
                    + ' yt-live-chat-membership-item-renderer #message'
                    + ' { font-size: 1.3em !important; line-height: 1.35 !important; }'
                    + ' yt-live-chat-text-message-renderer #message *,'
                    + ' yt-live-chat-paid-message-renderer #message *,'
                    + ' yt-live-chat-membership-item-renderer #message *'
                    + ' { font-size: inherit !important; }';
            }
            if (chatStyle.textContent !== chatCSS) {
                chatStyle.textContent = chatCSS;
            }

            var controls = scope.querySelectorAll(
                'button, [role="button"], yt-icon-button, yt-button-shape,'
                + ' tp-yt-paper-button, ytd-button-renderer'
            );
            var actionLabel = new RegExp(
                'gift|donat|super chat|super sticker|thanks|'
                    + 'tặng quà|quà tặng|quyên góp|ủng hộ',
                'i'
            );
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
}

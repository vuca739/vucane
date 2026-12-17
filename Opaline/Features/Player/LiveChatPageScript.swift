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
}

import UIKit

/// The live chat as a panel in the watch screen's sliding sheet: a compact
/// message list, capped at `maxStoredMessages`, that follows the newest
/// message unless the viewer has scrolled back to read.
///
/// Like `QueuePanelController` it owns its list and is its own data source,
/// and hands the sheet to `WatchViewController` to present.
final class LiveChatPanelController: NSObject {
    private static let maxStoredMessages = 250
    private static let bottomSlop: CGFloat = 40

    let sheet: PlayerSheetView

    private let tableView = UITableView(frame: .zero, style: .plain)
    private let toggleButton = UIButton(type: .system)
    private var messages: [LiveChatMessage] = []
    private let composeButton = UIButton(type: .system)
    private var isAutoScrollEnabled = true

    /// Set by the owner; called when the viewer taps "Message".
    var onCompose: (() -> Void)?

    override init() {
        sheet = PlayerSheetView(list: tableView)
        super.init()
        setupTable()
        setupToggle()
        sheet.isHidden = true
        setStatus("player.livechat.title".localized)
    }

    func applyTheme(_ theme: ThemeManager) {
        sheet.applyTheme(theme)
        toggleButton.setTitleColor(theme.accent, for: .normal)
        composeButton.setTitleColor(theme.accent, for: .normal)
        tableView.reloadData()
    }

    /// The "Message" button shows only once the chat is known to accept posts.
    func setComposeAvailable(_ available: Bool) {
        composeButton.isHidden = !available
    }

    func setStatus(_ text: String) {
        sheet.titleLabel.text = text
    }

    func appendMessages(_ incoming: [LiveChatMessage]) {
        let known = Set(messages.map { $0.id })
        let fresh = incoming.filter { !known.contains($0.id) }
        guard !fresh.isEmpty else {
            return
        }
        messages.append(contentsOf: fresh)
        if messages.count > Self.maxStoredMessages {
            messages.removeFirst(messages.count - Self.maxStoredMessages)
        }
        tableView.reloadData()
        if isAutoScrollEnabled {
            scrollToBottom(animated: false)
        }
    }

    func reset() {
        messages.removeAll()
        setAutoScroll(true)
        tableView.reloadData()
    }

    // MARK: - Setup

    private func setupTable() {
        tableView.separatorStyle = .none
        tableView.dataSource = self
        tableView.delegate = self
        tableView.allowsSelection = false
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 36
        tableView.register(
            LiveChatMessageCell.self,
            forCellReuseIdentifier: LiveChatMessageCell.reuseID
        )
    }

    private func setupToggle() {
        toggleButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .medium)
        toggleButton.addTarget(
            self, action: #selector(toggleTapped), for: .touchUpInside
        )
        composeButton.setTitle("player.livechat.compose".localized, for: .normal)
        composeButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        composeButton.addTarget(
            self, action: #selector(composeTapped), for: .touchUpInside
        )
        composeButton.isHidden = true
        sheet.setHeaderButtons([composeButton, toggleButton])
        setAutoScroll(true)
    }

    @objc
    private func composeTapped() {
        onCompose?()
    }

    @objc
    private func toggleTapped() {
        setAutoScroll(!isAutoScrollEnabled)
        if isAutoScrollEnabled {
            scrollToBottom(animated: true)
        }
    }

    private func setAutoScroll(_ on: Bool) {
        isAutoScrollEnabled = on
        let key = on ? "player.livechat.autoscroll.on" : "player.livechat.autoscroll.off"
        toggleButton.setTitle(key.localized, for: .normal)
    }

    private func scrollToBottom(animated: Bool) {
        guard !messages.isEmpty else {
            return
        }
        tableView.scrollToRow(
            at: IndexPath(row: messages.count - 1, section: 0),
            at: .bottom,
            animated: animated
        )
    }
}

// MARK: - Table

extension LiveChatPanelController: UITableViewDataSource, UITableViewDelegate {
    func tableView(
        _ tableView: UITableView, numberOfRowsInSection section: Int
    ) -> Int {
        messages.count
    }

    func tableView(
        _ tableView: UITableView, cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(
            withIdentifier: LiveChatMessageCell.reuseID, for: indexPath
        )
        if let cell = cell as? LiveChatMessageCell,
           let item = messages[safe: indexPath.row] {
            cell.configure(with: item)
        }
        return cell
    }

    /// Dragging to read old messages pauses following; coming back to the
    /// bottom resumes it.
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if isAutoScrollEnabled {
            setAutoScroll(false)
        }
    }

    func scrollViewDidEndDragging(
        _ scrollView: UIScrollView, willDecelerate decelerate: Bool
    ) {
        if !decelerate {
            resumeIfAtBottom(scrollView)
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        resumeIfAtBottom(scrollView)
    }

    private func resumeIfAtBottom(_ scrollView: UIScrollView) {
        let bottom = scrollView.contentOffset.y + scrollView.bounds.height
        if bottom >= scrollView.contentSize.height - Self.bottomSlop {
            setAutoScroll(true)
        }
    }
}

// MARK: - Cell

private final class LiveChatMessageCell: UITableViewCell {
    static let reuseID = "LiveChatMessageCell"

    private let contentLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        contentLabel.numberOfLines = 0
        contentLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(contentLabel)
        let label = contentLabel
        let host = contentView
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: host.topAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -4),
            label.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -16)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("Not implemented")
    }

    func configure(with item: LiveChatMessage) {
        let theme = ThemeManager.shared
        let text = NSMutableAttributedString()
        if let badge = item.badgeText {
            text.append(styled("\(badge) ", theme.accent, .boldSystemFont(ofSize: 12)))
        }
        let authorColor = item.isMemberOrMod ? theme.accent : theme.secondaryText
        text.append(styled(
            "\(item.author)  ",
            authorColor,
            .systemFont(ofSize: 13, weight: .semibold)
        ))
        text.append(styled(
            item.message, theme.primaryText, .systemFont(ofSize: 14)
        ))
        contentLabel.attributedText = text
    }

    private func styled(
        _ string: String, _ color: UIColor, _ font: UIFont
    ) -> NSAttributedString {
        NSAttributedString(
            string: string,
            attributes: [.foregroundColor: color, .font: font]
        )
    }
}

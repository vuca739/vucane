import Foundation

/// Polls a live stream's chat. Each answer names the next token and how long
/// to wait; polling runs until the stream ends, a run of failures gives up,
/// or `stop()`. Every callback arrives on the main queue.
///
/// Completion-based rather than async/await: the app targets iOS 12.
final class LiveChatService {
    private static let maxFailures = 6
    private static let maxInterval: TimeInterval = 10

    private let client: WatchService
    private var onMessages: (([LiveChatMessage]) -> Void)?
    private var onEnded: (() -> Void)?
    private var onFailed: (() -> Void)?
    private var pending: DispatchWorkItem?
    private var token: CancellationToken?
    /// Bumped by every start/stop so a late answer from an old poll is dropped.
    private var generation = 0

    init(client: WatchService = ServiceContainer.watch) {
        self.client = client
    }

    deinit {
        stop()
    }

    func startPolling(
        initialContinuation: String,
        onMessages: @escaping ([LiveChatMessage]) -> Void,
        onEnded: @escaping () -> Void,
        onFailed: @escaping () -> Void = {}
    ) {
        stop()
        guard !initialContinuation.isEmpty else {
            onEnded()
            return
        }
        self.onMessages = onMessages
        self.onEnded = onEnded
        self.onFailed = onFailed
        poll(initialContinuation, generation: generation, failures: 0)
    }

    func stop() {
        generation += 1
        pending?.cancel()
        pending = nil
        token?.cancel()
        token = nil
        onMessages = nil
        onEnded = nil
        onFailed = nil
    }

    private func poll(_ continuation: String, generation: Int, failures: Int) {
        let token = CancellationToken()
        self.token = token
        client.fetchLiveChat(
            continuation: continuation, cancellationToken: token
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.generation == generation else {
                    return
                }
                self.handle(
                    result, continuation: continuation, failures: failures
                )
            }
        }
    }

    private func handle(
        _ result: Result<LiveChatBatch, Error>,
        continuation: String,
        failures: Int
    ) {
        let gen = generation
        switch result {
        case .success(let batch):
            if !batch.messages.isEmpty {
                onMessages?(batch.messages)
            }
            guard gen == generation else {
                return
            }
            guard let next = batch.nextContinuation, !next.isEmpty else {
                let ended = onEnded
                stop()
                ended?()
                return
            }
            let delay = min(max(batch.pollIntervalSeconds, 1), Self.maxInterval)
            schedule(after: delay) { [weak self] in
                self?.poll(next, generation: gen, failures: 0)
            }
        case .failure:
            guard failures < Self.maxFailures else {
                let failed = onFailed
                stop()
                failed?()
                return
            }
            // Same token again: a dropped connection loses nothing.
            schedule(after: 2) { [weak self] in
                self?.poll(continuation, generation: gen, failures: failures + 1)
            }
        }
    }

    private func schedule(after delay: TimeInterval, _ work: @escaping () -> Void) {
        let item = DispatchWorkItem(block: work)
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

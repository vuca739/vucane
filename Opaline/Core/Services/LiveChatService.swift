import UIKit

/// Polls a live stream's chat. Each answer names the next token and how long
/// to wait; polling runs until the stream ends, a run of failures gives up,
/// or `stop()`. Every callback arrives on the main queue.
///
/// Completion-based rather than async/await: the app targets iOS 12.
final class LiveChatService {
    private static let maxFailures = 6
    private static let minInterval: TimeInterval = 5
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
        switch result {
        case .success(let batch):
            handleSuccess(batch)
        case .failure:
            handleFailure(continuation: continuation, failures: failures)
        }
    }

    private func handleSuccess(_ batch: LiveChatBatch) {
        let gen = generation
        if !batch.messages.isEmpty {
            onMessages?(batch.messages)
        }
        guard gen == generation else {
            return
        }
        guard let next = batch.nextContinuation, !next.isEmpty else {
            finish(onEnded)
            return
        }
        // The pace YouTube asks for, kept within sane bounds.
        let delay = min(max(batch.pollIntervalSeconds, Self.minInterval), Self.maxInterval)
        schedule(after: delay) { [weak self] in
            self?.pollWhenActive(next, generation: gen)
        }
    }

    /// No requests while the app is in the background or locked.
    private func pollWhenActive(_ continuation: String, generation gen: Int) {
        guard gen == generation else {
            return
        }
        guard UIApplication.shared.applicationState == .active else {
            schedule(after: Self.minInterval) { [weak self] in
                self?.pollWhenActive(continuation, generation: gen)
            }
            return
        }
        poll(continuation, generation: gen, failures: 0)
    }

    private func handleFailure(continuation: String, failures: Int) {
        guard failures < Self.maxFailures else {
            finish(onFailed)
            return
        }
        let gen = generation
        // Same token again: a dropped connection loses nothing.
        schedule(after: 2) { [weak self] in
            self?.poll(continuation, generation: gen, failures: failures + 1)
        }
    }

    /// Stops, then tells the owner why — in that order, so a callback that
    /// starts a new poll is not torn down by the stop.
    private func finish(_ callback: (() -> Void)?) {
        stop()
        callback?()
    }

    private func schedule(after delay: TimeInterval, _ work: @escaping () -> Void) {
        let item = DispatchWorkItem(block: work)
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

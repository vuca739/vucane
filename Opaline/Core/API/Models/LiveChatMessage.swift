import Foundation

struct LiveChatMessage: Identifiable, Equatable {
    let id: String
    let author: String
    let message: String
    let timestampText: String?
    let badgeText: String?
    let isMemberOrMod: Bool
}

struct LiveChatBatch {
    let messages: [LiveChatMessage]
    let nextContinuation: String?
    let pollIntervalSeconds: TimeInterval
}

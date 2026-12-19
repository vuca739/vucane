import Foundation

/// One context directive emitted by a SABR UMP response.
struct SABRContextPart {
    let type: Int
    let payload: Data
}

/// The exact context values and unsent context types to echo in StreamerContext.
struct SABRContextSnapshot {
    let values: [Data]
    let unsentTypes: [Int]
}

/// Morphe's WebsiteStream keeps SABR contexts per stream and echoes them on
/// subsequent requests. Without this state, web/SABR sessions can answer with
/// policy/context updates but withhold media indefinitely.
final class SABRContextStore {
    private enum Part {
        static let update = 57
        static let sendingPolicy = 59
    }

    private enum Field {
        static let updateType = 1
        static let updateValue = 3
        static let sendByDefault = 4
        static let writePolicy = 5
        static let keepExisting = 2
        static let start = 1
        static let stop = 2
        static let discard = 3
    }

    private struct Context {
        var value: Data
        var shouldSend: Bool
    }

    private let lock = NSLock()
    private var contexts: [Int: Context] = [:]
    private var order: [Int] = []

    func snapshot() -> SABRContextSnapshot {
        lock.lock()
        defer { lock.unlock() }
        var values: [Data] = []
        var unsent: [Int] = []
        for type in order {
            guard let context = contexts[type] else { continue }
            if context.shouldSend {
                var message = Protobuf.int(1, type)
                message += Protobuf.bytes(2, context.value)
                values.append(message)
            } else {
                unsent.append(type)
            }
        }
        return SABRContextSnapshot(values: values, unsentTypes: unsent)
    }

    func reset() {
        lock.lock()
        contexts.removeAll()
        order.removeAll()
        lock.unlock()
    }

    func apply(_ parts: [SABRContextPart]) {
        guard !parts.isEmpty else {
            return
        }
        lock.lock()
        defer { lock.unlock() }
        for part in parts {
            switch part.type {
            case Part.update:
                applyUpdate(part.payload)
            case Part.sendingPolicy:
                applySendingPolicy(part.payload)
            default:
                continue
            }
        }
    }

    private func applyUpdate(_ payload: Data) {
        let fields = Protobuf.parse(payload)
        guard let type = fields.number(Field.updateType), type >= 0, type <= Int(Int32.max),
              let value = fields.data(Field.updateValue) else { return }
        let sendByDefault = (fields.number(Field.sendByDefault) ?? 0) != 0
        let writePolicy = fields.number(Field.writePolicy) ?? 0
        if contexts[type] != nil, writePolicy == Field.keepExisting {
            return
        }
        if contexts[type] == nil {
            order.append(type)
        }
        let shouldSend = contexts[type]?.shouldSend ?? sendByDefault
        contexts[type] = Context(value: value, shouldSend: shouldSend)
    }

    private func applySendingPolicy(_ payload: Data) {
        let fields = Protobuf.parse(payload)
        for field in [Field.start, Field.stop, Field.discard] {
            guard let entries = fields[field] else { continue }
            var types: [Int] = []
            for entry in entries {
                switch entry {
                case .number(let value):
                    if value >= 0, value <= Int(Int32.max) {
                        types.append(value)
                    }
                case .data(let packed):
                    var offset = 0
                    while offset < packed.count {
                        guard let (value, next) = Protobuf.readVarint(packed, offset),
                              value <= UInt64(Int32.max), next > offset else {
                            break
                        }
                        types.append(Int(value))
                        offset = next
                    }
                }
            }
            for type in types {
                applyPolicy(type: type, field: field)
            }
        }
    }

    private func applyPolicy(type: Int, field: Int) {
        if field == Field.discard {
            contexts.removeValue(forKey: type)
            order.removeAll { $0 == type }
        } else if var context = contexts[type] {
            context.shouldSend = field == Field.start
            contexts[type] = context
        }
    }
}

import Foundation
import BridgeCore
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Content revisions include edits, removals, ordering, pending sends, and read receipts.
final class TranscriptService: @unchecked Sendable {
    private struct Snapshot { let revision: String; let events: [[String: Any]]; let size: Int; let source: String? }
    private let lock = NSLock()
    private var snapshots: [String: Snapshot] = [:]
    private var order: [String] = []

    func cachedResponse(sessionID: String, source: String, revision: String?) -> [String: Any]? {
        lock.lock(); defer { lock.unlock() }
        guard let cached = snapshots[sessionID], cached.source == source else { return nil }
        if cached.revision == revision { return ["revision": cached.revision, "notModified": true] }
        return ["revision": cached.revision, "events": cached.events, "replaceEvents": true]
    }

    func response(sessionID: String, events: [[String: Any]], revision: String?, source: String? = nil) throws -> [String: Any] {
        let encoded = try JSONSerialization.data(withJSONObject: events, options: [.sortedKeys])
        let current = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
        lock.lock(); defer { lock.unlock() }
        let previous = snapshots[sessionID]
        defer {
            snapshots[sessionID] = Snapshot(revision: current, events: events, size: encoded.count, source: source)
            order.removeAll { $0 == sessionID }; order.append(sessionID)
            while order.count > 20 || snapshots.values.reduce(0, { $0 + $1.size }) > 64 * 1024 * 1024 {
                snapshots.removeValue(forKey: order.removeFirst())
            }
        }
        if revision == current { return ["revision": current, "notModified": true] }
        guard let revision, let previous, previous.revision == revision else {
            return ["revision": current, "events": events, "replaceEvents": true]
        }
        var old: [String: NSDictionary] = [:]
        for event in previous.events { if let id = event["id"] as? String { old[id] = event as NSDictionary } }
        let changed = events.filter { event in
            guard let id = event["id"] as? String else { return true }
            return old[id] != event as NSDictionary
        }
        return ["revision": current, "baseRevision": revision, "eventOrder": events.compactMap { $0["id"] as? String }, "events": changed]
    }
    enum WindowRequest: Equatable {
        case newest
        case older(beforeSequence: Int)
    }

    static func parseWindowRequest(_ object: [String: Any]) throws -> WindowRequest? {
        let rawTail = object["tail"]
        let hasTail = rawTail != nil && !(rawTail is NSNull)
        let rawBefore = object["before"]
        let hasBefore = rawBefore != nil && !(rawBefore is NSNull)
        guard hasTail || hasBefore else { return nil }
        if hasTail && hasBefore { throw BridgeError.invalid("tail and before cannot be combined.") }
        var tail = false
        if hasTail {
            guard let value = rawTail as? Bool else { throw BridgeError.invalid("tail must be a boolean.") }
            tail = value
        }
        if !tail && !hasBefore { return nil }
        if let revision = object["revision"], !(revision is NSNull) {
            throw BridgeError.invalid("revision cannot be combined with tail or before.")
        }
        if tail { return .newest }
        guard let cursor = rawBefore as? String, !cursor.isEmpty else {
            throw BridgeError.invalid("before must be a non-empty cursor string.")
        }
        return .older(beforeSequence: try beforeSequence(cursor: cursor))
    }

    static func windowRevision(source: String) -> String {
        let bytes = Data(source.utf8)
        return "w1:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func windowCursor(sequence: Int) throws -> String {
        guard sequence > 0 else { throw BridgeError.invalid("Invalid transcript cursor.") }
        return "seq:\(sequence)"
    }

    static func beforeSequence(cursor: String) throws -> Int {
        let prefix = "seq:"
        guard cursor.hasPrefix(prefix) else { throw BridgeError.invalid("Invalid transcript cursor.") }
        let digits = cursor.dropFirst(prefix.count)
        guard !digits.isEmpty,
              digits.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let value = Int(digits), value > 0,
              String(value) == String(digits) else {
            throw BridgeError.invalid("Invalid transcript cursor.")
        }
        return value
    }

    func windowResponse(events: [[String: Any]], revision: String, hasOlder: Bool, olderCursor: String?) throws -> [String: Any] {
        guard revision.hasPrefix("w1:") else { throw BridgeError.invalid("Invalid transcript window revision.") }
        if hasOlder {
            guard let olderCursor, !olderCursor.isEmpty else { throw BridgeError.invalid("Missing transcript window cursor.") }
        } else if olderCursor != nil {
            throw BridgeError.invalid("Unexpected transcript window cursor.")
        }
        var reply: [String: Any] = [
            "revision": revision,
            "events": events,
            "window": true,
            "hasOlder": hasOlder,
        ]
        if hasOlder, let olderCursor { reply["olderCursor"] = olderCursor }
        return reply
    }
}

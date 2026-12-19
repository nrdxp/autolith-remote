import Foundation

enum NativeTranscriptOperation {
    case insert(events: [[String: Any]])
    case append(id: String, offset: Int, text: String, retainFrom: Int?)
    case replace(removeIds: [String], events: [[String: Any]])
}

enum NativeLiveOutput {
    case ready([String: Any])
    case status([String: Any])
    case transcript(NativeTranscriptOperation)
    case resync(String)
}

private extension NativeValue {
    var isNilValue: Bool {
        if case .atom(let value) = self, value == "nil" { return true }
        if case .list(let values) = self, values.isEmpty { return true }
        return false
    }

    var textValue: String? {
        if let string = stringValue { return string }
        if let keyword = keywordValue { return keyword }
        return nil
    }
}

struct NativeStatusTranslator {
    let sessionID: String
    private(set) var title = "New session"
    private(set) var state = "idle"
    private(set) var workspace = ""
    private(set) var model = ""
    private(set) var permissions = "ask"
    private(set) var queued = 0
    private(set) var jobs = 0
    private(set) var effort: String?
    private var turnState = "idle"
    private var compacting = false

    init(sessionID: String, state fields: [String: NativeValue]) throws {
        self.sessionID = sessionID
        if let native = fields["session-id"]?.stringValue, native != sessionID {
            throw NativeProtocolError("Native state belongs to another session.")
        }
        try applyStorage(fields)
    }

    mutating func apply(_ fields: [String: NativeValue]) throws -> [String: Any] {
        try applyStorage(fields)
        return json
    }

    var json: [String: Any] {
        var value: [String: Any] = [
            "id": sessionID,
            "title": title.isEmpty ? "New session" : title,
            "state": state,
            "workspace": workspace,
            "model": model,
            "permissions": permissions,
            "queued": queued,
            "jobs": jobs,
        ]
        if let effort, !effort.isEmpty { value["effort"] = effort }
        return value
    }

    private mutating func applyStorage(_ fields: [String: NativeValue]) throws {
        if let value = fields["workspace"], !value.isNilValue {
            guard let text = value.textValue else { throw NativeProtocolError("Invalid native workspace.") }
            workspace = text
        }
        if let value = fields["title"], !value.isNilValue {
            guard let text = value.textValue else { throw NativeProtocolError("Invalid native title.") }
            title = text
        }
        if let value = fields["model"], !value.isNilValue {
            guard let text = value.textValue else { throw NativeProtocolError("Invalid native model.") }
            model = text
        }
        if let value = fields["effort"] {
            if value.isNilValue { effort = nil }
            else {
                guard let text = value.textValue else { throw NativeProtocolError("Invalid native effort.") }
                effort = text
            }
        }
        if let value = fields["permission-mode"], !value.isNilValue {
            guard let text = value.textValue else { throw NativeProtocolError("Invalid native permission mode.") }
            switch text.lowercased() {
            case "sandbox", "sandboxed": permissions = "sandboxed"
            case "full", "full-access": permissions = "full-access"
            case "auto": permissions = "auto"
            default: permissions = "ask"
            }
        }
        if let value = fields["live-job-count"], !value.isNilValue {
            guard let count = value.integerValue, count >= 0 else { throw NativeProtocolError("Invalid native live job count.") }
            jobs = count
        }
        if let value = fields["turn-state"], !value.isNilValue {
            guard let text = value.textValue else { throw NativeProtocolError("Invalid native turn state.") }
            turnState = text.lowercased()
        }
        if let value = fields["compacting-p"] {
            guard let flag = value.booleanValue else { throw NativeProtocolError("Invalid native compacting state.") }
            compacting = flag
        }
        if let value = fields["queue"] {
            if value.isNilValue {
                queued = 0
            } else {
                let queue = try value.propertyList()
                func count(_ key: String) throws -> Int {
                    guard let value = queue[key], !value.isNilValue else { return 0 }
                    guard let number = value.integerValue, number >= 0 else { throw NativeProtocolError("Invalid native queue count.") }
                    return number
                }
                queued = try count("queued") + count("steering")
            }
        }
        if turnState == "cancelling" {
            state = "cancelling"
        } else if turnState == "running" || compacting {
            state = "active"
        } else {
            state = "idle"
        }
    }
}

enum NativeTranscriptTranslator {
    static func operation(_ value: NativeValue) throws -> NativeTranscriptOperation? {
        let fields = try value.propertyList()
        guard let op = fields["op"]?.keywordValue else { throw NativeProtocolError("Native transcript operation is missing.") }
        switch op {
        case "insert":
            let events = try visibleEvents(fields["records"])
            return events.isEmpty ? nil : .insert(events: events)
        case "append":
            guard let idValue = fields["id"] else { throw NativeProtocolError("Native append is missing its id.") }
            let id = try identifier(idValue)
            guard let offset = fields["offset"]?.integerValue, offset >= 0 else {
                throw NativeProtocolError("Native append offset is invalid.")
            }
            guard let text = fields["text"]?.stringValue else {
                throw NativeProtocolError("Native append text is invalid.")
            }
            var retainFrom: Int?
            if let value = fields["retain-from"] {
                if value.isNilValue {
                    retainFrom = nil
                } else if let number = value.integerValue, number >= 0 {
                    retainFrom = number
                } else if value.atomValue == "18446744073709551615" {
                    retainFrom = nil
                } else {
                    throw NativeProtocolError("Native append retain-from is invalid.")
                }
            }
            return .append(id: id, offset: offset, text: text, retainFrom: retainFrom)
        case "replace":
            let removeValues = try array(fields["remove-ids"])
            let removeIds = try removeValues.map(identifier)
            let events = try visibleEvents(fields["records"])
            if removeIds.isEmpty && events.isEmpty { return nil }
            return .replace(removeIds: removeIds, events: events)
        default:
            throw NativeProtocolError("Unsupported native transcript operation.")
        }
    }

    static func identifier(_ value: NativeValue) throws -> String {
        guard case .list(let items) = value, let first = items.first, let tag = first.keywordValue else {
            throw NativeProtocolError("Invalid native identifier.")
        }
        switch tag {
        case "durable":
            guard items.count == 3, let sequence = items[2].integerValue, sequence >= 0 else {
                throw NativeProtocolError("Invalid native durable identifier.")
            }
            return String(sequence)
        case "volatile":
            guard items.count == 5,
                  let scope = items[1].textValue,
                  let generation = items[2].textValue,
                  let sequence = items[3].integerValue, sequence >= 0,
                  let ordinal = items[4].integerValue, ordinal >= 0 else {
                throw NativeProtocolError("Invalid native volatile identifier.")
            }
            return "v:" + [scope, generation, String(sequence), String(ordinal)].joined(separator: ":")
        default:
            throw NativeProtocolError("Unknown native identifier kind.")
        }
    }

    private static func visibleEvents(_ value: NativeValue?) throws -> [[String: Any]] {
        let records = try array(value)
        var events: [[String: Any]] = []
        for record in records {
            if let event = try event(record) { events.append(event) }
        }
        return events
    }

    private static func event(_ value: NativeValue) throws -> [String: Any]? {
        let fields = try value.propertyList()
        guard let kind = fields["kind"]?.keywordValue else {
            throw NativeProtocolError("Native record is missing its kind.")
        }
        if !["message", "tool-call", "tool-result"].contains(kind) { return nil }
        guard let identifierValue = fields["id"] else {
            throw NativeProtocolError("Native record is missing its identifier.")
        }
        let identifier = try identifier(identifierValue)
        let data: [String: NativeValue]
        if let dataValue = fields["data"] { data = try dataValue.propertyList() } else { data = [:] }

        func requiredString(_ key: String) throws -> String {
            guard let value = data[key], !value.isNilValue, let text = value.textValue else {
                throw NativeProtocolError("Native record is missing \(key).")
            }
            return text
        }

        var event: [String: Any] = ["id": identifier]
        switch kind {
        case "message":
            let role = try requiredString("role").lowercased()
            guard role == "user" || role == "assistant" else {
                throw NativeProtocolError("Native message role is invalid.")
            }
            event["role"] = role
            event["tool"] = ""
            event["text"] = data["text"]?.stringValue ?? ""
        case "tool-call":
            let name = data["name"]?.textValue ?? data["label"]?.textValue
            guard let name, !name.isEmpty else {
                throw NativeProtocolError("Native tool call is missing its name.")
            }
            event["role"] = "tool-call"
            event["tool"] = name
            guard let arguments = data["arguments"], !arguments.isNilValue else {
                throw NativeProtocolError("Native tool call is missing arguments.")
            }
            event["text"] = try structuredText(arguments)
        case "tool-result":
            let name = data["label"]?.textValue ?? data["name"]?.textValue
            guard let name, !name.isEmpty else {
                throw NativeProtocolError("Native tool result is missing its name.")
            }
            event["role"] = "tool-result"
            event["tool"] = name
            if let text = data["text"] {
                guard let string = text.stringValue else { throw NativeProtocolError("Native tool result text is invalid.") }
                event["text"] = string
            } else if let output = data["output"]?.stringValue {
                event["text"] = output
            } else {
                event["text"] = ""
            }
        default:
            return nil
        }
        if let time = fields["time"]?.integerValue {
            event["timestamp"] = time - 2_208_988_800
        }
        if fields["truncated-p"]?.booleanValue == true {
            event["clipped"] = true
        }
        return event
    }

    private static func structuredText(_ value: NativeValue) throws -> String {
        let object = try jsonValue(value)
        guard JSONSerialization.isValidJSONObject(object) || object is String || object is NSNumber || object is NSNull else {
            throw NativeProtocolError("Native tool arguments are not JSON values.")
        }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed, .sortedKeys])
        guard let text = String(data: data, encoding: .utf8) else {
            throw NativeProtocolError("Could not encode native tool arguments.")
        }
        return text
    }

    private static func jsonValue(_ value: NativeValue) throws -> Any {
        if case .list(let items) = value, let first = items.first, let tag = first.keywordValue {
            switch tag {
            case "object":
                var object: [String: Any] = [:]
                for member in items.dropFirst() {
                    guard case .list(let pair) = member, pair.count == 2, let key = pair[0].stringValue else {
                        throw NativeProtocolError("Invalid native JSON object member.")
                    }
                    guard object[key] == nil else { throw NativeProtocolError("Duplicate native JSON key.") }
                    object[key] = try jsonValue(pair[1])
                }
                return object
            case "array":
                return try items.dropFirst().map(jsonValue)
            case "null":
                guard items.count == 1 else { throw NativeProtocolError("Invalid native null value.") }
                return NSNull()
            default:
                break
            }
        }
        if let string = value.stringValue { return string }
        if let keyword = value.keywordValue {
            if keyword == "null" { return NSNull() }
            return keyword
        }
        if let flag = value.booleanValue { return flag }
        if let integer = value.integerValue { return integer }
        if let double = value.doubleValue { return double }
        if case .list(let items) = value {
            return try items.map(jsonValue)
        }
        throw NativeProtocolError("Unsupported native JSON value.")
    }

    private static func array(_ value: NativeValue?) throws -> [NativeValue] {
        guard let value, !value.isNilValue else { return [] }
        guard case .list(let items) = value else {
            throw NativeProtocolError("Expected a native list.")
        }
        return items
    }
}

final class NativeLiveStream {
    private let sessionID: String
    private let endpointProvider: () throws -> NativeEndpoint
    private let outputQueue: DispatchQueue
    private let onOutput: (NativeLiveOutput) -> Void
    private let onSetupFailure: (Error) -> Void
    private let receiveTimeout: TimeInterval
    private let workerQueue = DispatchQueue(label: "autolith.bridge.native-stream")
    private let lock = NSLock()
    private var connection: NativeConnection?
    private var stopped = false

    init(sessionID: String,
         endpointProvider: @escaping () throws -> NativeEndpoint,
         outputQueue: DispatchQueue,
         onOutput: @escaping (NativeLiveOutput) -> Void,
         onSetupFailure: @escaping (Error) -> Void,
         receiveTimeout: TimeInterval = 30) {
        self.sessionID = sessionID
        self.endpointProvider = endpointProvider
        self.outputQueue = outputQueue
        self.onOutput = onOutput
        self.onSetupFailure = onSetupFailure
        self.receiveTimeout = receiveTimeout
    }

    func start() {
        workerQueue.async { [weak self] in self?.run() }
    }

    func stop() {
        lock.lock()
        stopped = true
        let current = connection
        lock.unlock()
        current?.cancel()
    }

    private func isStopped() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    private func setConnection(_ value: NativeConnection?) {
        lock.lock()
        connection = value
        lock.unlock()
    }

    private func deliver(_ output: NativeLiveOutput) {
        outputQueue.async { [weak self] in
            guard let self, !self.isStopped() else { return }
            self.onOutput(output)
        }
    }

    private func failSetup(_ error: Error) {
        outputQueue.async { [weak self] in
            guard let self, !self.isStopped() else { return }
            self.onSetupFailure(error)
        }
    }

    private func run() {
        var active: NativeConnection?
        var ready = false
        do {
            let endpoint = try endpointProvider()
            if isStopped() { return }
            let conn = try NativeConnection(endpoint: endpoint)
            active = conn
            setConnection(conn)
            if isStopped() { conn.cancel(); return }

            try conn.send("(:hello :id 1 :versions (2) :capabilities nil)")
            let hello = try conn.receive(timeout: 5)
            let helloResult = try Self.result(from: hello, requestID: 1)
            guard helloResult["version"]?.integerValue == 2,
                  helloResult["server-id"]?.stringValue == endpoint.serverID else {
                throw NativeProtocolError("Unsupported native protocol version or server identity.")
            }

            let channel = NativeSExpression.encode(.string(sessionID))
            try conn.send("(:subscribe :id 2 :subscription-id \"1\" :channel-id \(channel) :topics (:state :transcript :work-started :work-finished :activities) :watches-p t)")
            let reply = try conn.receive(timeout: 5)
            let subscription = try Self.subscription(from: reply, sessionID: sessionID)
            var status = subscription.status
            var lastCursor = subscription.cursor
            ready = true
            deliver(.ready(status.json))

            while !isStopped() {
                let frame = try conn.receive(timeout: receiveTimeout)
                if isStopped() { break }
                let outcome = try Self.processEvent(frame,
                                                    sessionID: sessionID,
                                                    subscriptionID: "1",
                                                    epoch: subscription.epoch,
                                                    status: &status,
                                                    lastCursor: &lastCursor)
                if let output = outcome.output { deliver(output) }
                if outcome.close { break }
            }
        } catch {
            if !isStopped() {
                if ready {
                    let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    deliver(.resync(reason.isEmpty ? "resync-required" : reason))
                } else {
                    failSetup(error)
                }
            }
        }
        active?.cancel()
        active?.close()
        setConnection(nil)
    }

    static func result(from reply: NativeValue, requestID: Int) throws -> [String: NativeValue] {
        guard case .list(let items) = reply,
              let first = items.first, first.atomValue == ":reply" else {
            throw NativeProtocolError("Expected a native reply.")
        }
        let fields = try NativeValue.propertyList(Array(items.dropFirst()))
        guard fields["id"]?.integerValue == requestID else {
            throw NativeProtocolError("Native reply has the wrong identifier.")
        }
        if let error = fields["error"] {
            let errorFields = try? error.propertyList()
            let message = errorFields?["message"]?.stringValue ?? "Native request failed."
            throw NativeProtocolError(message)
        }
        guard let result = fields["result"] else {
            throw NativeProtocolError("Native reply is missing its result.")
        }
        return result.isNilValue ? [:] : try result.propertyList()
    }

    static func subscription(from reply: NativeValue, sessionID: String) throws -> (epoch: String, cursor: Int, status: NativeStatusTranslator) {
        let result = try Self.result(from: reply, requestID: 2)
        guard let epoch = result["epoch"]?.stringValue, !epoch.isEmpty,
              let cursor = result["cursor"]?.integerValue, cursor >= 0 else {
            throw NativeProtocolError("Native subscription reply is missing its cursor.")
        }
        guard let snapshot = result["snapshot"], !snapshot.isNilValue else {
            throw NativeProtocolError("Native subscription did not return a snapshot.")
        }
        let snapshotFields = try snapshot.propertyList()
        guard let state = snapshotFields["state"], !state.isNilValue else {
            throw NativeProtocolError("Native snapshot is missing its state.")
        }
        let status = try NativeStatusTranslator(sessionID: sessionID, state: try state.propertyList())
        return (epoch, cursor, status)
    }

    static func processEvent(_ value: NativeValue,
                             sessionID: String,
                             subscriptionID: String,
                             epoch: String,
                             status: inout NativeStatusTranslator,
                             lastCursor: inout Int) throws -> (output: NativeLiveOutput?, close: Bool) {
        guard case .list(let items) = value,
              let first = items.first, first.atomValue == ":event" else {
            throw NativeProtocolError("Expected a native event.")
        }
        let fields = try NativeValue.propertyList(Array(items.dropFirst()))
        guard fields["subscription-id"]?.stringValue == subscriptionID else {
            throw NativeProtocolError("Native event belongs to another subscription.")
        }
        guard fields["channel-id"]?.stringValue == sessionID else {
            throw NativeProtocolError("Native event belongs to another channel.")
        }
        guard fields["epoch"]?.stringValue == epoch else {
            throw NativeProtocolError("Native event epoch changed.")
        }
        guard let cursor = fields["cursor"]?.integerValue, cursor >= 0 else {
            throw NativeProtocolError("Native event cursor is invalid.")
        }
        guard cursor >= lastCursor else {
            throw NativeProtocolError("Native event cursor regressed.")
        }
        lastCursor = cursor
        guard let topic = fields["topic"]?.keywordValue else {
            throw NativeProtocolError("Native event topic is missing.")
        }
        guard let data = fields["data"] else {
            throw NativeProtocolError("Native event data is missing.")
        }
        switch topic {
        case "subscription-ready":
            return (nil, false)
        case "state":
            let json = try status.apply(try data.propertyList())
            return (.status(json), false)
        case "transcript":
            guard let operation = try NativeTranscriptTranslator.operation(data) else { return (nil, false) }
            return (.transcript(operation), false)
        case "subscription-closed":
            let reason = (try? data.propertyList())?["reason"].flatMap { $0.keywordValue ?? $0.stringValue } ?? "resync-required"
            return (.resync(reason), true)
        default:
            return (nil, false)
        }
    }
}

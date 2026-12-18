import XCTest
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import AutolithBridge

private struct TestFailure: Error {}

private final class LockedBox<Value> {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body(&value)
    }
}

private func native(_ text: String) throws -> NativeValue {
    try NativeSExpression.parse(Data(text.utf8))
}

private func closeSocket(_ fd: Int32) {
    #if canImport(Darwin)
    _ = Darwin.close(fd)
    #else
    _ = Glibc.close(fd)
    #endif
}

final class NativeLiveStreamTests: XCTestCase {
    func testSExpressionCodecAndBounds() throws {
        let value = try native("(:hello :id 1 :versions (2) :capabilities nil :text \"a\\\"b\\\\c\nü\" :MiXeD-Key :Some-Value)")
        guard case .list(let items) = value else { return XCTFail("Expected list") }
        let fields = try NativeValue.propertyList(Array(items.dropFirst()))
        XCTAssertEqual(fields["id"]?.integerValue, 1)
        XCTAssertEqual(fields["versions"]?.listValue?.first?.integerValue, 2)
        XCTAssertEqual(fields["capabilities"]?.booleanValue, false)
        XCTAssertEqual(fields["text"]?.stringValue, "a\"b\\c\nü")
        XCTAssertEqual(fields["mixed-key"]?.keywordValue, "some-value")

        XCTAssertThrowsError(try native("foo"))
        XCTAssertThrowsError(try native("(:key :bad*name)"))
        XCTAssertThrowsError(try native("(:key \"bad\\escape\")"))
        XCTAssertThrowsError(try NativeSExpression.parse(Data([0xff, 0xfe])))
        XCTAssertThrowsError(try native("(:a 1 :a 2)").propertyList())
        XCTAssertThrowsError(try NativeFrame.encode(""))

        let deep = String(repeating: "(", count: 70) + String(repeating: ")", count: 70)
        XCTAssertThrowsError(try native(deep))
    }

    func testStatusTranslationAndPartialMerge() throws {
        let initial = try NativeStatusTranslator(
            sessionID: "s",
            state: try native("(:session-id \"s\" :title \"T\" :workspace \"/w\" :model \"m\" :effort \"high\" :permission-mode :sandboxed :turn-state :running :live-job-count 2 :queue (:queued 1 :steering 1))").propertyList()
        )
        XCTAssertEqual(initial.json["id"] as? String, "s")
        XCTAssertEqual(initial.json["title"] as? String, "T")
        XCTAssertEqual(initial.json["state"] as? String, "active")
        XCTAssertEqual(initial.json["permissions"] as? String, "sandboxed")
        XCTAssertEqual(initial.json["queued"] as? Int, 2)
        XCTAssertEqual(initial.json["jobs"] as? Int, 2)
        XCTAssertEqual(initial.json["effort"] as? String, "high")

        var translated = initial
        let partial = try translated.apply(try native("(:queue (:queued 0 :steering 0) :turn-state :idle :live-job-count 0)").propertyList())
        XCTAssertEqual(partial["state"] as? String, "idle")
        XCTAssertEqual(partial["queued"] as? Int, 0)
        XCTAssertEqual(partial["jobs"] as? Int, 0)
        XCTAssertEqual(partial["title"] as? String, "T")
        XCTAssertEqual(partial["workspace"] as? String, "/w")

        let cancelling = try translated.apply(try native("(:turn-state :cancelling)").propertyList())
        XCTAssertEqual(cancelling["state"] as? String, "cancelling")

        XCTAssertThrowsError(try NativeStatusTranslator(sessionID: "s", state: try native("(:session-id \"other\")").propertyList()))
        XCTAssertThrowsError(try translated.apply(try native("(:queue (:queued -1))").propertyList()))
    }

    func testTranscriptTranslationsAndFiltering() throws {
        let insert = try NativeTranscriptTranslator.operation(try native("""
            (:op :insert :records (
              (:id (:durable "scope" 12) :kind :message :time 4000000000 :data (:role :assistant :text "hello"))
              (:id (:durable "scope" 13) :kind :thought :data (:text "hidden"))
              (:id (:volatile "scope" "g1" 7 2) :kind :tool-call :time 4000000001 :data (:name "shell.run" :arguments (:object ("command" "echo hi") ("lines" (:array 1 2)))))
              (:id (:durable "scope" 14) :kind :tool-result :time 4000000002 :truncated-p t :data (:label "Shell" :name "shell.run" :text "ok" :status :ok))
            ))
            """))
        guard case .insert(let events)? = insert else { return XCTFail("Expected insert") }
        XCTAssertEqual(events.count, 3)
        XCTAssertEqual(events[0]["id"] as? String, "12")
        XCTAssertEqual(events[0]["role"] as? String, "assistant")
        XCTAssertEqual(events[0]["text"] as? String, "hello")
        XCTAssertEqual(events[0]["timestamp"] as? Int, 4_000_000_000 - 2_208_988_800)
        XCTAssertEqual(events[1]["id"] as? String, "v:scope:g1:7:2")
        XCTAssertEqual(events[1]["role"] as? String, "tool-call")
        XCTAssertEqual(events[1]["tool"] as? String, "shell.run")
        XCTAssertEqual(events[1]["text"] as? String, #"{"command":"echo hi","lines":[1,2]}"#)
        XCTAssertEqual(events[2]["id"] as? String, "14")
        XCTAssertEqual(events[2]["role"] as? String, "tool-result")
        XCTAssertEqual(events[2]["tool"] as? String, "Shell")
        XCTAssertEqual(events[2]["clipped"] as? Bool, true)

        let hidden = try NativeTranscriptTranslator.operation(try native(#"(:op :insert :records ((:id (:durable "s" 1) :kind :notice :data (:text "hidden"))))"#))
        XCTAssertNil(hidden)

        let append = try NativeTranscriptTranslator.operation(try native(#"(:op :append :id (:volatile "scope" "g1" 7 2) :offset 5 :text " more" :retain-from 2)"#))
        guard case .append(let id, let offset, let text, let retainFrom)? = append else { return XCTFail("Expected append") }
        XCTAssertEqual(id, "v:scope:g1:7:2")
        XCTAssertEqual(offset, 5)
        XCTAssertEqual(text, " more")
        XCTAssertEqual(retainFrom, 2)

        let replace = try NativeTranscriptTranslator.operation(try native(#"(:op :replace :remove-ids ((:durable "scope" 14) (:volatile "scope" "g1" 7 2)) :records ((:id (:durable "scope" 15) :kind :message :data (:role :user :text "new"))))"#))
        guard case .replace(let removeIds, let replacement)? = replace else { return XCTFail("Expected replace") }
        XCTAssertEqual(removeIds, ["14", "v:scope:g1:7:2"])
        XCTAssertEqual(replacement.count, 1)
        XCTAssertEqual(replacement[0]["role"] as? String, "user")

        XCTAssertThrowsError(try NativeTranscriptTranslator.operation(try native(#"(:op :insert :records ((:id (:durable "scope" 1) :kind :tool-call :data (:name "x"))))"#)))
        XCTAssertThrowsError(try NativeTranscriptTranslator.operation(try native(#"(:op :append :id (:durable "scope" 1) :offset -1 :text "")"#)))
    }

    func testLiveStreamAgainstFakeNativeServer() throws {
        let requests = LockedBox<[NativeValue]>([])
        let server = try FakeNativeServer { fd in
            do {
                let hello = try NativeFrame.read(fd: fd, timeout: 5)
                requests.withLock { $0.append(hello) }
                try NativeFrame.write(fd: fd, text: #"(:reply :id 1 :result (:server-id "w1" :connection-id "c1" :version 2 :server-version "0.77.0" :capabilities nil :methods nil :interaction-types nil :operation-scope "s" :operation-counter 0 :limits nil))"#, socket: true)

                let subscribe = try NativeFrame.read(fd: fd, timeout: 5)
                requests.withLock { $0.append(subscribe) }
                try NativeFrame.write(fd: fd, text: #"(:reply :id 2 :result (:status :fresh :epoch "e1" :cursor 10 :snapshot (:state (:session-id "s" :title "Session" :workspace "/work" :model "m1" :effort "high" :permission-mode :full-access :turn-state :running :live-job-count 1 :queue (:queued 2 :steering 1)) :history (:records nil :more-p nil)) :record-sequence 1 :judgments nil))"#, socket: true)
                try NativeFrame.write(fd: fd, text: #"(:event :subscription-id "1" :channel-id "s" :epoch "e1" :cursor 10 :topic :subscription-ready :data nil)"#, socket: true)
                try NativeFrame.write(fd: fd, text: #"(:event :subscription-id "1" :channel-id "s" :epoch "e1" :cursor 12 :topic :state :data (:title "Updated" :queue (:queued 0 :steering 0) :turn-state :idle :live-job-count 0))"#, socket: true)
                try NativeFrame.write(fd: fd, text: #"(:event :subscription-id "1" :channel-id "s" :epoch "e1" :cursor 13 :topic :transcript :data (:op :insert :records ((:id (:durable "scope" 12) :kind :message :time 4000000000 :data (:role :assistant :text "hello")))))"#, socket: true)
                try NativeFrame.write(fd: fd, text: #"(:event :subscription-id "1" :channel-id "s" :epoch "e1" :cursor 14 :topic :transcript :data (:op :append :id (:volatile "scope" "g1" 7 2) :offset 0 :text "more" :retain-from 1))"#, socket: true)
                try NativeFrame.write(fd: fd, text: #"(:event :subscription-id "1" :channel-id "s" :epoch "e1" :cursor 15 :topic :transcript :data (:op :replace :remove-ids ((:durable "scope" 12)) :records ((:id (:durable "scope" 13) :kind :message :time 4000000001 :data (:role :user :text "replaced")))))"#, socket: true)
                try NativeFrame.write(fd: fd, text: #"(:event :subscription-id "1" :channel-id "s" :epoch "e1" :cursor 16 :topic :subscription-closed :data (:reason :slow-consumer))"#, socket: true)
                Thread.sleep(forTimeInterval: 0.5)
            } catch {
                XCTFail("Fake native server failed: \(error)")
            }
        }

        let outputs = LockedBox<[NativeLiveOutput]>([])
        let failures = LockedBox<[Error]>([])
        let expectation = expectation(description: "native live outputs")
        expectation.expectedFulfillmentCount = 6
        let outputQueue = DispatchQueue(label: "native-live-test")
        let stream = NativeLiveStream(
            sessionID: "s",
            endpointProvider: { NativeEndpoint(host: "127.0.0.1", port: Int(server.port), serverID: "w1") },
            outputQueue: outputQueue,
            onOutput: { output in
                outputs.withLock { $0.append(output) }
                expectation.fulfill()
            },
            onSetupFailure: { error in
                failures.withLock { $0.append(error) }
                XCTFail("Unexpected setup failure: \(error)")
            }
        )
        stream.start()
        waitForExpectations(timeout: 8)
        stream.stop()

        XCTAssertTrue(failures.withLock { $0.isEmpty })
        let captured = outputs.withLock { $0 }
        XCTAssertEqual(captured.count, 6)
        guard case .ready(let firstStatus) = captured[0] else { return XCTFail("Expected ready") }
        XCTAssertEqual(firstStatus["id"] as? String, "s")
        XCTAssertEqual(firstStatus["state"] as? String, "active")
        XCTAssertEqual(firstStatus["permissions"] as? String, "full-access")
        XCTAssertEqual(firstStatus["queued"] as? Int, 3)
        XCTAssertEqual(firstStatus["jobs"] as? Int, 1)

        guard case .status(let status) = captured[1] else { return XCTFail("Expected status") }
        XCTAssertEqual(status["title"] as? String, "Updated")
        XCTAssertEqual(status["state"] as? String, "idle")
        XCTAssertEqual(status["workspace"] as? String, "/work")

        guard case .transcript(.insert(let events)) = captured[2] else { return XCTFail("Expected insert") }
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0]["id"] as? String, "12")
        XCTAssertEqual(events[0]["text"] as? String, "hello")

        guard case .transcript(.append(let id, let offset, let text, let retainFrom)) = captured[3] else { return XCTFail("Expected append") }
        XCTAssertEqual(id, "v:scope:g1:7:2")
        XCTAssertEqual(offset, 0)
        XCTAssertEqual(text, "more")
        XCTAssertEqual(retainFrom, 1)

        guard case .transcript(.replace(let removeIds, let replacement)) = captured[4] else { return XCTFail("Expected replace") }
        XCTAssertEqual(removeIds, ["12"])
        XCTAssertEqual(replacement.first?["id"] as? String, "13")

        guard case .resync(let reason) = captured[5] else { return XCTFail("Expected resync") }
        XCTAssertEqual(reason, "slow-consumer")

        let frames = requests.withLock { $0 }
        XCTAssertEqual(frames.count, 2)
        guard case .list(let helloItems) = frames[0], case .list(let subscribeItems) = frames[1] else {
            return XCTFail("Expected native request lists")
        }
        XCTAssertEqual(helloItems.first?.atomValue, ":hello")
        XCTAssertEqual(subscribeItems.first?.atomValue, ":subscribe")
        let subscribeFields = try NativeValue.propertyList(Array(subscribeItems.dropFirst()))
        XCTAssertEqual(subscribeFields["channel-id"]?.stringValue, "s")
        XCTAssertEqual(subscribeFields["watches-p"]?.booleanValue, true)
        XCTAssertEqual(subscribeFields["topics"]?.listValue?.compactMap(\.keywordValue), ["state", "transcript", "work-started", "work-finished", "activities"])
    }

    func testSetupFailureFallsBack() {
        let expectation = expectation(description: "setup failure")
        let outputQueue = DispatchQueue(label: "native-live-failure-test")
        let stream = NativeLiveStream(
            sessionID: "s",
            endpointProvider: { throw NativeProtocolError("native unavailable") },
            outputQueue: outputQueue,
            onOutput: { _ in XCTFail("No output expected on setup failure") },
            onSetupFailure: { error in
                XCTAssertEqual(error.localizedDescription, "native unavailable")
                expectation.fulfill()
            }
        )
        stream.start()
        waitForExpectations(timeout: 3)
    }

    func testSubscriptionNegotiationValidation() throws {
        XCTAssertNoThrow(try EventStream.subscription(#"{"operation":"subscribe","id":"s","liveTranscriptVersion":1}"#))
        XCTAssertThrowsError(try EventStream.subscription(#"{"operation":"subscribe","id":"s","liveTranscriptVersion":2}"#))
        XCTAssertThrowsError(try EventStream.subscription(#"{"operation":"subscribe","id":"s","liveTranscriptVersion":true}"#))
        XCTAssertThrowsError(try EventStream.subscription(#"{"operation":"subscribe","id":"s","liveTranscriptVersion":"1"}"#))
    }
    func testPostReadyConnectionFailureEmitsResync() throws {
        let server = try FakeNativeServer { fd in
            do {
                _ = try NativeFrame.read(fd: fd, timeout: 5)
                try NativeFrame.write(fd: fd, text: #"(:reply :id 1 :result (:server-id "w1" :connection-id "c1" :version 2 :server-version "0.77.0" :capabilities nil :methods nil :interaction-types nil :operation-scope "s" :operation-counter 0 :limits nil))"#, socket: true)
                _ = try NativeFrame.read(fd: fd, timeout: 5)
                try NativeFrame.write(fd: fd, text: #"(:reply :id 2 :result (:status :fresh :epoch "e1" :cursor 10 :snapshot (:state (:session-id "s" :title "Session" :workspace "/work" :model "m1" :effort "high" :permission-mode :full-access :turn-state :running :live-job-count 0 :queue (:queued 0 :steering 0)) :history (:records nil :more-p nil)) :record-sequence 1 :judgments nil))"#, socket: true)
                try NativeFrame.write(fd: fd, text: #"(:event :subscription-id "1" :channel-id "s" :epoch "e1" :cursor 10 :topic :subscription-ready :data nil)"#, socket: true)
            } catch {
                XCTFail("Fake native server failed: \(error)")
            }
        }
        let outputs = LockedBox<[NativeLiveOutput]>([])
        let failures = LockedBox<[Error]>([])
        let expectation = expectation(description: "post-ready connection failure")
        expectation.expectedFulfillmentCount = 2
        let stream = NativeLiveStream(
            sessionID: "s",
            endpointProvider: { NativeEndpoint(host: "127.0.0.1", port: Int(server.port), serverID: "w1") },
            outputQueue: DispatchQueue(label: "native-live-connection-failure-test"),
            onOutput: { output in
                outputs.withLock { $0.append(output) }
                expectation.fulfill()
            },
            onSetupFailure: { error in
                failures.withLock { $0.append(error) }
                XCTFail("Unexpected setup failure: \(error)")
            }
        )
        stream.start()
        waitForExpectations(timeout: 3)
        stream.stop()
        XCTAssertTrue(failures.withLock { $0.isEmpty })
        let captured = outputs.withLock { $0 }
        guard case .ready = captured[0] else { return XCTFail("Expected ready") }
        guard case .resync(let reason) = captured[1] else { return XCTFail("Expected resync after connection failure") }
        XCTAssertTrue(reason.contains("closed"), reason)
    }

    func testReceiveTimeoutAfterReadyEmitsResync() throws {
        let server = try FakeNativeServer { fd in
            do {
                _ = try NativeFrame.read(fd: fd, timeout: 5)
                try NativeFrame.write(fd: fd, text: #"(:reply :id 1 :result (:server-id "w1" :connection-id "c1" :version 2 :server-version "0.77.0" :capabilities nil :methods nil :interaction-types nil :operation-scope "s" :operation-counter 0 :limits nil))"#, socket: true)
                _ = try NativeFrame.read(fd: fd, timeout: 5)
                try NativeFrame.write(fd: fd, text: #"(:reply :id 2 :result (:status :fresh :epoch "e1" :cursor 10 :snapshot (:state (:session-id "s" :title "Session" :workspace "/work" :model "m1" :effort "high" :permission-mode :full-access :turn-state :running :live-job-count 0 :queue (:queued 0 :steering 0)) :history (:records nil :more-p nil)) :record-sequence 1 :judgments nil))"#, socket: true)
                try NativeFrame.write(fd: fd, text: #"(:event :subscription-id "1" :channel-id "s" :epoch "e1" :cursor 10 :topic :subscription-ready :data nil)"#, socket: true)
                Thread.sleep(forTimeInterval: 0.5)
            } catch {
                XCTFail("Fake native server failed: \(error)")
            }
        }
        let outputs = LockedBox<[NativeLiveOutput]>([])
        let failures = LockedBox<[Error]>([])
        let expectation = expectation(description: "receive timeout resync")
        expectation.expectedFulfillmentCount = 2
        let stream = NativeLiveStream(
            sessionID: "s",
            endpointProvider: { NativeEndpoint(host: "127.0.0.1", port: Int(server.port), serverID: "w1") },
            outputQueue: DispatchQueue(label: "native-live-timeout-test"),
            onOutput: { output in
                outputs.withLock { $0.append(output) }
                expectation.fulfill()
            },
            onSetupFailure: { error in
                failures.withLock { $0.append(error) }
                XCTFail("Unexpected setup failure: \(error)")
            },
            receiveTimeout: 0.15
        )
        stream.start()
        waitForExpectations(timeout: 3)
        stream.stop()
        XCTAssertTrue(failures.withLock { $0.isEmpty })
        let captured = outputs.withLock { $0 }
        guard case .ready = captured[0] else { return XCTFail("Expected ready") }
        guard case .resync(let reason) = captured[1] else { return XCTFail("Expected resync after timeout") }
        XCTAssertTrue(reason.contains("timed out"), reason)
    }

    func testProcessEventRejectsEpochChangeAndCursorRegression() throws {
        var status = try NativeStatusTranslator(
            sessionID: "s",
            state: try native("(:session-id \"s\" :title \"T\" :workspace \"/w\" :model \"m\" :effort \"high\" :permission-mode :sandboxed :turn-state :running :live-job-count 0 :queue (:queued 0 :steering 0))").propertyList()
        )
        var cursor = 10
        let statusEvent = try native("(:event :subscription-id \"1\" :channel-id \"s\" :epoch \"e1\" :cursor 11 :topic :state :data (:title \"Changed\"))")
        let accepted = try NativeLiveStream.processEvent(statusEvent, sessionID: "s", subscriptionID: "1", epoch: "e1", status: &status, lastCursor: &cursor)
        XCTAssertNotNil(accepted.output)
        XCTAssertEqual(cursor, 11)
        let changedEpoch = try native("(:event :subscription-id \"1\" :channel-id \"s\" :epoch \"e2\" :cursor 12 :topic :state :data (:title \"Changed\"))")
        XCTAssertThrowsError(try NativeLiveStream.processEvent(changedEpoch, sessionID: "s", subscriptionID: "1", epoch: "e1", status: &status, lastCursor: &cursor))
        let regressed = try native("(:event :subscription-id \"1\" :channel-id \"s\" :epoch \"e1\" :cursor 10 :topic :state :data (:title \"Changed\"))")
        XCTAssertThrowsError(try NativeLiveStream.processEvent(regressed, sessionID: "s", subscriptionID: "1", epoch: "e1", status: &status, lastCursor: &cursor))
    }
}

final class FakeNativeServer {
    let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var listenerClosed = false

    init(handler: @escaping (Int32) -> Void) throws {
        var address = sockaddr_in()
        #if canImport(Darwin)
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #else
        let descriptor = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard descriptor >= 0 else { throw TestFailure() }
        var enabled: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &enabled, socklen_t(MemoryLayout<Int32>.size))
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Darwin)
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                Glibc.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        guard bound == 0, listen(descriptor, 1) == 0 else {
            closeSocket(descriptor)
            throw TestFailure()
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Darwin)
                Darwin.getsockname(descriptor, $0, &length)
                #else
                Glibc.getsockname(descriptor, $0, &length)
                #endif
            }
        }
        guard named == 0 else {
            closeSocket(descriptor)
            throw TestFailure()
        }
        listener = descriptor
        port = UInt16(bigEndian: address.sin_port)
        DispatchQueue.global().async { [weak self] in
            let client = accept(descriptor, nil, nil)
            if client >= 0 {
                handler(client)
                closeSocket(client)
            }
            self?.close()
        }
    }

    deinit { close() }

    private func close() {
        lock.lock()
        let shouldClose = !listenerClosed
        listenerClosed = true
        lock.unlock()
        if shouldClose { closeSocket(listener) }
    }
}

import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct NativeProtocolError: Error, LocalizedError {
    let message: String

    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// One value in the native client protocol's bounded S-expression subset.
indirect enum NativeValue: Equatable {
    case atom(String)
    case string(String)
    case list([NativeValue])

    var atomValue: String? {
        if case .atom(let value) = self { return value }
        return nil
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var listValue: [NativeValue]? {
        if case .list(let value) = self { return value }
        return nil
    }

    var keywordValue: String? {
        guard let atom = atomValue, atom.hasPrefix(":"), atom.count > 1 else { return nil }
        return String(atom.dropFirst())
    }

    var booleanValue: Bool? {
        if case .atom(let value) = self {
            if value == "t" { return true }
            if value == "nil" { return false }
        }
        if case .list(let values) = self, values.isEmpty { return false }
        return nil
    }

    var integerValue: Int? {
        guard let atom = atomValue else { return nil }
        return Int(atom)
    }

    var doubleValue: Double? {
        guard let atom = atomValue else { return nil }
        if let value = Int(atom) { return Double(value) }
        if let value = Double(atom) { return value }
        let parts = atom.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count == 2, let numerator = Double(parts[0]), let denominator = Double(parts[1]), denominator != 0 {
            return numerator / denominator
        }
        return nil
    }

    static func propertyList(_ items: [NativeValue]) throws -> [String: NativeValue] {
        guard items.count % 2 == 0 else { throw NativeProtocolError("Expected a property list.") }
        var result: [String: NativeValue] = [:]
        var index = 0
        while index < items.count {
            guard let key = items[index].keywordValue else {
                throw NativeProtocolError("Property list keys must be keywords.")
            }
            guard result[key] == nil else { throw NativeProtocolError("Duplicate property key.") }
            result[key] = items[index + 1]
            index += 2
        }
        return result
    }

    func propertyList() throws -> [String: NativeValue] {
        if case .atom(let value) = self, value == "nil" { return [:] }
        guard case .list(let items) = self else { throw NativeProtocolError("Expected a property list.") }
        return try NativeValue.propertyList(items)
    }

    static func fromPropertyList(_ fields: [String: NativeValue]) -> NativeValue {
        var items: [NativeValue] = []
        for key in fields.keys.sorted() {
            items.append(.atom(":" + key))
            items.append(fields[key]!)
        }
        return .list(items)
    }
}

enum NativeSExpression {
    static let maximumFrameBytes = 8_388_608
    static let maximumValues = 262_144
    static let maximumDepth = 64

    static func parse(_ data: Data) throws -> NativeValue {
        guard !data.isEmpty, data.count <= maximumFrameBytes else {
            throw NativeProtocolError("Invalid native frame size.")
        }
        guard String(data: data, encoding: .utf8) != nil else {
            throw NativeProtocolError("Native frame is not valid UTF-8.")
        }
        var parser = Parser(bytes: [UInt8](data))
        let value = try parser.document()
        guard value.listValue != nil else { throw NativeProtocolError("Native frame is not a proper list.") }
        return value
    }

    static func encode(_ value: NativeValue) -> String {
        switch value {
        case .atom(let value): return value
        case .string(let value):
            return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        case .list(let values):
            return "(" + values.map(encode).joined(separator: " ") + ")"
        }
    }

    private static func isNumberToken(_ text: String) -> Bool {
        let chars = Array(text)
        guard !chars.isEmpty else { return false }
        func isDigit(_ character: Character) -> Bool { character >= "0" && character <= "9" }
        var index = 0
        if chars[index] == "+" || chars[index] == "-" { index += 1 }
        let integerStart = index
        while index < chars.count && isDigit(chars[index]) { index += 1 }
        let integerDigits = index - integerStart
        if index < chars.count && chars[index] == "/" {
            guard integerDigits > 0 else { return false }
            index += 1
            let denominatorStart = index
            while index < chars.count && isDigit(chars[index]) { index += 1 }
            guard index > denominatorStart,
                  let denominator = Int(String(chars[denominatorStart..<index])), denominator > 0 else { return false }
            return index == chars.count
        }
        if index < chars.count && chars[index] == "." {
            index += 1
            let fractionStart = index
            while index < chars.count && isDigit(chars[index]) { index += 1 }
            guard integerDigits > 0 || index > fractionStart else { return false }
        } else {
            guard integerDigits > 0 else { return false }
        }
        if index < chars.count && "esfdl".contains(chars[index]) {
            index += 1
            if index < chars.count && (chars[index] == "+" || chars[index] == "-") { index += 1 }
            let exponentStart = index
            while index < chars.count && isDigit(chars[index]) { index += 1 }
            guard index > exponentStart else { return false }
        }
        return index == chars.count
    }

    private struct Parser {
        let bytes: [UInt8]
        var index = 0
        var values = 0

        mutating func document() throws -> NativeValue {
            whitespace()
            guard index < bytes.count else { throw NativeProtocolError("Empty native frame.") }
            let value = try parseValue(depth: 0)
            whitespace()
            guard index == bytes.count else { throw NativeProtocolError("Trailing native frame values.") }
            return value
        }

        private mutating func whitespace() {
            while index < bytes.count, [0x20, 0x09, 0x0d, 0x0a].contains(bytes[index]) { index += 1 }
        }

        private mutating func parseValue(depth: Int) throws -> NativeValue {
            values += 1
            guard values <= maximumValues else { throw NativeProtocolError("Native frame has too many values.") }
            guard depth <= maximumDepth else { throw NativeProtocolError("Native frame is too deeply nested.") }
            guard index < bytes.count else { throw NativeProtocolError("Unexpected native frame end.") }
            let byte = bytes[index]
            if byte == 0x28 {
                index += 1
                var items: [NativeValue] = []
                while true {
                    whitespace()
                    guard index < bytes.count else { throw NativeProtocolError("Unclosed native list.") }
                    if bytes[index] == 0x29 {
                        index += 1
                        return items.isEmpty ? .atom("nil") : .list(items)
                    }
                    items.append(try parseValue(depth: depth + 1))
                }
            }
            if byte == 0x29 { throw NativeProtocolError("Unexpected close parenthesis.") }
            if byte == 0x22 { return try parseString() }
            return try parseAtom()
        }

        private mutating func parseString() throws -> NativeValue {
            index += 1
            var value: [UInt8] = []
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                if byte == 0x22 {
                    return .string(String(decoding: value, as: UTF8.self))
                }
                if byte == 0x5c {
                    guard index < bytes.count else { throw NativeProtocolError("Unclosed native string.") }
                    let escaped = bytes[index]
                    index += 1
                    guard escaped == 0x22 || escaped == 0x5c else {
                        throw NativeProtocolError("Invalid native string escape.")
                    }
                    value.append(escaped)
                } else {
                    value.append(byte)
                }
            }
            throw NativeProtocolError("Unclosed native string.")
        }

        private mutating func parseAtom() throws -> NativeValue {
            let start = index
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x28 || byte == 0x29 || byte == 0x20 || byte == 0x09 || byte == 0x0d || byte == 0x0a { break }
                index += 1
            }
            guard index > start else { throw NativeProtocolError("Invalid native atom.") }
            guard let raw = String(bytes: bytes[start..<index], encoding: .utf8),
                  !raw.isEmpty,
                  raw.unicodeScalars.allSatisfy({ $0.value < 128 }) else {
                throw NativeProtocolError("Invalid native atom.")
            }
            let lower = raw.lowercased()
            if lower.hasPrefix(":") {
                let name = lower.dropFirst()
                guard !name.isEmpty, name.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "-" }) else {
                    throw NativeProtocolError("Invalid native keyword.")
                }
                return .atom(lower)
            }
            if lower == "t" || lower == "nil" { return .atom(lower) }
            guard NativeSExpression.isNumberToken(lower) else {
                throw NativeProtocolError("Unsupported native atom.")
            }
            return .atom(lower)
        }
    }
}

enum NativeFrame {
    static let headerBytes = 4

    static func encode(_ text: String) throws -> Data {
        let body = Data(text.utf8)
        guard body.count >= 1, body.count <= NativeSExpression.maximumFrameBytes else {
            throw NativeProtocolError("Native frame exceeds bounds.")
        }
        var frame = Data([
            UInt8((body.count >> 24) & 0xff),
            UInt8((body.count >> 16) & 0xff),
            UInt8((body.count >> 8) & 0xff),
            UInt8(body.count & 0xff),
        ])
        frame.append(body)
        return frame
    }

    static func write(fd: Int32, text: String, socket: Bool) throws {
        try writeAll(fd: fd, data: try encode(text), socket: socket)
    }

    static func read(fd: Int32, timeout: TimeInterval?) throws -> NativeValue {
        let header = [UInt8](try readExactly(fd: fd, count: headerBytes, timeout: timeout))
        let length = header.reduce(0) { $0 * 256 + Int($1) }
        guard length >= 1, length <= NativeSExpression.maximumFrameBytes else {
            throw NativeProtocolError("Invalid native frame length.")
        }
        let payload = try readExactly(fd: fd, count: length, timeout: timeout)
        return try NativeSExpression.parse(payload)
    }

    static func writeAll(fd: Int32, data: Data, socket: Bool) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < data.count {
                let remaining = data.count - offset
                let count: Int
                #if canImport(Darwin)
                if socket {
                    count = Darwin.send(fd, raw.baseAddress!.advanced(by: offset), remaining, 0)
                } else {
                    count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), remaining)
                }
                #else
                if socket {
                    count = Glibc.send(fd, raw.baseAddress!.advanced(by: offset), remaining, Int32(MSG_NOSIGNAL))
                } else {
                    count = Glibc.write(fd, raw.baseAddress!.advanced(by: offset), remaining)
                }
                #endif
                if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard count > 0 else { throw NativeProtocolError("Native connection write failed.") }
                offset += count
            }
        }
    }

    static func readExactly(fd: Int32, count: Int, timeout: TimeInterval?) throws -> Data {
        var data = Data(count: count)
        var offset = 0
        try data.withUnsafeMutableBytes { raw in
            while offset < count {
                try waitReadable(fd: fd, timeout: timeout)
                let received: Int
                #if canImport(Darwin)
                received = Darwin.read(fd, raw.baseAddress!.advanced(by: offset), count - offset)
                #else
                received = Glibc.read(fd, raw.baseAddress!.advanced(by: offset), count - offset)
                #endif
                if received < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard received > 0 else { throw NativeProtocolError("Native connection closed.") }
                offset += received
            }
        }
        return data
    }

    private static func waitReadable(fd: Int32, timeout: TimeInterval?) throws {
        guard let timeout else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw NativeProtocolError("Native connection timed out.") }
            var entry = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let result = poll(&entry, 1, Int32(min(remaining * 1000, 50)))
            if result < 0 && errno == EINTR { continue }
            guard result >= 0 else { throw NativeProtocolError("Native socket poll failed.") }
            if result > 0 { return }
        }
    }
}

struct NativeEndpoint: Equatable {
    let host: String
    let port: Int
    let serverID: String
}

enum NativeEndpointProvider {
    static func endpoint(environment: [String: String] = ProcessInfo.processInfo.environment,
                         executable: String = Bundle.main.executablePath ?? CommandLine.arguments[0]) throws -> NativeEndpoint {
        if let override = environment["AUTOLITH_NATIVE_ENDPOINT"], !override.isEmpty {
            let parts = override.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, !parts[0].isEmpty, let port = Int(parts[1]), (1...65535).contains(port), !parts[2].isEmpty else {
                throw NativeProtocolError("Invalid AUTOLITH_NATIVE_ENDPOINT.")
            }
            return NativeEndpoint(host: parts[0], port: port, serverID: parts[2])
        }
        let client = environment["AUTOLITH_BRIDGE_CLIENT"] ?? "autolith"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [client, "client", "--", executable, "--native-endpoint-helper"]
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        defer { if process.isRunning { process.terminate() } }
        try process.run()
        let lock = NSLock()
        var timedOut = false
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
            if process.isRunning {
                lock.lock(); timedOut = true; lock.unlock()
                process.terminate()
            }
        }
        let handle = pipe.fileHandleForReading
        let header = try readFileExactly(handle, count: NativeFrame.headerBytes)
        let length = [UInt8](header).reduce(0) { $0 * 256 + Int($1) }
        guard length >= 1, length <= NativeSExpression.maximumFrameBytes else {
            throw NativeProtocolError("Invalid native endpoint frame.")
        }
        let payload = try readFileExactly(handle, count: length)
        process.waitUntilExit()
        lock.lock(); let didTimeOut = timedOut; lock.unlock()
        guard !didTimeOut else { throw NativeProtocolError("Native endpoint helper timed out.") }
        guard process.terminationStatus == 0 else {
            throw NativeProtocolError("Native endpoint helper failed with status \(process.terminationStatus).")
        }
        return try parseEndpoint(payload)
    }

    static func parseEndpoint(_ payload: Data) throws -> NativeEndpoint {
        guard case .list(let values) = try NativeSExpression.parse(payload),
              let first = values.first, first.atomValue == ":endpoint" else {
            throw NativeProtocolError("Invalid native endpoint frame.")
        }
        let fields = try NativeValue.propertyList(Array(values.dropFirst()))
        guard let host = fields["host"]?.stringValue, !host.isEmpty,
              let port = fields["port"]?.integerValue, (1...65535).contains(port),
              let version = fields["version"]?.integerValue, version == 1,
              let serverID = fields["server-id"]?.stringValue, !serverID.isEmpty else {
            throw NativeProtocolError("Invalid native endpoint.")
        }
        return NativeEndpoint(host: host, port: port, serverID: serverID)
    }

    static func copyEndpointFrame() throws {
        let header = try NativeFrame.readExactly(fd: 0, count: NativeFrame.headerBytes, timeout: nil)
        let length = [UInt8](header).reduce(0) { $0 * 256 + Int($1) }
        guard length >= 1, length <= NativeSExpression.maximumFrameBytes else {
            throw NativeProtocolError("Invalid native endpoint frame.")
        }
        let payload = try NativeFrame.readExactly(fd: 0, count: length, timeout: nil)
        var frame = header
        frame.append(payload)
        try NativeFrame.writeAll(fd: 1, data: frame, socket: false)
    }

    private static func readFileExactly(_ handle: FileHandle, count: Int) throws -> Data {
        var result = Data()
        while result.count < count {
            let chunk = handle.readData(ofLength: count - result.count)
            if chunk.isEmpty { break }
            result.append(chunk)
        }
        guard result.count == count else { throw NativeProtocolError("Incomplete native endpoint frame.") }
        return result
    }
}

final class NativeConnection {
    private let lock = NSLock()
    private var descriptor: Int32
    private var cancelled = false

    init(endpoint: NativeEndpoint) throws {
        descriptor = try NativeConnection.open(endpoint: endpoint)
    }

    deinit { close() }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func send(_ text: String) throws {
        lock.lock(); let fd = descriptor; lock.unlock()
        guard fd >= 0 else { throw NativeProtocolError("Native connection is closed.") }
        try NativeFrame.write(fd: fd, text: text, socket: true)
    }

    func receive(timeout: TimeInterval? = nil) throws -> NativeValue {
        lock.lock(); let fd = descriptor; lock.unlock()
        guard fd >= 0 else { throw NativeProtocolError("Native connection is closed.") }
        return try NativeFrame.read(fd: fd, timeout: timeout)
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let fd = descriptor
        lock.unlock()
        if fd >= 0 { _ = shutdown(fd, Int32(SHUT_RDWR)) }
    }

    func close() {
        lock.lock()
        let fd = descriptor
        descriptor = -1
        lock.unlock()
        if fd >= 0 {
            #if canImport(Darwin)
            _ = Darwin.close(fd)
            #else
            _ = Glibc.close(fd)
            #endif
        }
    }

    private static func open(endpoint: NativeEndpoint) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_STREAM
        #else
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #endif
        hints.ai_protocol = Int32(IPPROTO_TCP)
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(endpoint.host, String(endpoint.port), &hints, &result)
        guard status == 0, let first = result else {
            throw NativeProtocolError("Cannot resolve native endpoint.")
        }
        defer { freeaddrinfo(result) }
        var pointer: UnsafeMutablePointer<addrinfo>? = first
        while let info = pointer {
            let fd: Int32
            #if canImport(Darwin)
            fd = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            #else
            fd = Glibc.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            #endif
            if fd >= 0 {
                #if canImport(Darwin)
                var enabled: Int32 = 1
                _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
                let connected = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                #else
                let connected = Glibc.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                #endif
                if connected == 0 { return fd }
                #if canImport(Darwin)
                _ = Darwin.close(fd)
                #else
                _ = Glibc.close(fd)
                #endif
            }
            pointer = info.pointee.ai_next
        }
        throw NativeProtocolError("Cannot connect to native endpoint.")
    }
}

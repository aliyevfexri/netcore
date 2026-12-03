import Foundation
import Network
import XCTest

/// A local WebSocket server for tests. It echoes text frames, answers pings only while `answersPings`
/// is on (to fake a dead connection), and can drop every connection (to fake a server-side close).
/// A server built with `speaksWebSocket: false` accepts TCP and never answers, like a hung handshake.
/// `closesAfterFirstPong` closes the n-th connection (1-based) right after its first pong.
final class TestWebSocketServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "TestWebSocketServer")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var accepted = 0
    private var pongs = true
    private var closeAfterPong: Int?
    private var replyHandler: (@Sendable (String) -> TextReply)?

    /// What the server does with a text frame.
    enum TextReply: Sendable {
        case echo
        case reply(String)
        case drop
        case ignore
    }

    /// Decides the answer to each text frame; `nil` echoes.
    var textHandler: (@Sendable (String) -> TextReply)? {
        get { lock.withLock { replyHandler } }
        set { lock.withLock { replyHandler = newValue } }
    }

    init(speaksWebSocket: Bool = true) throws {
        let parameters = NWParameters.tcp
        if speaksWebSocket {
            let options = NWProtocolWebSocket.Options()
            options.autoReplyPing = false
            parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        }
        listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection, speaksWebSocket: speaksWebSocket)
        }
    }

    deinit {
        stop()
    }

    var acceptedCount: Int {
        lock.withLock { accepted }
    }

    var answersPings: Bool {
        get { lock.withLock { pongs } }
        set { lock.withLock { pongs = newValue } }
    }

    var closesAfterFirstPong: Int? {
        get { lock.withLock { closeAfterPong } }
        set { lock.withLock { closeAfterPong = newValue } }
    }

    /// Starts listening and returns the address, with the given scheme (`ws` or `http`).
    func start(scheme: String = "ws") async throws -> URL {
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = Flag()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    if resumed.set() { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let error):
                    if resumed.set() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        return URL(string: "\(scheme)://127.0.0.1:\(port)/hub")!
    }

    /// Closes every open connection, as a server restart would.
    func dropAll() {
        let open = lock.withLock { () -> [NWConnection] in
            let open = connections
            connections = []
            return open
        }
        open.forEach { $0.cancel() }
    }

    func stop() {
        dropAll()
        listener.cancel()
    }

    private func accept(_ connection: NWConnection, speaksWebSocket: Bool) {
        let number = lock.withLock { () -> Int in
            connections.append(connection)
            accepted += 1
            return accepted
        }
        connection.start(queue: queue)
        if speaksWebSocket {
            receive(on: connection, number: number, hasPonged: false)
        }
    }

    private func receive(on connection: NWConnection, number: Int, hasPonged: Bool) {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self, error == nil else { return }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            switch metadata?.opcode {
            case .text?:
                let frame = data ?? Data()
                switch self.textHandler?(String(decoding: frame, as: UTF8.self)) ?? .echo {
                case .echo:
                    self.send(frame, opcode: .text, on: connection)
                case .reply(let text):
                    self.send(Data(text.utf8), opcode: .text, on: connection)
                case .drop:
                    connection.cancel()
                    return
                case .ignore:
                    break
                }
            case .ping?:
                guard self.answersPings else { break }
                if !hasPonged, self.closesAfterFirstPong == number {
                    self.send(data ?? Data(), opcode: .pong, on: connection) { connection.cancel() }
                    return
                }
                self.send(data ?? Data(), opcode: .pong, on: connection)
                self.receive(on: connection, number: number, hasPonged: true)
                return
            case .close?:
                return
            default:
                break
            }
            self.receive(on: connection, number: number, hasPonged: hasPonged)
        }
    }

    private func send(
        _ data: Data,
        opcode: NWProtocolWebSocket.Opcode,
        on connection: NWConnection,
        then: (@Sendable () -> Void)? = nil
    ) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
        let context = NWConnection.ContentContext(identifier: "frame", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in
            then?()
        })
    }
}

/// Set once, from any thread.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false

    var value: Bool {
        lock.withLock { isSet }
    }

    /// `true` only for the first call.
    func set() -> Bool {
        lock.withLock {
            defer { isSet = true }
            return !isSet
        }
    }
}

/// Collects values from handlers for the test to check.
actor Recorder<Value: Sendable> {
    private(set) var values: [Value] = []

    func add(_ value: Value) {
        values.append(value)
    }
}

/// Waits until `condition` holds, or fails the test after `timeout` seconds.
func eventually(
    timeout: TimeInterval = 5,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @escaping @Sendable () async -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    XCTFail("Condition not met within \(timeout) s", file: file, line: line)
}

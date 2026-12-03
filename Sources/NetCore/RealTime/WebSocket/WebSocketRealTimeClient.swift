//
//  WebSocketRealTimeClient.swift
//  NetCore
//

import Foundation

/// `RealTimeClient` over a plain WebSocket (`URLSessionWebSocketTask`), with no extra dependency.
///
/// - Frames map to events through a `WebSocketMessageCodec` (by default `{"event": …, "data": …}`).
/// - The token goes as `Authorization: Bearer` on the opening request.
/// - `connect()` returns once the server answered a ping, so the handshake is known to be done.
/// - A ping every `pingInterval` keeps idle connections open. A ping that gets no pong within
///   `pongTimeout`, or a failed read, counts as a drop and starts the reconnect policy, so a dead
///   connection (network switch, tunnel) is noticed instead of hanging.
/// - A plain WebSocket has no acknowledgements: `invoke` returns once the frame is written, like `send`.
public actor WebSocketRealTimeClient: RealTimeClient {
    private let configuration: RealTimeConfiguration
    private let codec: WebSocketMessageCodec
    private let session: URLSession
    private let pingInterval: TimeInterval?
    private let pongTimeout: TimeInterval
    private let maximumMessageSize: Int?
    private let decoder: JSONDecoder

    private var task: URLSessionWebSocketTask?
    /// The connect or reconnect in progress or live; `disconnect()` and `connect()` replace it, which
    /// tells work that is still running for an older one to stop.
    private var attempt: UUID?
    private var receiveLoop: Task<Void, Never>?
    private var pingLoop: Task<Void, Never>?
    private var reconnectLoop: Task<Void, Never>?
    private var handlers: [String: @Sendable (Data) async throws -> Void] = [:]
    private var connectionEventHandlers: [@Sendable (RealTimeConnectionEvent) async -> Void] = []
    /// Tests only: runs after a reconnect try opened the socket, before the try is recorded.
    private var didOpenForReconnect: (@Sendable () async -> Void)?

    /// - Parameters:
    ///   - pingInterval: seconds between keep-alive pings; `nil` or `0` turns them off.
    ///   - pongTimeout: a keep-alive ping without a pong after this many seconds counts as a drop.
    ///   - maximumMessageSize: the largest frame accepted, in bytes; `nil` keeps URLSession's 1 MB.
    ///     A larger frame fails the read, which counts as a drop.
    public init(
        configuration: RealTimeConfiguration,
        codec: WebSocketMessageCodec = JSONEnvelopeCodec(),
        session: URLSession = .shared,
        pingInterval: TimeInterval? = 20,
        pongTimeout: TimeInterval = 10,
        maximumMessageSize: Int? = nil,
        decoder: JSONDecoder = JSONDecoder()
    ) {
        self.configuration = configuration
        self.codec = codec
        self.session = session
        self.pingInterval = pingInterval
        self.pongTimeout = pongTimeout
        self.maximumMessageSize = maximumMessageSize
        self.decoder = decoder
    }

    deinit {
        receiveLoop?.cancel()
        pingLoop?.cancel()
        reconnectLoop?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
    }

    // MARK: - RealTimeClient

    public func connect() async throws {
        await disconnect()
        let attempt = UUID()
        self.attempt = attempt
        try await withRealTimeTimeout(
            seconds: configuration.connectTimeout,
            operation: openOperation(attempt),
            onTimeout: { [weak self] in await self?.cancelConnect(attempt) }
        )
        // Reading starts only once the connect is settled here, so a drop is always handled as one.
        guard self.attempt == attempt, let task else { throw RealTimeError.cancelled }
        startLoops(for: task)
    }

    public func disconnect() async {
        attempt = nil
        reconnectLoop?.cancel()
        reconnectLoop = nil
        closeTask()
    }

    public func on<Payload: Decodable & Sendable>(_ event: String, handler: @escaping @Sendable (Payload) async -> Void) async {
        let decoder = decoder
        handlers[event] = { payload in
            await handler(try decoder.decode(Payload.self, from: payload))
        }
    }

    public func onConnectionEvent(_ handler: @escaping @Sendable (RealTimeConnectionEvent) async -> Void) async {
        connectionEventHandlers.append(handler)
    }

    public func send(_ method: String, arguments: [any Encodable & Sendable]) async throws {
        guard let task else { throw RealTimeError.notConnected }
        let message: URLSessionWebSocketTask.Message
        do {
            message = try codec.encode(method: method, arguments: arguments)
        } catch {
            throw RealTimeError.invalidMessage(error.localizedDescription)
        }
        do {
            try await task.send(message)
        } catch {
            throw RealTimeError.transport(error)
        }
    }

    public func invoke(_ method: String, arguments: [any Encodable & Sendable]) async throws {
        try await send(method, arguments: arguments)
    }

    // MARK: - Opening

    /// Fetches the token, then opens the socket. The token step holds the client weakly, so a token
    /// fetch that never returns does not keep a client that was given up on alive.
    private func openOperation(_ attempt: UUID) -> @Sendable () async throws -> Void {
        let accessTokenProvider = configuration.accessTokenProvider
        return { [weak self] in
            let token = try await accessTokenProvider?()
            guard let self else { throw RealTimeError.cancelled }
            try await self.open(attempt, token: token)
        }
    }

    /// Opens the socket and waits for the first pong. The caller starts the loops.
    private func open(_ attempt: UUID, token: String?) async throws {
        guard self.attempt == attempt else { throw RealTimeError.cancelled }
        var request = URLRequest(url: configuration.url)
        configuration.headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        // Never leave an older socket running behind the new one.
        closeTask()
        let task = session.webSocketTask(with: request)
        if let maximumMessageSize {
            task.maximumMessageSize = maximumMessageSize
        }
        self.task = task
        task.resume()
        do {
            try await Self.ping(task)
        } catch {
            if self.task === task { closeTask() }
            throw self.attempt == attempt ? RealTimeError.transport(error) : RealTimeError.cancelled
        }
        guard self.attempt == attempt, self.task === task else {
            task.cancel(with: .goingAway, reason: nil)
            throw RealTimeError.cancelled
        }
    }

    /// Tests only.
    func setDidOpenForReconnect(_ hook: (@Sendable () async -> Void)?) {
        didOpenForReconnect = hook
    }

    /// The connect timed out or its caller was cancelled: stop it, unless a newer connect took over.
    private func cancelConnect(_ attempt: UUID) async {
        guard self.attempt == attempt else { return }
        await disconnect()
    }

    /// A reconnect try timed out: close its socket and leave the loop to try again.
    private func abandon(_ attempt: UUID) {
        guard self.attempt == attempt else { return }
        closeTask()
    }

    private func startLoops(for task: URLSessionWebSocketTask) {
        receiveLoop = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    await self?.deliver(message, from: task)
                } catch {
                    guard !Task.isCancelled else { return }
                    await self?.dropped(task, error: error)
                    return
                }
            }
        }
        guard let pingInterval, pingInterval > 0 else { return }
        let pongTimeout = pongTimeout
        pingLoop = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: UInt64(pingInterval * 1_000_000_000))
                } catch {
                    return
                }
                do {
                    // Without a limit, a ping on a dead connection waits for minutes.
                    try await withRealTimeTimeout(
                        seconds: pongTimeout,
                        operation: { try await Self.ping(task) },
                        onTimeout: {}
                    )
                } catch {
                    guard !Task.isCancelled else { return }
                    await self?.dropped(task, error: error)
                    return
                }
            }
        }
    }

    private func closeTask() {
        receiveLoop?.cancel()
        receiveLoop = nil
        pingLoop?.cancel()
        pingLoop = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    // MARK: - Messages and drops

    private func deliver(_ message: URLSessionWebSocketTask.Message, from candidate: URLSessionWebSocketTask) async {
        guard task === candidate,
              let decoded = try? codec.decode(message),
              let handler = handlers[decoded.event] else { return }
        // A payload that does not match the handler's type is dropped, as SignalR does.
        try? await handler(decoded.payload)
    }

    /// The open connection failed: try again under the reconnect policy, or report it closed.
    private func dropped(_ candidate: URLSessionWebSocketTask, error: Error) async {
        guard task === candidate, reconnectLoop == nil else { return }
        let droppedAttempt = attempt
        closeTask()
        guard let policy = configuration.reconnectPolicy, policy.delay(forAttempt: 0) != nil else {
            attempt = nil
            await emit(.closed(error))
            return
        }
        await emit(.reconnecting(error))
        // A handler may have called `disconnect()` or `connect()` while it was told; then the app
        // decided what happens next, and this drop must not reconnect.
        guard attempt == droppedAttempt, task == nil, reconnectLoop == nil else { return }
        reconnectLoop = Task { [weak self] in
            await self?.reconnect(policy: policy, lastError: error)
        }
    }

    private func reconnect(policy: RealTimeReconnectPolicy, lastError: Error) async {
        var lastError = lastError
        var tryNumber = 0
        while let delay = policy.delay(forAttempt: tryNumber), !Task.isCancelled {
            tryNumber += 1
            if delay > 0 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            let attempt = UUID()
            self.attempt = attempt
            do {
                // Each try gets the connect timeout, so a dead network cannot stall the loop.
                try await withRealTimeTimeout(
                    seconds: configuration.connectTimeout,
                    operation: openOperation(attempt),
                    onTimeout: { [weak self] in await self?.abandon(attempt) }
                )
            } catch {
                lastError = error
                continue
            }
            await didOpenForReconnect?()
            guard !Task.isCancelled else { return }
            guard self.attempt == attempt, let task else {
                lastError = RealTimeError.cancelled
                continue
            }
            // The loop is finished before reading starts, so a drop from here on starts a new one.
            reconnectLoop = nil
            startLoops(for: task)
            await emit(.reconnected)
            return
        }
        guard !Task.isCancelled else { return }
        reconnectLoop = nil
        attempt = nil
        await emit(.closed(lastError))
    }

    private func emit(_ event: RealTimeConnectionEvent) async {
        for handler in connectionEventHandlers {
            await handler(event)
        }
    }

    private static func ping(_ task: URLSessionWebSocketTask) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            task.sendPing { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}

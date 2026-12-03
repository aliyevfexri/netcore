//
//  SignalRRealTimeClient.swift
//  NetCoreSignalR
//

import Foundation
import NetCore
import SignalRClient

/// SignalR's log level, named here so callers can pass one without importing `SignalRClient`.
public typealias SignalRLogLevel = SignalRClient.LogLevel

/// `RealTimeClient` over an ASP.NET Core SignalR hub, built on Microsoft's `signalr-client-swift`.
///
/// - The token goes through SignalR's `accessTokenFactory`: `Authorization: Bearer` on negotiate,
///   WebSockets and long polling (the library adds the `access_token` query only for Server-Sent Events).
/// - The transport is negotiated: WebSockets first, then Server-Sent Events, then long polling.
/// - `invoke` is a SignalR invocation; a `HubException` thrown on the server becomes
///   `RealTimeError.server(message:)` with the text after «HubException: ».
/// - Each `connect()` builds a new `HubConnection`; handlers are kept and attached to every new one.
/// - The library never ends an invocation whose connection went away, so this client does: a pending
///   `invoke` throws `RealTimeError.notConnected` on a drop (`.reconnecting`, `.closed`) or `disconnect()`.
/// - `skipNegotiation` connects straight over WebSockets, for hubs that run without negotiate.
/// - The token fetched before the start is reused for SignalR's first negotiate. The library asks
///   `accessTokenProvider` again when its WebSockets transport opens the socket and on every
///   reconnect, so a connect calls the provider twice (once with `skipNegotiation`, where there is
///   no negotiate); a caching provider (`ExpiringTokenStore`) makes the repeat calls free.
public actor SignalRRealTimeClient: RealTimeClient {
    private static let hubExceptionMarker = "HubException: "

    private let configuration: RealTimeConfiguration
    private let logLevel: SignalRLogLevel
    private let skipNegotiation: Bool
    private var connection: HubConnection?
    /// The connect in progress; `disconnect` clears it so a connect that was given up on never goes live.
    private var attempt: UUID?
    private var registrations: [String: @Sendable (HubConnection) async -> Void] = [:]
    private var connectionEventHandlers: [@Sendable (RealTimeConnectionEvent) async -> Void] = []
    private var pendingInvokes: [UUID: PendingInvoke] = [:]
    /// Tests only: runs after the handlers are attached, before the new connection is kept.
    private var willKeepConnection: (@Sendable () async -> Void)?

    /// - Parameter skipNegotiation: connect straight over WebSockets without the negotiate request.
    ///   Only for hubs set up that way (no fallback transports, no Azure SignalR redirect).
    public init(configuration: RealTimeConfiguration, logLevel: SignalRLogLevel = .warning, skipNegotiation: Bool = false) {
        self.configuration = configuration
        self.logLevel = logLevel
        self.skipNegotiation = skipNegotiation
    }

    deinit {
        guard let connection else { return }
        Task { await connection.stop() }
    }

    // MARK: - RealTimeClient

    public func connect() async throws {
        await disconnect()
        let attempt = UUID()
        self.attempt = attempt
        let accessTokenProvider = configuration.accessTokenProvider
        try await withRealTimeTimeout(
            seconds: configuration.connectTimeout,
            operation: { [weak self] in
                // Ask for the token first, so a failure ends the connect before SignalR runs. This
                // step holds the client weakly: a fetch that never returns does not keep it alive.
                let token = try await accessTokenProvider?()
                guard let self else { throw RealTimeError.cancelled }
                try await self.start(attempt, firstToken: token)
            },
            onTimeout: { [weak self] in await self?.cancelConnect(attempt) }
        )
    }

    public func disconnect() async {
        attempt = nil
        failPendingInvokes()
        guard let connection else { return }
        self.connection = nil
        await connection.stop()
    }

    public func on<Payload: Decodable & Sendable>(_ event: String, handler: @escaping @Sendable (Payload) async -> Void) async {
        let registration: @Sendable (HubConnection) async -> Void = { [weak self] connection in
            // The handler holds the connection weakly: the connection keeps the handler.
            await connection.on(event) { [weak self, weak connection] (payload: Payload) in
                guard let self, let connection, await self.isCurrent(connection) else { return }
                await handler(payload)
            }
        }
        registrations[event] = registration
        if let connection {
            await registration(connection)
        }
    }

    public func onConnectionEvent(_ handler: @escaping @Sendable (RealTimeConnectionEvent) async -> Void) async {
        connectionEventHandlers.append(handler)
    }

    public func send(_ method: String, arguments: [any Encodable & Sendable]) async throws {
        guard let connection else { throw RealTimeError.notConnected }
        do {
            try await connection.send(method: method, arguments: Self.values(arguments))
        } catch {
            throw Self.map(error)
        }
    }

    public func invoke(_ method: String, arguments: [any Encodable & Sendable]) async throws {
        guard let connection else { throw RealTimeError.notConnected }
        let id = UUID()
        let pending = PendingInvoke()
        pendingInvokes[id] = pending
        defer { pendingInvokes[id] = nil }
        do {
            try await pending.run {
                try await connection.invoke(method: method, arguments: Self.values(arguments))
            }
        } catch {
            throw Self.map(error)
        }
    }

    // MARK: - Private

    private func start(_ attempt: UUID, firstToken: String?) async throws {
        guard self.attempt == attempt else { throw RealTimeError.cancelled }

        let connection = makeConnection(firstToken: firstToken)
        for registration in registrations.values {
            await registration(connection)
        }
        await connection.onReconnecting { [weak self, weak connection] error in
            guard let self, let connection else { return }
            await self.emit(.reconnecting(error), from: connection)
        }
        await connection.onReconnected { [weak self, weak connection] in
            guard let self, let connection else { return }
            await self.emit(.reconnected, from: connection)
        }
        await connection.onClosed { [weak self, weak connection] error in
            guard let self, let connection else { return }
            await self.emit(.closed(error), from: connection)
        }

        await willKeepConnection?()
        // `disconnect()` may have run during the awaits above, while there was no connection to stop.
        guard self.attempt == attempt else { throw RealTimeError.cancelled }
        self.connection = connection
        do {
            try await connection.start()
        } catch {
            if self.connection === connection { self.connection = nil }
            throw self.attempt == attempt ? Self.map(error) : RealTimeError.cancelled
        }
        guard self.attempt == attempt else {
            if self.connection === connection { self.connection = nil }
            await connection.stop()
            throw RealTimeError.cancelled
        }
    }

    /// The connect timed out or its caller was cancelled: stop it, unless a newer connect took over.
    private func cancelConnect(_ attempt: UUID) async {
        guard self.attempt == attempt else { return }
        await disconnect()
    }

    /// Tests only.
    func setWillKeepConnection(_ hook: (@Sendable () async -> Void)?) {
        willKeepConnection = hook
    }

    private func makeConnection(firstToken: String?) -> HubConnection {
        var options = HttpConnectionOptions()
        if let accessTokenProvider = configuration.accessTokenProvider {
            let handoff = TokenHandoff(firstToken)
            options.accessTokenFactory = {
                if let token = handoff.take() { return token }
                return try await accessTokenProvider()
            }
        }
        if !configuration.headers.isEmpty {
            options.headers = configuration.headers
        }
        if skipNegotiation {
            options.skipNegotiation = true
            options.transport = .webSockets
        }
        var builder = HubConnectionBuilder()
            .withUrl(url: configuration.url.absoluteString, options: options)
            .withLogLevel(logLevel: logLevel)
        if let reconnectPolicy = configuration.reconnectPolicy {
            builder = builder.withAutomaticReconnect(retryPolicy: SignalRRetryPolicy(policy: reconnectPolicy))
        }
        return builder.build()
    }

    private func isCurrent(_ candidate: HubConnection) -> Bool {
        connection === candidate
    }

    private func emit(_ event: RealTimeConnectionEvent, from candidate: HubConnection) async {
        guard isCurrent(candidate) else { return }
        switch event {
        case .reconnecting, .closed:
            // The server will not answer invocations sent on the connection that went away.
            failPendingInvokes()
        case .reconnected:
            break
        }
        for handler in connectionEventHandlers {
            await handler(event)
        }
    }

    private func failPendingInvokes() {
        let pending = pendingInvokes.values
        pendingInvokes = [:]
        pending.forEach { $0.fail(RealTimeError.notConnected) }
    }

    private static func values(_ arguments: [any Encodable & Sendable]) -> [Any] {
        arguments.map { $0 as Any }
    }

    /// A server `HubException` keeps its text for the user; everything else is a transport failure.
    static func map(_ error: Error) -> Error {
        if error is RealTimeError { return error }
        if case SignalRError.invocationError(let text) = error,
           let range = text.range(of: hubExceptionMarker) {
            let message = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !message.isEmpty { return RealTimeError.server(message: message) }
        }
        if case SignalRError.connectionAborted = error { return RealTimeError.notConnected }
        return RealTimeError.transport(error)
    }
}

/// `RealTimeReconnectPolicy` in SignalR's terms.
private struct SignalRRetryPolicy: RetryPolicy, Sendable {
    let policy: RealTimeReconnectPolicy

    func nextRetryInterval(retryContext: RetryContext) -> TimeInterval? {
        policy.delay(forAttempt: retryContext.retryCount)
    }
}

/// Gives the token fetched before the start to SignalR's first `accessTokenFactory` call, once.
private final class TokenHandoff: @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?

    init(_ token: String?) {
        self.token = token
    }

    func take() -> String? {
        lock.lock()
        defer { lock.unlock() }
        let token = self.token
        self.token = nil
        return token
    }
}

/// One `invoke` in flight. Settles once: with the server's reply, or failed by a drop, a `disconnect()`
/// or the caller's cancellation.
///
/// A failed invoke leaves the library's own wait behind: its completion source cannot be cancelled and
/// is only completed by a reply that will not come, so that wait, and the stopped `HubConnection` it
/// holds, stay in memory. That is one small leak per invoke caught by a drop, which the library would
/// otherwise turn into a caller that never returns.
private final class PendingInvoke: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?

    func run(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // A caller cancelled before the call settles the gate first: then nothing is sent.
                guard set(continuation) else { return }
                Task {
                    do {
                        try await operation()
                        self.finish(.success(()))
                    } catch {
                        self.finish(.failure(error))
                    }
                }
            }
        } onCancel: {
            finish(.failure(RealTimeError.cancelled))
        }
    }

    func fail(_ error: Error) {
        finish(.failure(error))
    }

    /// `true` while the call is still open; otherwise resumes with the result it already has.
    private func set(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
        lock.lock()
        guard let result else {
            self.continuation = continuation
            lock.unlock()
            return true
        }
        lock.unlock()
        continuation.resume(with: result)
        return false
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

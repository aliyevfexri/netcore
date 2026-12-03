//
//  RealTimeClient.swift
//  NetCore
//

import Foundation

/// A long-lived, two-way connection to a server: SignalR hubs, plain WebSockets, Socket.IO and the like.
///
/// Every transport speaks the same small vocabulary:
/// - `on(_:handler:)` listens to a named server event (a SignalR client method, a Socket.IO event,
///   an envelope's `event` field on a plain WebSocket),
/// - `send(_:arguments:)` fires a named call without waiting for the server,
/// - `invoke(_:arguments:)` makes a named call and waits until the server has handled it, where the
///   protocol can tell (SignalR invocations, Socket.IO acknowledgements),
/// - `onConnectionEvent(_:)` reports drops and automatic reconnects.
///
/// Handlers registered before `connect()` stay registered across reconnects and later `connect()` calls.
/// There is one handler per event: registering the same event again replaces the handler.
/// Events from a connection that was replaced or stopped are never delivered.
///
/// Whether `invoke` really waits for the server depends on the protocol: a plain WebSocket has no
/// acknowledgements, so there `invoke` returns once the frame is written, like `send`.
public protocol RealTimeClient: AnyObject, Sendable {
    /// Opens the connection. Throws `RealTimeError.timedOut` when the configured connect timeout passes,
    /// and `RealTimeError.cancelled` when `disconnect()` or a newer `connect()` is called meanwhile or the
    /// calling task is cancelled; either way the attempt is stopped. A connection that is already open is
    /// closed first.
    func connect() async throws

    /// Closes the connection. Safe to call at any time; no events are delivered afterwards.
    func disconnect() async

    /// Listens to a server event. The event's payload is decoded as `Payload`. Replaces an earlier
    /// handler for the same event.
    func on<Payload: Decodable & Sendable>(_ event: String, handler: @escaping @Sendable (Payload) async -> Void) async

    /// Listens to connection changes after `connect()` succeeded.
    func onConnectionEvent(_ handler: @escaping @Sendable (RealTimeConnectionEvent) async -> Void) async

    /// Sends a call without waiting for the server to handle it.
    func send(_ method: String, arguments: [any Encodable & Sendable]) async throws

    /// Sends a call and waits until the server has handled it, where the protocol can tell. A refusal
    /// with the server's own text throws `RealTimeError.server(message:)`.
    ///
    /// If it throws `.notConnected` (the connection went away before the reply) or `.cancelled` (the
    /// caller was cancelled while waiting), the outcome is unknown: the call may already have reached
    /// the server and run there. A retry can therefore run it twice; make the call safe to repeat (an
    /// id the server deduplicates) or check before retrying. A caller already cancelled when `invoke`
    /// starts sends nothing.
    func invoke(_ method: String, arguments: [any Encodable & Sendable]) async throws
}

public extension RealTimeClient {
    func send(_ method: String, _ arguments: any Encodable & Sendable...) async throws {
        try await send(method, arguments: arguments)
    }

    func invoke(_ method: String, _ arguments: any Encodable & Sendable...) async throws {
        try await invoke(method, arguments: arguments)
    }
}

/// What happens to an open connection.
public enum RealTimeConnectionEvent: Sendable {
    /// The connection dropped and the client is trying again under its reconnect policy.
    case reconnecting(Error?)
    /// An automatic reconnect succeeded.
    case reconnected
    /// The connection is gone for good: the server closed it, or the reconnect policy gave up.
    /// Not sent after `disconnect()`.
    case closed(Error?)
}

public enum RealTimeError: Error, LocalizedError, Sendable {
    /// The connection was not open, or went away before the server answered a call. In the second
    /// case the call may still have run on the server.
    case notConnected
    /// `connect()` did not finish within the configured timeout.
    case timedOut
    /// `disconnect()` or a newer `connect()` ended this one, or the caller's task was cancelled. A call
    /// cancelled while waiting for its reply may still have run on the server.
    case cancelled
    /// The server refused the call and gave a text meant for the user.
    case server(message: String)
    /// A message could not be encoded or decoded.
    case invalidMessage(String)
    /// The transport itself failed.
    case transport(Error)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "The connection is not open."
        case .timedOut:
            return "The connection timed out."
        case .cancelled:
            return "The connection was cancelled."
        case .server(let message):
            return message
        case .invalidMessage(let description):
            return description
        case .transport(let error):
            return error.localizedDescription
        }
    }

    /// The server's own text, when the server refused the call with one.
    public var serverMessage: String? {
        if case .server(let message) = self { return message }
        return nil
    }
}

public extension Error {
    /// The server's own text when this is a `RealTimeError.server`, otherwise `nil`.
    var realTimeServerMessage: String? {
        (self as? RealTimeError)?.serverMessage
    }
}

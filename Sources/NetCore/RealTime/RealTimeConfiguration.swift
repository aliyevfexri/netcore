//
//  RealTimeConfiguration.swift
//  NetCore
//

import Foundation

/// Where and how a `RealTimeClient` connects. The same configuration drives every transport.
public struct RealTimeConfiguration: Sendable {
    /// The endpoint, query included (for example `wss://host/hub?chatId=42`).
    public var url: URL
    /// The bearer token. It is asked once before the transport starts, so an authentication failure
    /// ends `connect()` early, and again whenever the transport needs it (negotiate, reconnects).
    /// The token is sent as `Authorization: Bearer …`; it is never logged.
    public var accessTokenProvider: (@Sendable () async throws -> String)?
    /// Extra headers on the opening request.
    public var headers: [String: String]
    /// Automatic reconnects after an open connection drops; `nil` turns them off.
    public var reconnectPolicy: RealTimeReconnectPolicy?
    /// `connect()` gives up after this many seconds; `nil` waits for the transport.
    public var connectTimeout: TimeInterval?

    public init(
        url: URL,
        accessTokenProvider: (@Sendable () async throws -> String)? = nil,
        headers: [String: String] = [:],
        reconnectPolicy: RealTimeReconnectPolicy? = .default,
        connectTimeout: TimeInterval? = 30
    ) {
        self.url = url
        self.accessTokenProvider = accessTokenProvider
        self.headers = headers
        self.reconnectPolicy = reconnectPolicy
        self.connectTimeout = connectTimeout
    }
}

/// The pauses between automatic reconnect attempts.
public struct RealTimeReconnectPolicy: Sendable {
    /// SignalR's own default: right away, then after 2, 10 and 30 seconds.
    public static let `default` = RealTimeReconnectPolicy(delays: [0, 2, 10, 30])

    public let delays: [TimeInterval]
    /// Keep trying with the last delay once the list is used up, instead of giving up.
    public let repeatsLastDelay: Bool

    public init(delays: [TimeInterval], repeatsLastDelay: Bool = false) {
        self.delays = delays
        self.repeatsLastDelay = repeatsLastDelay
    }

    /// The pause before attempt `attempt` (0-based), or `nil` when the policy gives up.
    public func delay(forAttempt attempt: Int) -> TimeInterval? {
        guard attempt >= 0 else { return nil }
        if attempt < delays.count { return delays[attempt] }
        return repeatsLastDelay ? delays.last : nil
    }
}

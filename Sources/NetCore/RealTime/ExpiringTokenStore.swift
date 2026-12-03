//
//  ExpiringTokenStore.swift
//  NetCore
//

import Foundation

/// Keeps a short-lived token (a hub or socket token) and fetches a new one shortly before it expires.
/// Calls that arrive while a fetch is running wait for that fetch instead of starting another.
/// Plug it into `RealTimeConfiguration.accessTokenProvider` with `{ try await store.validToken() }`.
public actor ExpiringTokenStore {
    public struct Token: Sendable {
        public let value: String
        public let expiresAt: Date

        public init(value: String, expiresAt: Date) {
            self.value = value
            self.expiresAt = expiresAt
        }
    }

    private let refreshMargin: TimeInterval
    private let fetch: @Sendable () async throws -> Token
    private var token: Token?
    /// When the kept token counts as expired.
    private var refreshAt: Date?
    private var fetchTask: Task<Token, Error>?

    /// - Parameters:
    ///   - refreshMargin: a token closer than this many seconds to its expiry counts as expired. For a
    ///     token that lives less than twice the margin, half its lifetime is used instead, so a short
    ///     token is still reused rather than fetched on every call.
    ///   - fetch: gets a new token, usually from a REST endpoint.
    public init(refreshMargin: TimeInterval = 60, fetch: @escaping @Sendable () async throws -> Token) {
        self.refreshMargin = refreshMargin
        self.fetch = fetch
    }

    public func validToken() async throws -> String {
        if let token, let refreshAt, Date() < refreshAt {
            return token.value
        }
        if let fetchTask {
            return try await fetchTask.value.value
        }
        let task = Task { try await fetch() }
        fetchTask = task
        defer { fetchTask = nil }
        let newToken = try await task.value
        let lifetime = max(0, newToken.expiresAt.timeIntervalSinceNow)
        token = newToken
        refreshAt = newToken.expiresAt.addingTimeInterval(-min(refreshMargin, lifetime / 2))
        return newToken.value
    }

    /// Forgets the token, so the next call fetches a new one (for example after the server refused it).
    /// A fetch already running is kept: the token it brings is newer than the one being forgotten.
    public func invalidate() {
        token = nil
        refreshAt = nil
    }
}

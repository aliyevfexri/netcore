import XCTest
@testable import NetCore

final class RealTimeTests: XCTestCase {
    func testReconnectPolicyGivesUpAfterItsDelays() {
        let policy = RealTimeReconnectPolicy(delays: [0, 2, 10])
        XCTAssertEqual(policy.delay(forAttempt: 0), 0)
        XCTAssertEqual(policy.delay(forAttempt: 2), 10)
        XCTAssertNil(policy.delay(forAttempt: 3))
    }

    func testReconnectPolicyCanRepeatTheLastDelay() {
        let policy = RealTimeReconnectPolicy(delays: [1, 5], repeatsLastDelay: true)
        XCTAssertEqual(policy.delay(forAttempt: 7), 5)
        XCTAssertNil(RealTimeReconnectPolicy(delays: [], repeatsLastDelay: true).delay(forAttempt: 0))
    }

    func testTokenStoreReusesAFreshTokenAndRefreshesAnExpiredOne() async throws {
        let counter = Counter()
        let store = ExpiringTokenStore(refreshMargin: 60) {
            let number = await counter.next()
            // The first token is already expired, the second one is not.
            let lifetime: TimeInterval = number == 1 ? -1 : 3600
            return .init(value: "token-\(number)", expiresAt: Date().addingTimeInterval(lifetime))
        }
        let first = try await store.validToken()
        let second = try await store.validToken()
        let third = try await store.validToken()
        XCTAssertEqual(first, "token-1")
        XCTAssertEqual(second, "token-2")
        XCTAssertEqual(third, "token-2")
    }

    /// First review, nit 12: a token shorter than twice the margin is reused for half its lifetime.
    func testTokenStoreReusesAShortToken() async throws {
        let counter = Counter()
        let store = ExpiringTokenStore(refreshMargin: 60) {
            let number = await counter.next()
            return .init(value: "token-\(number)", expiresAt: Date().addingTimeInterval(30))
        }
        let first = try await store.validToken()
        let second = try await store.validToken()
        XCTAssertEqual([first, second], ["token-1", "token-1"])
    }

    func testTokenStoreRefreshesAShortTokenAfterHalfItsLifetime() async throws {
        let counter = Counter()
        let store = ExpiringTokenStore(refreshMargin: 60) {
            let number = await counter.next()
            return .init(value: "token-\(number)", expiresAt: Date().addingTimeInterval(0.2))
        }
        let first = try await store.validToken()
        try await Task.sleep(nanoseconds: 150_000_000)
        let second = try await store.validToken()
        XCTAssertEqual([first, second], ["token-1", "token-2"])
    }

    func testTokenStoreSharesOneFetchBetweenConcurrentCalls() async throws {
        let counter = Counter()
        let store = ExpiringTokenStore {
            let number = await counter.next()
            try await Task.sleep(nanoseconds: 50_000_000)
            return .init(value: "token-\(number)", expiresAt: Date().addingTimeInterval(3600))
        }
        async let first = store.validToken()
        async let second = store.validToken()
        let tokens = try await [first, second]
        XCTAssertEqual(tokens, ["token-1", "token-1"])
        let fetches = await counter.value
        XCTAssertEqual(fetches, 1)
    }

    func testTimeoutThrowsAndStopsWaiting() async {
        let stopped = Counter()
        do {
            _ = try await withRealTimeTimeout(
                seconds: 0.05,
                operation: { () async throws -> Int in
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    return 1
                },
                onTimeout: { _ = await stopped.next() }
            )
            XCTFail("Expected a timeout")
        } catch {
            guard case RealTimeError.timedOut = error else { return XCTFail("Unexpected \(error)") }
        }
        let stops = await stopped.value
        XCTAssertEqual(stops, 1)
    }

    func testTimeoutStopsWaitingWhenTheCallerIsCancelled() async throws {
        let stopped = Counter()
        let task = Task {
            try await withRealTimeTimeout(
                seconds: 5,
                operation: { () async throws -> Int in
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    return 1
                },
                onTimeout: { _ = await stopped.next() }
            )
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let start = Date()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected a cancellation")
        } catch {
            guard case RealTimeError.cancelled = error else { return XCTFail("Unexpected \(error)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        // `onTimeout` runs in its own task after a cancellation.
        try await Task.sleep(nanoseconds: 100_000_000)
        let stops = await stopped.value
        XCTAssertEqual(stops, 1)
    }

    /// Fourth review, finding N: without a time limit, a cancellation still ends the wait.
    func testCancellationEndsAWaitWithoutATimeLimit() async throws {
        let stopped = Counter()
        let task = Task {
            try await withRealTimeTimeout(
                seconds: nil,
                operation: { () async throws -> Int in
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    return 1
                },
                onTimeout: { _ = await stopped.next() }
            )
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let start = Date()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected a cancellation")
        } catch {
            guard case RealTimeError.cancelled = error else { return XCTFail("Unexpected \(error)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        try await Task.sleep(nanoseconds: 100_000_000)
        let stops = await stopped.value
        XCTAssertEqual(stops, 1)
    }

    /// Fifth review, finding R: a caller already cancelled never starts the operation.
    func testTimeoutNeverStartsTheOperationForACancelledCaller() async throws {
        let started = Flag()
        let task = Task { () async throws -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await withRealTimeTimeout(
                seconds: 1,
                operation: { () async throws -> Int in
                    _ = started.set()
                    return 1
                },
                onTimeout: {}
            )
        }
        do {
            _ = try await task.value
            XCTFail("Expected a cancellation")
        } catch {
            guard case RealTimeError.cancelled = error else { return XCTFail("Unexpected \(error)") }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(started.value)
    }

    func testTimeoutDoesNothingAfterTheOperationWins() async throws {
        let stopped = Counter()
        let value = try await withRealTimeTimeout(
            seconds: 0.05,
            operation: { 42 },
            onTimeout: { _ = await stopped.next() }
        )
        try await Task.sleep(nanoseconds: 150_000_000)
        let stops = await stopped.value
        XCTAssertEqual(value, 42)
        XCTAssertEqual(stops, 0)
    }

    func testEnvelopeCodecRoundTrip() throws {
        struct Answer: Codable, Equatable {
            let messageId: Int
            let message: String
        }
        let codec = JSONEnvelopeCodec()
        let frame = try codec.encode(method: "SendMessage", arguments: [Answer(messageId: 1, message: "Salam")])
        let decoded = try XCTUnwrap(try codec.decode(frame))
        XCTAssertEqual(decoded.event, "SendMessage")
        XCTAssertEqual(try JSONDecoder().decode(Answer.self, from: decoded.payload), Answer(messageId: 1, message: "Salam"))
    }

    /// First review, nit 15: numbers go out as written, without a `JSONSerialization` pass.
    func testEnvelopeCodecKeepsNumbersAsWritten() throws {
        struct Location: Encodable, Sendable {
            let lat: Double
            let lng: Double
        }
        let frame = try JSONEnvelopeCodec().encode(method: "SendMessage", arguments: [Location(lat: 40.4093, lng: 0.1)])
        guard case .string(let text) = frame else { return XCTFail("Expected a text frame") }
        XCTAssertTrue(text.contains("40.4093"), text)
        XCTAssertFalse(text.contains("40.40930000"), text)
        XCTAssertFalse(text.contains("0.10000"), text)
    }

    func testEnvelopeCodecUsesTheConfiguredKeysAndEncoder() throws {
        struct Stamp: Encodable, Sendable {
            let sentAt: Date
        }
        let codec = JSONEnvelopeCodec(eventKey: "type", dataKey: "payload") { $0.dateEncodingStrategy = .secondsSince1970 }
        let frame = try codec.encode(method: "Ping", arguments: [Stamp(sentAt: Date(timeIntervalSince1970: 10))])
        guard case .string(let text) = frame else { return XCTFail("Expected a text frame") }
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(object["type"] as? String, "Ping")
        XCTAssertEqual((object["payload"] as? [String: Any])?["sentAt"] as? Double, 10)
        let empty = try codec.encode(method: "Ping", arguments: [])
        guard case .string(let emptyText) = empty else { return XCTFail("Expected a text frame") }
        XCTAssertTrue(emptyText.contains(#""payload":null"#), emptyText)
    }

    /// Fourth review, finding L: a bare `Date` argument follows the encoder's date strategy.
    func testBareDateArgumentUsesTheDateStrategy() throws {
        let codec = JSONEnvelopeCodec { $0.dateEncodingStrategy = .secondsSince1970 }
        let frame = try codec.encode(method: "Time", arguments: [Date(timeIntervalSince1970: 10)])
        let decoded = try XCTUnwrap(try codec.decode(frame))
        XCTAssertEqual(String(decoding: decoded.payload, as: UTF8.self), "10")
    }

    /// Fourth review, finding M: the key strategy renames the arguments' keys, not the envelope's.
    func testKeyStrategyLeavesTheEnvelopeKeysAlone() throws {
        struct Answer: Encodable, Sendable {
            let messageId: Int
        }
        let codec = JSONEnvelopeCodec(eventKey: "eventType", dataKey: "payloadData") {
            $0.keyEncodingStrategy = .convertToSnakeCase
        }
        let frame = try codec.encode(method: "SendMessage", arguments: [Answer(messageId: 3)])
        guard case .string(let text) = frame else { return XCTFail("Expected a text frame") }
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(object["eventType"] as? String, "SendMessage")
        XCTAssertEqual((object["payloadData"] as? [String: Any])?["message_id"] as? Int, 3)
        XCTAssertEqual(try codec.decode(frame)?.event, "SendMessage")
    }

    func testEnvelopeCodecIgnoresFramesWithoutAnEvent() throws {
        XCTAssertNil(try JSONEnvelopeCodec().decode(.string(#"{"data": 1}"#)))
    }

    func testServerMessageIsExposed() {
        let error: Error = RealTimeError.server(message: "Ünvan Bakı ərazisindən kənardadır.")
        XCTAssertEqual(error.realTimeServerMessage, "Ünvan Bakı ərazisindən kənardadır.")
        XCTAssertNil((RealTimeError.timedOut as Error).realTimeServerMessage)
    }
}

private actor Counter {
    private(set) var value = 0

    func next() -> Int {
        value += 1
        return value
    }
}

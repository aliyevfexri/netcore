import XCTest
import NetCore
@testable import NetCoreSignalR
import SignalRClient

final class SignalRRealTimeClientTests: XCTestCase {
    func testHubExceptionBecomesTheServerText() {
        let error = SignalRClient.SignalRError.invocationError(
            "An unexpected error occurred invoking 'SendMessage' on the server. HubException: Ünvan Bakı ərazisindən kənardadır."
        )
        XCTAssertEqual(SignalRRealTimeClient.map(error).realTimeServerMessage, "Ünvan Bakı ərazisindən kənardadır.")
    }

    func testInvocationErrorWithoutServerTextIsATransportFailure() {
        let mapped = SignalRRealTimeClient.map(SignalRClient.SignalRError.invocationError("Invocation canceled."))
        guard case RealTimeError.transport = mapped else { return XCTFail("Unexpected \(mapped)") }
        XCTAssertNil(mapped.realTimeServerMessage)
    }

    func testEmptyHubExceptionIsATransportFailure() {
        let mapped = SignalRRealTimeClient.map(SignalRClient.SignalRError.invocationError("HubException:   "))
        guard case RealTimeError.transport = mapped else { return XCTFail("Unexpected \(mapped)") }
    }

    func testAbortedConnectionIsNotConnected() {
        let mapped = SignalRRealTimeClient.map(SignalRClient.SignalRError.connectionAborted)
        guard case RealTimeError.notConnected = mapped else { return XCTFail("Unexpected \(mapped)") }
    }

    func testRealTimeErrorsPassThrough() {
        let mapped = SignalRRealTimeClient.map(RealTimeError.timedOut)
        guard case RealTimeError.timedOut = mapped else { return XCTFail("Unexpected \(mapped)") }
    }

    func testCallsBeforeConnectAreNotConnected() async {
        let client = SignalRRealTimeClient(configuration: RealTimeConfiguration(url: URL(string: "http://127.0.0.1:1/hub")!))
        do {
            try await client.invoke("SendMessage", "x")
            XCTFail("Expected notConnected")
        } catch {
            guard case RealTimeError.notConnected = error else { return XCTFail("Unexpected \(error)") }
        }
    }

    /// A hub that never answers: the connect gives up, and no half-started connection is left behind.
    func testConnectTimesOutAndLeavesNoConnection() async throws {
        let server = try TestWebSocketServer(speaksWebSocket: false)
        let client = SignalRRealTimeClient(configuration: RealTimeConfiguration(
            url: try await server.start(scheme: "http"),
            connectTimeout: 0.3
        ))
        do {
            try await client.connect()
            XCTFail("Expected a timeout")
        } catch {
            guard case RealTimeError.timedOut = error else { return XCTFail("Unexpected \(error)") }
        }
        do {
            try await client.send("SendMessage", "x")
            XCTFail("Expected notConnected")
        } catch {
            guard case RealTimeError.notConnected = error else { return XCTFail("Unexpected \(error)") }
        }
    }

    /// A disconnect while the token is being fetched cancels the connect, and the client keeps no
    /// connection.
    func testDisconnectDuringConnectLeavesNoConnection() async throws {
        let tokenRequested = Flag()
        let client = SignalRRealTimeClient(configuration: RealTimeConfiguration(
            url: URL(string: "http://127.0.0.1:1/hub")!,
            accessTokenProvider: {
                _ = tokenRequested.set()
                try await Task.sleep(nanoseconds: 300_000_000)
                return "token"
            }
        ))
        let connect = Task { try await client.connect() }
        await eventually { tokenRequested.value }
        await client.disconnect()

        do {
            try await connect.value
            XCTFail("Expected cancelled")
        } catch {
            guard case RealTimeError.cancelled = error else { return XCTFail("Unexpected \(error)") }
        }
        do {
            try await client.send("SendMessage", "x")
            XCTFail("Expected notConnected")
        } catch {
            guard case RealTimeError.notConnected = error else { return XCTFail("Unexpected \(error)") }
        }
    }

    /// Review finding 4: a disconnect after the handlers are attached but before the connection is kept
    /// cancels the connect at once; the hub (which never answers) is not started.
    func testDisconnectBeforeTheConnectionIsKeptCancelsTheStart() async throws {
        let server = try TestWebSocketServer(speaksWebSocket: false)
        let client = SignalRRealTimeClient(configuration: RealTimeConfiguration(
            url: try await server.start(scheme: "http"),
            connectTimeout: 2
        ))
        let reachedHook = Flag()
        await client.setWillKeepConnection {
            _ = reachedHook.set()
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        let connect = Task { try await client.connect() }
        await eventually { reachedHook.value }
        await client.disconnect()

        let start = Date()
        do {
            try await connect.value
            XCTFail("Expected cancelled")
        } catch {
            guard case RealTimeError.cancelled = error else { return XCTFail("Unexpected \(error)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertEqual(server.acceptedCount, 0)
        do {
            try await client.send("SendMessage", "x")
            XCTFail("Expected notConnected")
        } catch {
            guard case RealTimeError.notConnected = error else { return XCTFail("Unexpected \(error)") }
        }
    }

    /// First review, nit 13: negotiate reuses the token fetched before the start instead of asking
    /// again. The hub hangs at negotiate, so the transport's own request never happens here.
    func testNegotiateUsesTheTokenFetchedBeforeTheStart() async throws {
        let server = try TestWebSocketServer(speaksWebSocket: false)
        let tokens = TokenCounter()
        let client = SignalRRealTimeClient(configuration: RealTimeConfiguration(
            url: try await server.start(scheme: "http"),
            accessTokenProvider: { await tokens.next() },
            connectTimeout: 0.5
        ))
        do {
            try await client.connect()
            XCTFail("Expected a timeout")
        } catch {
            guard case RealTimeError.timedOut = error else { return XCTFail("Unexpected \(error)") }
        }
        XCTAssertEqual(server.acceptedCount, 1, "The negotiate request reached the hub")
        let fetches = await tokens.count
        XCTAssertEqual(fetches, 1, "Fetched before the start; negotiate reused it")
    }

    // MARK: - Invocations against a fake hub (review finding K)

    /// A SignalR JSON-protocol hub on the test server: it accepts the handshake and lets the test decide
    /// what happens to each invocation.
    private func makeHub(
        onInvocation: @escaping @Sendable (_ invocationId: String) -> TestWebSocketServer.TextReply
    ) async throws -> (TestWebSocketServer, SignalRRealTimeClient) {
        let server = try TestWebSocketServer()
        server.textHandler = { frame in
            for record in frame.split(separator: "\u{1e}") {
                guard let message = try? JSONSerialization.jsonObject(with: Data(record.utf8)) as? [String: Any] else { continue }
                if message["protocol"] != nil { return .reply("{}\u{1e}") }
                if message["type"] as? Int == 1, let id = message["invocationId"] as? String { return onInvocation(id) }
            }
            return .ignore
        }
        let client = SignalRRealTimeClient(
            configuration: RealTimeConfiguration(url: try await server.start(scheme: "http"), connectTimeout: 2),
            skipNegotiation: true
        )
        try await client.connect()
        return (server, client)
    }

    /// Waits at most 3 s, so a call that never returns fails the test (as `timedOut`) instead of hanging it.
    private func bounded(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        try await withRealTimeTimeout(seconds: 3, operation: operation, onTimeout: {})
    }

        private struct Answer: Encodable, Sendable {
        let messageId: Int
    }

    func testInvokeReturnsWhenTheHubAnswers() async throws {
        let (server, client) = try await makeHub { id in .reply(#"{"type":3,"invocationId":"\#(id)"}"# + "\u{1e}") }
        defer { server.stop() }
        try await client.invoke("SendMessage", Answer(messageId: 1))
        await client.disconnect()
    }

    func testHubExceptionReachesTheCaller() async throws {
        let (server, client) = try await makeHub { id in
            .reply(#"{"type":3,"invocationId":"\#(id)","error":"An unexpected error occurred invoking 'SendMessage' on the server. HubException: Ünvan Bakı ərazisindən kənardadır."}"# + "\u{1e}")
        }
        defer { server.stop() }
        do {
            try await client.invoke("SendMessage", Answer(messageId: 1))
            XCTFail("Expected the server's refusal")
        } catch {
            XCTAssertEqual(error.realTimeServerMessage, "Ünvan Bakı ərazisindən kənardadır.")
        }
        await client.disconnect()
    }

    func testInvokeFailsWhenTheConnectionDrops() async throws {
        let (server, client) = try await makeHub { _ in .drop }
        defer { server.stop() }
        let start = Date()
        do {
            try await bounded { try await client.invoke("SendMessage", Answer(messageId: 1)) }
            XCTFail("Expected notConnected")
        } catch {
            guard case RealTimeError.notConnected = error else { return XCTFail("Unexpected \(error)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        await client.disconnect()
    }

    func testInvokeFailsOnDisconnect() async throws {
        let invoked = Flag()
        let (server, client) = try await makeHub { _ in
            _ = invoked.set()
            return .ignore
        }
        defer { server.stop() }
        let call = Task { try await client.invoke("SendMessage", Answer(messageId: 1)) }
        await eventually { invoked.value }
        await client.disconnect()
        do {
            try await bounded { try await call.value }
            XCTFail("Expected notConnected")
        } catch {
            guard case RealTimeError.notConnected = error else { return XCTFail("Unexpected \(error)") }
        }
    }

    /// Fifth review, finding R: a caller already cancelled when `invoke` starts sends nothing.
    func testAnAlreadyCancelledCallerSendsNothing() async throws {
        let invoked = Flag()
        let (server, client) = try await makeHub { _ in
            _ = invoked.set()
            return .ignore
        }
        defer { server.stop() }
        let call = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await client.invoke("SendMessage", Answer(messageId: 1))
        }
        do {
            try await bounded { try await call.value }
            XCTFail("Expected cancelled")
        } catch {
            guard case RealTimeError.cancelled = error else { return XCTFail("Unexpected \(error)") }
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(invoked.value, "The hub must not receive the invocation")
        await client.disconnect()
    }

    func testCancellingTheCallerEndsAnInvoke() async throws {
        let invoked = Flag()
        let (server, client) = try await makeHub { _ in
            _ = invoked.set()
            return .ignore
        }
        defer { server.stop() }
        let call = Task { try await client.invoke("SendMessage", Answer(messageId: 1)) }
        await eventually { invoked.value }
        call.cancel()
        do {
            try await bounded { try await call.value }
            XCTFail("Expected cancelled")
        } catch {
            guard case RealTimeError.cancelled = error else { return XCTFail("Unexpected \(error)") }
        }
        await client.disconnect()
    }
}

private actor TokenCounter {
    private(set) var count = 0

    func next() -> String {
        count += 1
        return "token-\(count)"
    }
}

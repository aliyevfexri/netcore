import XCTest
@testable import NetCore

final class WebSocketRealTimeClientTests: XCTestCase {
    private struct Answer: Codable, Equatable, Sendable {
        let messageId: Int
        let message: String
    }

    private func makeClient(
        url: URL,
        policy: RealTimeReconnectPolicy? = RealTimeReconnectPolicy(delays: [0, 0.2, 0.2]),
        connectTimeout: TimeInterval = 1,
        pingInterval: TimeInterval? = 0.2
    ) -> WebSocketRealTimeClient {
        WebSocketRealTimeClient(
            configuration: RealTimeConfiguration(url: url, reconnectPolicy: policy, connectTimeout: connectTimeout),
            pingInterval: pingInterval,
            pongTimeout: 0.3
        )
    }

    private func record(_ client: WebSocketRealTimeClient) async -> Recorder<String> {
        let events = Recorder<String>()
        await client.onConnectionEvent { event in
            switch event {
            case .reconnecting: await events.add("reconnecting")
            case .reconnected: await events.add("reconnected")
            case .closed: await events.add("closed")
            }
        }
        return events
    }

    func testSendsAndReceivesEvents() async throws {
        let server = try TestWebSocketServer()
        let client = makeClient(url: try await server.start())
        let received = Recorder<Answer>()
        await client.on("Echo") { (answer: Answer) in await received.add(answer) }

        try await client.connect()
        try await client.send("Echo", Answer(messageId: 7, message: "Salam"))

        await eventually { await received.values == [Answer(messageId: 7, message: "Salam")] }
        await client.disconnect()
    }

    func testReconnectsAfterTheServerDrops() async throws {
        let server = try TestWebSocketServer()
        let client = makeClient(url: try await server.start())
        let events = await record(client)
        try await client.connect()

        server.dropAll()

        await eventually { await events.values == ["reconnecting", "reconnected"] }
        XCTAssertEqual(server.acceptedCount, 2)
        await client.disconnect()
    }

    /// Review finding 1: a disconnect from the `.reconnecting` handler must stop the reconnect.
    func testDisconnectFromTheReconnectingHandlerStopsTheReconnect() async throws {
        let server = try TestWebSocketServer()
        let client = makeClient(url: try await server.start())
        let events = Recorder<String>()
        await client.onConnectionEvent { [weak client] event in
            if case .reconnecting = event {
                await events.add("reconnecting")
                await client?.disconnect()
            } else {
                await events.add("other")
            }
        }
        try await client.connect()

        server.dropAll()

        await eventually { await events.values == ["reconnecting"] }
        try await Task.sleep(nanoseconds: 800_000_000)
        let finalEvents = await events.values
        XCTAssertEqual(finalEvents, ["reconnecting"])
        XCTAssertEqual(server.acceptedCount, 1)
        do {
            try await client.send("Echo", Answer(messageId: 1, message: "x"))
            XCTFail("Expected notConnected")
        } catch {
            guard case RealTimeError.notConnected = error else { return XCTFail("Unexpected \(error)") }
        }
    }

    /// Review finding 2: a connection whose pings go unanswered counts as dropped.
    func testUnansweredPingsCountAsADrop() async throws {
        let server = try TestWebSocketServer()
        let client = makeClient(
            url: try await server.start(),
            policy: RealTimeReconnectPolicy(delays: [0, 0.2], repeatsLastDelay: true),
            connectTimeout: 0.5
        )
        let events = await record(client)
        try await client.connect()

        server.answersPings = false
        await eventually { await events.values.first == "reconnecting" }
        server.answersPings = true

        await eventually { await events.values.last == "reconnected" }
        await client.disconnect()
    }

    /// Second review, finding A: a server that closes right after the reconnect's pong is noticed even
    /// with keep-alive pings off, and the client reconnects again.
    func testDropRightAfterAReconnectIsNotMissed() async throws {
        let server = try TestWebSocketServer()
        let client = makeClient(url: try await server.start(), pingInterval: nil)
        let events = await record(client)
        // Hold the gap between the pong and the try being recorded open, so the close lands in it.
        await client.setDidOpenForReconnect {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        try await client.connect()

        server.closesAfterFirstPong = 2
        server.dropAll()

        await eventually { await events.values == ["reconnecting", "reconnected", "reconnecting", "reconnected"] }
        XCTAssertEqual(server.acceptedCount, 3)
        await client.disconnect()
    }

    func testConnectTimesOutWhenTheServerNeverAnswers() async throws {
        let server = try TestWebSocketServer()
        server.answersPings = false
        let client = makeClient(url: try await server.start(), connectTimeout: 0.3)

        do {
            try await client.connect()
            XCTFail("Expected a timeout")
        } catch {
            guard case RealTimeError.timedOut = error else { return XCTFail("Unexpected \(error)") }
        }
        do {
            try await client.send("Echo", Answer(messageId: 1, message: "x"))
            XCTFail("Expected notConnected")
        } catch {
            guard case RealTimeError.notConnected = error else { return XCTFail("Unexpected \(error)") }
        }
    }

    func testClosesWhenThePolicyGivesUp() async throws {
        let server = try TestWebSocketServer()
        let client = makeClient(url: try await server.start(), policy: RealTimeReconnectPolicy(delays: [0, 0.1]), connectTimeout: 0.3)
        let events = await record(client)
        try await client.connect()

        server.stop()

        await eventually { await events.values == ["reconnecting", "closed"] }
    }
}

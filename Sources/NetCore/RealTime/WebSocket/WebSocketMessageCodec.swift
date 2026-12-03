//
//  WebSocketMessageCodec.swift
//  NetCore
//

import Foundation

/// How a plain WebSocket's frames map to named events. A plain WebSocket has no events of its own, so
/// every server agrees on some envelope; this protocol is where that envelope lives.
public protocol WebSocketMessageCodec: Sendable {
    /// The frame for a call.
    func encode(method: String, arguments: [any Encodable & Sendable]) throws -> URLSessionWebSocketTask.Message
    /// The event name and its payload's JSON, or `nil` for a frame to ignore.
    func decode(_ message: URLSessionWebSocketTask.Message) throws -> (event: String, payload: Data)?
}

/// The common JSON envelope `{"event": "name", "data": …}`. One argument goes as `data` itself,
/// several as an array, none as `null`. The key names are configurable.
///
/// The arguments are written by the configured `JSONEncoder` alone, so numbers go out as the encoder
/// writes them (no extra `JSONSerialization` pass that turns `40.4093` into `40.409300000000002`), and
/// its strategies apply to them. The envelope's own keys are written as given: a key strategy such as
/// `.convertToSnakeCase` changes the arguments' keys, never `eventKey` or `dataKey`.
///
/// `@unchecked Sendable`: the codec makes its own encoder, configures it once in `init` and never hands
/// it out, so nothing changes it while frames are encoded.
public struct JSONEnvelopeCodec: WebSocketMessageCodec, @unchecked Sendable {
    public let eventKey: String
    public let dataKey: String
    private let encoder: JSONEncoder

    /// - Parameter configureEncoder: sets the encoder's strategies (dates, keys, …) once.
    public init(
        eventKey: String = "event",
        dataKey: String = "data",
        configureEncoder: (JSONEncoder) -> Void = { _ in }
    ) {
        self.eventKey = eventKey
        self.dataKey = dataKey
        let encoder = JSONEncoder()
        configureEncoder(encoder)
        self.encoder = encoder
    }

    public func encode(method: String, arguments: [any Encodable & Sendable]) throws -> URLSessionWebSocketTask.Message {
        let data: Data
        switch arguments.count {
        case 0:
            data = Data("null".utf8)
        case 1:
            data = try encoder.encode(AnyRealTimeEncodable(arguments[0]))
        default:
            data = try encoder.encode(arguments.map(AnyRealTimeEncodable.init))
        }
        // The envelope around the arguments is plain JSON, so the encoder's key strategy cannot rename it.
        let plain = JSONEncoder()
        var frame = Data("{".utf8)
        frame += try plain.encode(eventKey)
        frame += Data(":".utf8)
        frame += try plain.encode(method)
        frame += Data(",".utf8)
        frame += try plain.encode(dataKey)
        frame += Data(":".utf8)
        frame += data
        frame += Data("}".utf8)
        guard let text = String(data: frame, encoding: .utf8) else {
            throw RealTimeError.invalidMessage("The frame is not UTF-8.")
        }
        return .string(text)
    }

    public func decode(_ message: URLSessionWebSocketTask.Message) throws -> (event: String, payload: Data)? {
        let frame: Data
        switch message {
        case .string(let text):
            frame = Data(text.utf8)
        case .data(let data):
            frame = data
        @unknown default:
            return nil
        }
        guard let envelope = try JSONSerialization.jsonObject(with: frame, options: [.fragmentsAllowed]) as? [String: Any],
              let event = envelope[eventKey] as? String else { return nil }
        let payload = envelope[dataKey] ?? NSNull()
        return (event, try JSONSerialization.data(withJSONObject: payload, options: [.fragmentsAllowed]))
    }
}

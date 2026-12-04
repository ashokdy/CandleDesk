import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public protocol WebSocketRequest: Sendable {
    associatedtype Event: Sendable
    func urlRequest() throws -> URLRequest
    var subscription: URLSessionWebSocketTask.Message? { get }
    var idleTimeout: Duration { get }
    func validateHandshake(_ response: HTTPURLResponse) throws
    func decode(_ data: Data, received: ContinuousClock.Instant) throws -> Event?
}

public extension WebSocketRequest {
    var subscription: URLSessionWebSocketTask.Message? { nil }
    var idleTimeout: Duration { .seconds(10) }
    func validateHandshake(_ response: HTTPURLResponse) throws {
        guard response.statusCode == 101 else { throw NetworkError.http(response.statusCode) }
    }
}

public struct WebSocketClient: Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) { self.session = session }

    /// A handler returns true only for a useful event; other frames do not extend the deadline.
    public func stream<Request: WebSocketRequest>(
        _ request: Request, onEvent: (Request.Event) async throws -> Bool
    ) async throws {
        let socket = session.webSocketTask(with: try request.urlRequest())
        socket.maximumMessageSize = 65_536
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }

        try await withTaskCancellationHandler {
            let clock = ContinuousClock()
            var deadline = clock.now.advanced(by: request.idleTimeout)
            if let subscription = request.subscription { try await socket.send(subscription) }
            while !Task.isCancelled {
                let message: URLSessionWebSocketTask.Message
                do {
                    message = try await receive(socket, deadline: deadline, clock: clock)
                } catch {
                    if let response = socket.response as? HTTPURLResponse {
                        try request.validateHandshake(response)
                    }
                    throw error
                }
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let payload): data = payload
                @unknown default: throw NetworkError.unsupportedFrame
                }
                let received = clock.now
                guard received < deadline else { throw NetworkError.timeout }
                if let event = try request.decode(data, received: received), try await onEvent(event) {
                    deadline = received.advanced(by: request.idleTimeout)
                }
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private func receive(
        _ socket: URLSessionWebSocketTask, deadline: ContinuousClock.Instant, clock: ContinuousClock
    ) async throws -> URLSessionWebSocketTask.Message {
        try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
            group.addTask { try await socket.receive() }
            group.addTask {
                try await clock.sleep(until: deadline)
                socket.cancel(with: .goingAway, reason: nil)
                throw NetworkError.timeout
            }
            defer { group.cancelAll() }
            guard let message = try await group.next() else { throw NetworkError.timeout }
            return message
        }
    }
}

public struct RetryPolicy: Sendable {
    private let maximumExponent: Int

    public init(maximumExponent: Int = 5) {
        self.maximumExponent = min(max(maximumExponent, 0), 20)
    }

    public func nextFailure(after failures: Int) -> Int {
        min(min(max(0, failures), maximumExponent) + 1, maximumExponent)
    }

    public func delay(failures: Int, jitter: Double) -> Duration {
        .seconds(Double(1 << min(max(failures, 0), maximumExponent)) + max(0, jitter))
    }
}

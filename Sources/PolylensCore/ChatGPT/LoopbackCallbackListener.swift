import Foundation
import Network

/// Listens on 127.0.0.1 for the browser's OAuth redirect — the only callback
/// the open-source sign-in flow accepts.
final class LoopbackCallbackListener: Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.kutomo.polylens.chatgpt-callback")
    private let callbacks: AsyncStream<[String: String]>
    private let continuation: AsyncStream<[String: String]>.Continuation

    init() throws {
        let parameters = NWParameters.tcp
        // Bound to loopback, so nothing outside this device can reach it.
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        (callbacks, continuation) = AsyncStream.makeStream()
    }

    /// Starts listening and returns the port the system assigned.
    func start() async throws -> UInt16 {
        let (states, stateContinuation) = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { stateContinuation.yield($0) }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: queue)
            receive(on: connection, buffer: Data())
        }
        listener.start(queue: queue)

        for await state in states {
            switch state {
            case .ready:
                if let port = listener.port?.rawValue { return port }
            case let .failed(error), let .waiting(error):
                throw error
            case .cancelled:
                throw CancellationError()
            default:
                continue
            }
        }
        throw CancellationError()
    }

    /// Waits for the callback that carries `state`. Anything else is ignored, so
    /// a stray local request can't end the attempt.
    func callback(state: String, timeout: Duration) async throws -> [String: String] {
        let timer = Task { [continuation] in
            try await Task.sleep(for: timeout)
            continuation.finish()
        }
        defer { timer.cancel() }
        for await parameters in callbacks where parameters["state"] == state {
            return parameters
        }
        try Task.checkCancellation()
        throw PolylensError.chatGPTSignInFailed("The browser sign-in wasn't finished in time. Try again.")
    }

    func cancel() {
        listener.cancel()
    }

    static func parameters(fromRequest request: String) -> [String: String]? {
        let requestLine = request.prefix { !$0.isNewline }.split(separator: " ")
        guard requestLine.count >= 2, requestLine[0] == "GET",
              let components = URLComponents(string: "http://127.0.0.1\(requestLine[1])"),
              components.path == ChatGPTOAuth.callbackPath
        else { return nil }
        return (components.queryItems ?? []).reduce(into: [:]) { $0[$1.name] = $1.value }
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            let buffer = buffer + (data ?? Data())
            guard buffer.range(of: Data("\r\n\r\n".utf8)) != nil else {
                if isComplete || error != nil || buffer.count > 65_536 { return connection.cancel() }
                return receive(on: connection, buffer: buffer)
            }

            let parameters = Self.parameters(fromRequest: String(decoding: buffer, as: UTF8.self))
            let body = parameters == nil ? "Not found" : "You can close this window and return to Polylens."
            let response = [
                "HTTP/1.1 \(parameters == nil ? "404 Not Found" : "200 OK")",
                "Content-Type: text/plain; charset=utf-8",
                "Content-Length: \(body.utf8.count)",
                "Cache-Control: no-store",
                "Referrer-Policy: no-referrer",
                "Connection: close",
                "",
                body
            ].joined(separator: "\r\n")
            connection.send(content: Data(response.utf8), completion: .contentProcessed { [continuation] _ in
                connection.cancel()
                if let parameters { continuation.yield(parameters) }
            })
        }
    }
}

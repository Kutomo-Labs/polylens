import Foundation
import Network
import Synchronization

/// Listens on 127.0.0.1 for the browser's OAuth redirect — the only callback
/// the open-source sign-in flow accepts.
final class LoopbackCallbackListener: Sendable {
    private struct State {
        var listener: NWListener?
        /// Kept here, because a listener whose socket was closed has none.
        var port: NWEndpoint.Port?
        var isCanceled = false
    }

    private let state = Mutex(State())
    private let completionURL: URL?
    private let queue = DispatchQueue(label: "com.kutomo.polylens.chatgpt-callback")
    private let callbacks: AsyncStream<[String: String]>
    private let continuation: AsyncStream<[String: String]>.Continuation

    /// `completionURL` is where the browser goes after the callback, for a sign-in
    /// sheet that closes itself when it sees that URL.
    init(completionURL: URL? = nil) {
        self.completionURL = completionURL
        (callbacks, continuation) = AsyncStream.makeStream()
    }

    /// Starts listening and returns the port the system assigned.
    func start() async throws -> UInt16 {
        try await listen(on: .any)
    }

    /// Listens again on the same port. iOS can close an app's sockets while it's
    /// suspended, for example while the user looks up a login code elsewhere.
    func restart() async throws {
        let (current, port) = state.withLock { ($0.listener, $0.port) }
        guard let port else { return }
        current?.cancel()
        // The old socket takes a moment to let go of the port.
        for _ in 0 ..< 20 {
            try await Task.sleep(for: .milliseconds(50))
            if state.withLock({ $0.isCanceled }) { return }
            if (try? await listen(on: port)) != nil { return }
        }
        throw PolylensError.chatGPTSignInFailed("Polylens can't receive the browser's answer anymore. Try again.")
    }

    private func listen(on port: NWEndpoint.Port) async throws -> UInt16 {
        let parameters = NWParameters.tcp
        // Bound to loopback, so nothing outside this device can reach it.
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        parameters.allowLocalEndpointReuse = port != .any
        let listener = try NWListener(using: parameters)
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
                guard let port = listener.port else { continue }
                let isCanceled = self.state.withLock {
                    if !$0.isCanceled { ($0.listener, $0.port) = (listener, port) }
                    return $0.isCanceled
                }
                guard !isCanceled else {
                    listener.cancel()
                    throw CancellationError()
                }
                return port.rawValue
            case let .failed(error), let .waiting(error):
                listener.cancel()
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
        state.withLock {
            $0.isCanceled = true
            $0.listener?.cancel()
            $0.listener = nil
        }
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
            let status = parameters == nil ? "404 Not Found" : completionURL == nil ? "200 OK" : "302 Found"
            let location = parameters == nil ? nil : completionURL.map { "Location: \($0.absoluteString)" }
            let response = ([
                "HTTP/1.1 \(status)",
                location
            ] as [String?]).compactMap(\.self) + [
                "Content-Type: text/plain; charset=utf-8",
                "Content-Length: \(body.utf8.count)",
                "Cache-Control: no-store",
                "Referrer-Policy: no-referrer",
                "Connection: close",
                "",
                body
            ]
            connection.send(content: Data(response.joined(separator: "\r\n").utf8), completion: .contentProcessed { [continuation] _ in
                connection.cancel()
                if let parameters { continuation.yield(parameters) }
            })
        }
    }
}

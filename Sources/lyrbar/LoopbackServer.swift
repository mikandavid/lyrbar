import Foundation
import Network

/// A one-shot HTTP server bound only to IPv4 loopback. It accepts exactly the
/// OAuth callback shape that was issued by `SpotifyAuth`, then shuts down.
final class LoopbackServer: @unchecked Sendable {
    enum ServerError: LocalizedError, Equatable {
        case listenerFailed(String)
        case portInUse(UInt16)
        case authorizationDenied(String)
        case invalidCallback
        case stateMismatch
        case timedOut
        case cancelled
        case alreadyStarted

        var errorDescription: String? {
            switch self {
            case .listenerFailed(let message):
                return "Could not start the local Spotify login callback: \(message)"
            case .portInUse(let port):
                return "Another app is using port \(port), which Lyrbar needs for a moment to log in. Jupyter often does. Quit that app and try again."
            case .authorizationDenied(let reason):
                return reason.isEmpty
                    ? "Spotify authorization was declined."
                    : "Spotify authorization was declined (\(reason))."
            case .invalidCallback:
                return "Spotify returned an invalid authorization callback. Please try again."
            case .stateMismatch:
                return "Spotify login could not be verified. Please start the login again."
            case .timedOut:
                return "Spotify login timed out. Please try again."
            case .cancelled:
                return "Spotify login was cancelled."
            case .alreadyStarted:
                return "A Spotify login callback is already being awaited."
            }
        }
    }

    private static let maximumRequestSize = 16 * 1024
    private static let headerTerminator = Data([13, 10, 13, 10])

    private let queue = DispatchQueue(label: "com.lyrbar.oauth-loopback")
    private var listener: NWListener?
    private var continuation: CheckedContinuation<String, Error>?
    private var timeoutWorkItem: DispatchWorkItem?
    private var onReady: (() -> Void)?
    private var expectedState = ""
    private var callbackPath = "/callback"
    private var started = false
    private var finished = false
    private var cancellationRequested = false

    /// Starts listening before invoking `onReady`, then waits for a verified
    /// callback. Cancellation and timeout always close the listener and resume
    /// the continuation exactly once.
    func waitForCode(
        port: UInt16,
        expectedState: String,
        callbackPath: String = "/callback",
        timeout: TimeInterval = 180,
        onReady: @escaping () -> Void = {}
    ) async throws -> String {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    startLocked(
                        port: port,
                        expectedState: expectedState,
                        callbackPath: callbackPath,
                        timeout: timeout,
                        onReady: onReady,
                        continuation: continuation
                    )
                }
            }
        }, onCancel: { [weak self] in
            self?.cancel()
        })
    }

    func cancel() {
        queue.async { [weak self] in
            guard let self else { return }
            cancellationRequested = true
            if started {
                finishLocked(.failure(ServerError.cancelled))
            }
        }
    }

    private func startLocked(
        port: UInt16,
        expectedState: String,
        callbackPath: String,
        timeout: TimeInterval,
        onReady: @escaping () -> Void,
        continuation: CheckedContinuation<String, Error>
    ) {
        guard !started else {
            continuation.resume(throwing: ServerError.alreadyStarted)
            return
        }
        started = true
        self.continuation = continuation

        guard !cancellationRequested else {
            finishLocked(.failure(ServerError.cancelled))
            return
        }
        guard !expectedState.isEmpty,
              let nwPort = NWEndpoint.Port(rawValue: port),
              timeout > 0 else {
            finishLocked(.failure(ServerError.invalidCallback))
            return
        }

        self.expectedState = expectedState
        self.callbackPath = Self.normalizedPath(callbackPath)
        self.onReady = onReady

        do {
            let parameters = NWParameters.tcp
            // Keep the callback port exclusive while authorization is active.
            // A second local listener must not share delivery of OAuth traffic.
            parameters.allowLocalEndpointReuse = false
            parameters.requiredLocalEndpoint = .hostPort(
                host: NWEndpoint.Host("127.0.0.1"),
                port: nwPort
            )
            let listener = try NWListener(using: parameters)
            self.listener = listener

            listener.newConnectionHandler = { [weak self] connection in
                self?.handleLocked(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let ready = self.onReady
                    self.onReady = nil
                    ready?()
                case .failed(.posix(.EADDRINUSE)), .waiting(.posix(.EADDRINUSE)):
                    self.finishLocked(.failure(ServerError.portInUse(port)))
                case .failed(let error):
                    self.finishLocked(.failure(ServerError.listenerFailed(error.localizedDescription)))
                case .cancelled where !self.finished:
                    self.finishLocked(.failure(ServerError.cancelled))
                default:
                    break
                }
            }

            let timeoutItem = DispatchWorkItem { [weak self] in
                self?.finishLocked(.failure(ServerError.timedOut))
            }
            timeoutWorkItem = timeoutItem
            queue.asyncAfter(deadline: .now() + timeout, execute: timeoutItem)
            listener.start(queue: queue)
        } catch {
            finishLocked(.failure(ServerError.listenerFailed(error.localizedDescription)))
        }
    }

    private func handleLocked(_ connection: NWConnection) {
        guard !finished else {
            connection.cancel()
            return
        }
        connection.start(queue: queue)
        receiveRequestLocked(from: connection, accumulated: Data())
    }

    private func receiveRequestLocked(from connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) {
            [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection else { return }

            var request = accumulated
            if let data { request.append(data) }

            if request.count > Self.maximumRequestSize {
                respond(
                    connection,
                    status: "431 Request Header Fields Too Large",
                    page: .invalidRequest
                )
                return
            }

            if let range = request.range(of: Self.headerTerminator) {
                let headers = request[..<range.lowerBound]
                handleRequestLocked(Data(headers), from: connection)
                return
            }

            if error != nil || isComplete {
                respond(connection, status: "400 Bad Request", page: .invalidRequest)
                return
            }

            receiveRequestLocked(from: connection, accumulated: request)
        }
    }

    private func handleRequestLocked(_ headerData: Data, from connection: NWConnection) {
        guard let request = String(data: headerData, encoding: .utf8),
              let requestLine = request.components(separatedBy: "\r\n").first else {
            respond(connection, status: "400 Bad Request", page: .invalidRequest)
            return
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3 else {
            respond(connection, status: "400 Bad Request", page: .invalidRequest)
            return
        }
        guard parts[0] == "GET" else {
            respond(
                connection,
                status: "405 Method Not Allowed",
                page: .invalidRequest,
                additionalHeaders: ["Allow: GET"]
            )
            return
        }

        let target = String(parts[1])
        guard target.hasPrefix("/"),
              let components = URLComponents(string: "http://127.0.0.1\(target)") else {
            respond(connection, status: "400 Bad Request", page: .invalidRequest)
            return
        }

        // Browsers commonly ask for /favicon.ico. Reject unrelated paths but
        // keep waiting for the actual OAuth callback.
        guard Self.normalizedPath(components.path) == callbackPath else {
            respond(connection, status: "404 Not Found", page: .notFound)
            return
        }

        let items = components.queryItems ?? []
        let states = items.filter { $0.name == "state" }
        guard states.count == 1, states[0].value == expectedState else {
            respond(connection, status: "400 Bad Request", page: .verificationFailed)
            // An unrelated or stale local request must not be able to cancel
            // the legitimate browser callback that may still be in flight.
            return
        }

        let errors = items.filter { $0.name == "error" }
        let codes = items.filter { $0.name == "code" }
        if errors.count == 1, codes.isEmpty {
            // Never reflect the query value into the HTML response.
            respond(connection, status: "400 Bad Request", page: .authorizationDenied)
            let reason = Self.safeOAuthErrorCode(errors[0].value)
            finishLocked(.failure(ServerError.authorizationDenied(reason)))
            return
        }

        guard errors.isEmpty,
              codes.count == 1,
              let code = codes[0].value,
              !code.isEmpty else {
            respond(connection, status: "400 Bad Request", page: .invalidCallback)
            finishLocked(.failure(ServerError.invalidCallback))
            return
        }

        respond(connection, status: "200 OK", page: .success)
        finishLocked(.success(code))
    }

    private enum ResponsePage {
        case success
        case authorizationDenied
        case verificationFailed
        case invalidCallback
        case invalidRequest
        case notFound

        var title: String {
            switch self {
            case .success: return "Lyrbar is connected"
            case .authorizationDenied: return "Authorization declined"
            case .verificationFailed: return "Login could not be verified"
            case .invalidCallback: return "Invalid Spotify callback"
            case .invalidRequest: return "Invalid request"
            case .notFound: return "Not found"
            }
        }

        var message: String {
            switch self {
            case .success: return "You can close this tab and return to Lyrbar."
            case .authorizationDenied: return "Return to Lyrbar to try again."
            case .verificationFailed: return "Return to Lyrbar and start login again."
            case .invalidCallback: return "Return to Lyrbar and start login again."
            case .invalidRequest: return "This local endpoint only accepts the Spotify login callback."
            case .notFound: return "There is nothing at this local address."
            }
        }
    }

    private func respond(
        _ connection: NWConnection,
        status: String,
        page: ResponsePage,
        additionalHeaders: [String] = []
    ) {
        let body = Self.htmlBody(page)
        var headers = [
            "HTTP/1.1 \(status)",
            "Content-Type: text/html; charset=utf-8",
            "Content-Length: \(body.utf8.count)",
            "Cache-Control: no-store, max-age=0",
            "Pragma: no-cache",
            "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'",
            "Referrer-Policy: no-referrer",
            "X-Content-Type-Options: nosniff",
            "X-Frame-Options: DENY",
        ]
        headers.append(contentsOf: additionalHeaders)
        headers.append("Connection: close")
        let response = headers.joined(separator: "\r\n") + "\r\n\r\n" + body

        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func finishLocked(_ result: Result<String, Error>) {
        guard !finished else { return }
        finished = true
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        onReady = nil
        listener?.cancel()
        listener = nil

        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(with: result)
    }

    private static func normalizedPath(_ path: String) -> String {
        guard !path.isEmpty else { return "/" }
        if path.count > 1, path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }

    private static func safeOAuthErrorCode(_ value: String?) -> String {
        guard let value else { return "" }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let filtered = value.unicodeScalars.filter { allowed.contains($0) }
        return String(String.UnicodeScalarView(filtered)).prefix(64).description
    }

    /// All interpolated strings are selected from the private `ResponsePage`
    /// enum; no request or OAuth query content can reach the document.
    private static func htmlBody(_ page: ResponsePage) -> String {
        """
        <!doctype html><html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(page.title)</title><style>
        :root{color-scheme:light dark}body{font-family:-apple-system,BlinkMacSystemFont,system-ui,sans-serif;
        background:Canvas;color:CanvasText;display:flex;align-items:center;justify-content:center;
        min-height:100vh;margin:0}.card{max-width:30rem;text-align:center;padding:2rem 3rem;
        border:1px solid color-mix(in srgb,CanvasText 14%,transparent);border-radius:16px}
        h1{margin:0 0 .6rem;font-size:1.35rem}p{margin:0;opacity:.75;line-height:1.45}</style></head>
        <body><main class="card"><h1>\(page.title)</h1><p>\(page.message)</p></main></body></html>
        """
    }
}

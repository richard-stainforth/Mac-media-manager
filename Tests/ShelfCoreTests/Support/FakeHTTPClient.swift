import Foundation
@testable import ShelfCore

/// Deterministic `HTTPClientProtocol` test double enforcing `NetworkPolicy.validate`
/// on every request and simulated redirect target, recording call telemetry, and redacting secrets.
final class FakeHTTPClient: HTTPClientProtocol, @unchecked Sendable {
    enum Step: Sendable {
        case response(HTTPResponse)
        case redirect(to: URL)
        case error(Error)
    }

    struct RecordedRequest: Sendable, Equatable {
        let url: URL
        let allowedHosts: Set<String>
    }

    static let validJPEGData: Data = {
        // Minimal valid JPEG header (SOI + APP0 JFIF) + EOI marker.
        let bytes: [UInt8] = [
            0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10,
            0x4A, 0x46, 0x49, 0x46, 0x00, 0x01,
            0x01, 0x00, 0x00, 0x01, 0x00, 0x01,
            0x00, 0x00, 0xFF, 0xD9
        ]
        return Data(bytes)
    }()

    private struct Route {
        let matches: @Sendable (URL) -> Bool
        var queue: [Step]
        let fallback: Step?
    }

    private let lock = NSLock()
    private var routes: [Route] = []
    private var defaultQueue: [Step] = []
    private var defaultHandler: (@Sendable (URL) -> Step)?
    private var _recordedRequests: [RecordedRequest] = []
    private var _validatedURLs: [URL] = []

    init(defaultResponse: HTTPResponse? = nil) {
        if let defaultResponse {
            self.defaultHandler = { _ in .response(defaultResponse) }
        }
    }

    var requestedURLs: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedRequests.map(\.url)
    }

    var validatedURLs: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return _validatedURLs
    }

    var recordedRequests: [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedRequests
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _recordedRequests.count
    }

    func enqueue(_ steps: [Step]) {
        lock.lock()
        defer { lock.unlock() }
        defaultQueue.append(contentsOf: steps)
    }

    func enqueueJSON(_ json: String, statusCode: Int = 200, headers: [String: String] = [:]) {
        enqueue([.response(HTTPResponse(statusCode: statusCode, headers: headers, body: Data(json.utf8)))])
    }

    func enqueueRoute(
        matching predicate: @escaping @Sendable (URL) -> Bool,
        steps: [Step],
        fallback: Step? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        routes.append(Route(matches: predicate, queue: steps, fallback: fallback))
    }

    func enqueuePath(_ pathSubstring: String, json: String, statusCode: Int = 200, headers: [String: String] = [:]) {
        let response = HTTPResponse(statusCode: statusCode, headers: headers, body: Data(json.utf8))
        enqueueRoute(
            matching: { $0.path.contains(pathSubstring) },
            steps: [.response(response)],
            fallback: .response(response)
        )
    }

    func setDefaultHandler(_ handler: @escaping @Sendable (URL) -> Step) {
        lock.lock()
        defer { lock.unlock() }
        defaultHandler = handler
    }

    func resetCounts() {
        lock.lock()
        defer { lock.unlock() }
        _recordedRequests.removeAll()
        _validatedURLs.removeAll()
    }

    func get(
        url: URL,
        allowedHosts: Set<String> = NetworkPolicy.defaultAllowedHosts,
        redactSecret: String? = nil
    ) async throws -> HTTPResponse {
        try await resolve(url: url, allowedHosts: allowedHosts, redactSecret: redactSecret, redirectsRemaining: 5)
    }

    private func resolve(
        url: URL,
        allowedHosts: Set<String>,
        redactSecret: String?,
        redirectsRemaining: Int
    ) async throws -> HTTPResponse {
        lock.withLock {
            _recordedRequests.append(RecordedRequest(url: url, allowedHosts: allowedHosts))
        }

        try NetworkPolicy.validate(url, allowedHosts: allowedHosts)

        let step = lock.withLock { () -> Step? in
            _validatedURLs.append(url)
            return nextStep(for: url)
        }

        guard let step else {
            throw NetworkPolicyError.invalidPayload(
                NetworkPolicy.redact("No canned response configured for \(url.absoluteString)", secret: redactSecret)
            )
        }

        switch step {
        case let .response(response):
            return response

        case let .error(error):
            throw NetworkPolicy.sanitiseError(error, secret: redactSecret)

        case let .redirect(targetURL):
            guard redirectsRemaining > 0 else {
                throw NetworkPolicyError.transportError("Too many redirects.")
            }
            // Enforce allowlist on simulated redirect targets before following.
            try NetworkPolicy.validate(targetURL, allowedHosts: allowedHosts)
            return try await resolve(
                url: targetURL,
                allowedHosts: allowedHosts,
                redactSecret: redactSecret,
                redirectsRemaining: redirectsRemaining - 1
            )
        }
    }

    private func nextStep(for url: URL) -> Step? {
        for index in routes.indices where routes[index].matches(url) {
            if !routes[index].queue.isEmpty {
                return routes[index].queue.removeFirst()
            }
            if let fallback = routes[index].fallback {
                return fallback
            }
        }
        if !defaultQueue.isEmpty {
            return defaultQueue.removeFirst()
        }
        return defaultHandler?(url)
    }
}

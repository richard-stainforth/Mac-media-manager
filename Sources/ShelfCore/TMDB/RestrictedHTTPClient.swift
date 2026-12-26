import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct HTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    public func headerValue(_ name: String) -> String? {
        let target = name.lowercased()
        for (key, value) in headers where key.lowercased() == target {
            return value
        }
        return nil
    }
}

public protocol HTTPClientProtocol: Sendable {
    func get(url: URL, allowedHosts: Set<String>, redactSecret: String?) async throws -> HTTPResponse
}

public extension HTTPClientProtocol {
    func get(url: URL) async throws -> HTTPResponse {
        try await get(url: url, allowedHosts: NetworkPolicy.defaultAllowedHosts, redactSecret: nil)
    }
}

public final class RedirectPolicyDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private struct TaskState {
        let allowedHosts: Set<String>
        var rejectedRedirect: Bool
    }

    private let lock = NSLock()
    private let defaultAllowedHosts: Set<String>
    private var states: [Int: TaskState] = [:]

    public init(defaultAllowedHosts: Set<String> = NetworkPolicy.defaultAllowedHosts) {
        self.defaultAllowedHosts = defaultAllowedHosts
        super.init()
    }

    func register(taskID: Int, allowedHosts: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        states[taskID] = TaskState(allowedHosts: allowedHosts, rejectedRedirect: false)
    }

    func consumeRejectedRedirect(taskID: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return states.removeValue(forKey: taskID)?.rejectedRedirect ?? false
    }

    private func allowedHosts(for taskID: Int) -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return states[taskID]?.allowedHosts ?? defaultAllowedHosts
    }

    private func markRejected(taskID: Int) {
        lock.lock()
        defer { lock.unlock() }
        if var existing = states[taskID] {
            existing.rejectedRedirect = true
            states[taskID] = existing
        } else {
            states[taskID] = TaskState(allowedHosts: defaultAllowedHosts, rejectedRedirect: true)
        }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let hosts = allowedHosts(for: task.taskIdentifier)
        guard let newURL = request.url else {
            markRejected(taskID: task.taskIdentifier)
            completionHandler(nil)
            return
        }

        do {
            try NetworkPolicy.validate(newURL, allowedHosts: hosts)
            completionHandler(request)
        } catch {
            markRejected(taskID: task.taskIdentifier)
            completionHandler(nil)
        }
    }
}

private final class DataTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var taskID: Int?
    private var cancelled = false

    func set(_ task: URLSessionDataTask) {
        lock.lock()
        self.task = task
        self.taskID = task.taskIdentifier
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }

    var identifier: Int? {
        lock.lock()
        defer { lock.unlock() }
        return taskID
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = task
        lock.unlock()
        current?.cancel()
    }
}

public final class RestrictedHTTPClient: HTTPClientProtocol, @unchecked Sendable {
    private let session: URLSession
    private let delegate: RedirectPolicyDelegate
    private let timeoutInterval: TimeInterval

    public init(
        configuration: URLSessionConfiguration = .ephemeral,
        timeoutInterval: TimeInterval = 30
    ) {
        let sessionConfig = (configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        sessionConfig.httpCookieStorage = nil
        sessionConfig.httpShouldSetCookies = false
        sessionConfig.urlCredentialStorage = nil
        sessionConfig.urlCache = nil
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData

        let delegate = RedirectPolicyDelegate()
        self.delegate = delegate
        self.session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: nil)
        self.timeoutInterval = timeoutInterval
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    public func get(
        url: URL,
        allowedHosts: Set<String> = NetworkPolicy.defaultAllowedHosts,
        redactSecret: String? = nil
    ) async throws -> HTTPResponse {
        try NetworkPolicy.validate(url, allowedHosts: allowedHosts)

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeoutInterval
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let taskBox = DataTaskBox()

        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPResponse, Error>) in
                    let delegate = self.delegate
                    let task = self.session.dataTask(with: request) { data, response, error in
                        let redirectRejected: Bool
                        if let taskID = taskBox.identifier {
                            redirectRejected = delegate.consumeRejectedRedirect(taskID: taskID)
                        } else {
                            redirectRejected = false
                        }

                        if redirectRejected {
                            continuation.resume(throwing: NetworkPolicyError.disallowedHost)
                            return
                        }
                        if let error {
                            continuation.resume(throwing: NetworkPolicy.sanitiseError(error, secret: redactSecret))
                            return
                        }
                        guard let httpResponse = response as? HTTPURLResponse else {
                            continuation.resume(throwing: NetworkPolicyError.invalidPayload("Expected HTTP response."))
                            return
                        }

                        var headers: [String: String] = [:]
                        for (rawKey, rawValue) in httpResponse.allHeaderFields {
                            let key = String(describing: rawKey)
                            let value = String(describing: rawValue)
                            headers[key] = value
                        }

                        continuation.resume(returning: HTTPResponse(
                            statusCode: httpResponse.statusCode,
                            headers: headers,
                            body: data ?? Data()
                        ))
                    }

                    delegate.register(taskID: task.taskIdentifier, allowedHosts: allowedHosts)
                    taskBox.set(task)
                    task.resume()
                }
            } onCancel: {
                taskBox.cancel()
            }
        } catch {
            throw NetworkPolicy.sanitiseError(error, secret: redactSecret)
        }
    }
}

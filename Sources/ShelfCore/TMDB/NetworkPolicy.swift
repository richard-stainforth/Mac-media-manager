import Foundation

public enum NetworkPolicyError: Error, Sendable, Equatable, CustomStringConvertible {
    case disallowedHost
    case httpStatus(Int, retryAfterSeconds: TimeInterval?)
    case transportError(String)
    case invalidPayload(String)
    case missingAPIKey

    public var description: String {
        switch self {
        case .disallowedHost:
            return "Blocked outbound request to a disallowed host or insecure scheme."
        case let .httpStatus(code, retryAfterSeconds):
            if let retryAfterSeconds {
                let rounded = Int(retryAfterSeconds.rounded(.up))
                return "TMDB returned HTTP \(code) (retry after \(rounded)s)."
            }
            return "TMDB returned HTTP \(code)."
        case let .transportError(message):
            return "Network transport error: \(message)"
        case let .invalidPayload(message):
            return "Invalid response payload: \(message)"
        case .missingAPIKey:
            return "TMDB API v3 key is not configured."
        }
    }
}

public enum NetworkPolicy {
    public static let defaultAllowedHosts: Set<String> = [
        "api.themoviedb.org",
        "image.tmdb.org"
    ]

    public static let imageOnlyHosts: Set<String> = [
        "image.tmdb.org"
    ]

    public static func validate(_ url: URL, allowedHosts: Set<String> = defaultAllowedHosts) throws {
        // Reject userinfo, backslashes, whitespace, and authority parser discrepancies before checking the host.
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let urlHost = url.host?.lowercased(),
              !urlHost.isEmpty else {
            throw NetworkPolicyError.disallowedHost
        }

        let raw = url.absoluteString
        guard let schemeRange = raw.range(of: "://") else {
            throw NetworkPolicyError.disallowedHost
        }
        let afterScheme = raw[schemeRange.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        guard !authority.isEmpty,
              !authority.contains("@"),
              !authority.contains("\\"),
              !authority.contains(where: { $0.isWhitespace }) else {
            throw NetworkPolicyError.disallowedHost
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              let componentHost = components.host?.lowercased(),
              !componentHost.isEmpty,
              componentHost == urlHost else {
            throw NetworkPolicyError.disallowedHost
        }

        if let port = components.port, port != 443 {
            throw NetworkPolicyError.disallowedHost
        }

        let normalisedAllowed = Set(allowedHosts.map { $0.lowercased() })
        guard normalisedAllowed.contains(componentHost) else {
            throw NetworkPolicyError.disallowedHost
        }
    }

    public static func redact(_ text: String, secret: String? = nil) -> String {
        var result = text

        // Redact literal secret and percent-encoded variants before regex cleanup.
        if let secret {
            for candidate in secretVariants(for: secret) {
                result = result.replacingOccurrences(of: candidate, with: "[REDACTED]")
            }
        }

        result = replacingRegex(
            in: result,
            pattern: #"(?i)([?&]|^|\b)(api_key=)([^&#\s"')>,]+)"#,
            with: "$1$2[REDACTED]"
        )
        result = replacingRegex(
            in: result,
            pattern: #"(?i)(api_key%3D)((?:(?!%26|&|#|%23|\s|"|'|\)|>|,).)+)"#,
            with: "$1[REDACTED]"
        )

        return result
    }

    public static func sanitiseError(_ error: Error, secret: String? = nil) -> Error {
        if error is CancellationError {
            return CancellationError()
        }

        if let policyError = error as? NetworkPolicyError {
            switch policyError {
            case .disallowedHost:
                return NetworkPolicyError.disallowedHost
            case .missingAPIKey:
                return NetworkPolicyError.missingAPIKey
            case let .httpStatus(code, retryAfterSeconds):
                return NetworkPolicyError.httpStatus(code, retryAfterSeconds: retryAfterSeconds)
            case let .transportError(message):
                return NetworkPolicyError.transportError(redact(message, secret: secret))
            case let .invalidPayload(message):
                return NetworkPolicyError.invalidPayload(redact(message, secret: secret))
            }
        }

        let nsError = error as NSError
        let failingURLKeys = [
            NSURLErrorFailingURLStringErrorKey,
            "NSErrorFailingURLStringKey",
            NSURLErrorFailingURLErrorKey,
            "NSErrorFailingURLKey"
        ]

        var failingStrings: [String] = []
        for key in failingURLKeys {
            if let value = nsError.userInfo[key] as? String, !value.isEmpty {
                failingStrings.append(value)
            } else if let url = nsError.userInfo[key] as? URL, !url.absoluteString.isEmpty {
                failingStrings.append(url.absoluteString)
            }
        }

        // Never return the original NSError/URLError so failing URL userInfo keys cannot leak.
        var message = nsError.localizedDescription
        for failing in failingStrings.sorted(by: { $0.count > $1.count }) {
            message = message.replacingOccurrences(of: failing, with: "[REDACTED_URL]")
        }
        message = redact(message, secret: secret).trimmingCharacters(in: .whitespacesAndNewlines)

        if message.isEmpty {
            message = "Request failed (\(nsError.domain) code \(nsError.code))."
        }

        return NetworkPolicyError.transportError(message)
    }

    private static func secretVariants(for secret: String) -> [String] {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        var set: Set<String> = []
        for value in [secret, trimmed] where !value.isEmpty {
            set.insert(value)
            if let queryEncoded = value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               !queryEncoded.isEmpty {
                set.insert(queryEncoded)
            }
            if let strictEncoded = value.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved),
               !strictEncoded.isEmpty {
                set.insert(strictEncoded)
                set.insert(strictEncoded.lowercased())
            }
        }
        return set.sorted { $0.count > $1.count }
    }

    private static let rfc3986Unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    private static func replacingRegex(in text: String, pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import ShelfCore

@Suite("TMDB Outbound Allowlist & Secret Redaction Tests")
struct TMDBAllowlistTests {
    @Test("Allows HTTPS api.themoviedb.org and image.tmdb.org URLs")
    func allowsApprovedTMDBHosts() throws {
        let apiURL = try #require(URL(string: "https://api.themoviedb.org/3/search/movie?query=Avatar&year=2009"))
        let imageURL = try #require(URL(string: "https://image.tmdb.org/t/p/w185/poster123.jpg"))

        try NetworkPolicy.validate(apiURL)
        try NetworkPolicy.validate(imageURL)
        try NetworkPolicy.validate(imageURL, allowedHosts: NetworkPolicy.imageOnlyHosts)
        #expect(throws: NetworkPolicyError.disallowedHost) {
            try NetworkPolicy.validate(apiURL, allowedHosts: NetworkPolicy.imageOnlyHosts)
        }
    }

    @Test("Rejects non-HTTPS, third-party hosts, subdomains, file URLs, userinfo, and non-443 ports")
    func rejectsDisallowedURLs() throws {
        let disallowed = [
            "http://api.themoviedb.org/3/search/movie?query=Avatar",
            "https://evil.example.com/3/search/movie",
            "https://api.themoviedb.org.evil.com/3/search/movie",
            "https://www.imdb.com/title/tt0499549/",
            "file:///etc/passwd",
            "https://user:pass@api.themoviedb.org/3/movie/19995",
            "https://api.themoviedb.org:8443/3/movie/19995"
        ]

        for raw in disallowed {
            let url = try #require(URL(string: raw))
            #expect(throws: NetworkPolicyError.disallowedHost) {
                try NetworkPolicy.validate(url)
            }
        }
    }

    @Test("Rejects disallowed URLs in RestrictedHTTPClient and FakeHTTPClient before transport")
    func restrictedHTTPClientRejectsAsync() async throws {
        let client = RestrictedHTTPClient()
        let fakeClient = FakeHTTPClient(defaultResponse: HTTPResponse(statusCode: 200, body: Data("{}".utf8)))
        let disallowed = [
            "http://api.themoviedb.org/3/search/movie",
            "https://evil.example.com/api",
            "https://api.themoviedb.org.evil.com/3/movie/1",
            "https://www.imdb.com/title/tt0133093/",
            "file:///etc/passwd"
        ]

        for raw in disallowed {
            let url = try #require(URL(string: raw))
            await #expect(throws: NetworkPolicyError.disallowedHost) {
                _ = try await client.get(url: url)
            }
            await #expect(throws: NetworkPolicyError.disallowedHost) {
                _ = try await fakeClient.get(url: url)
            }
        }
        #expect(fakeClient.validatedURLs.isEmpty)
    }

    @Test("Rejects redirects to disallowed hosts and follows redirects to allowed hosts")
    func rejectsDisallowedRedirects() async throws {
        let startURL = try #require(URL(string: "https://api.themoviedb.org/3/search/movie?query=Matrix"))
        let disallowedTargets = [
            "https://evil.example.com/redirect",
            "http://api.themoviedb.org/3/search/movie",
            "https://api.themoviedb.org.evil.com/3/search/movie",
            "https://www.imdb.com/title/tt0133093/"
        ]

        for targetRaw in disallowedTargets {
            let targetURL = try #require(URL(string: targetRaw))
            let fakeHTTP = FakeHTTPClient()
            fakeHTTP.enqueue([
                .redirect(to: targetURL),
                .response(HTTPResponse(statusCode: 200, body: Data("ok".utf8)))
            ])
            await #expect(throws: NetworkPolicyError.disallowedHost) {
                _ = try await fakeHTTP.get(url: startURL)
            }
            #expect(fakeHTTP.requestCount == 1)
        }

        // Allowed redirect succeeds.
        let allowedTarget = try #require(URL(string: "https://image.tmdb.org/t/p/w185/ok.jpg"))
        let fakeHTTP = FakeHTTPClient()
        fakeHTTP.enqueue([
            .redirect(to: allowedTarget),
            .response(HTTPResponse(statusCode: 200, body: FakeHTTPClient.validJPEGData))
        ])
        let response = try await fakeHTTP.get(url: startURL)
        #expect(response.statusCode == 200)
        #expect(fakeHTTP.requestedURLs == [startURL, allowedTarget])
    }

    @Test("RedirectPolicyDelegate rejects redirects to disallowed hosts")
    func redirectPolicyDelegateEnforcesAllowlist() throws {
        let delegate = RedirectPolicyDelegate(defaultAllowedHosts: NetworkPolicy.defaultAllowedHosts)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let initialURL = try #require(URL(string: "https://api.themoviedb.org/3/movie/603"))
        let task = session.dataTask(with: initialURL)
        defer { task.cancel() }

        delegate.register(taskID: task.taskIdentifier, allowedHosts: NetworkPolicy.defaultAllowedHosts)
        let httpResponse = try #require(
            HTTPURLResponse(url: initialURL, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: nil)
        )

        let evilURL = try #require(URL(string: "https://evil.example.com/steal"))
        var capturedRequest: URLRequest? = URLRequest(url: initialURL)
        delegate.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: httpResponse,
            newRequest: URLRequest(url: evilURL)
        ) { request in
            capturedRequest = request
        }
        #expect(capturedRequest == nil)
        #expect(delegate.consumeRejectedRedirect(taskID: task.taskIdentifier) == true)

        // Allowed redirect passes through untouched.
        delegate.register(taskID: task.taskIdentifier, allowedHosts: NetworkPolicy.defaultAllowedHosts)
        let allowedURL = try #require(URL(string: "https://image.tmdb.org/t/p/w185/poster.jpg"))
        let allowedRequest = URLRequest(url: allowedURL)
        delegate.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: httpResponse,
            newRequest: allowedRequest
        ) { request in
            capturedRequest = request
        }
        #expect(capturedRequest?.url == allowedURL)
        #expect(delegate.consumeRejectedRedirect(taskID: task.taskIdentifier) == false)
    }

    @Test("NetworkPolicy.redact scrubs api_key query parameters and literal or percent-encoded secret values")
    func redactsSecretsAndAPIKeys() {
        let secret = "sk+test/secret=val&99"
        let strictEncoded = "sk%2Btest%2Fsecret%3Dval%2699"
        let sample = "Request failed for https://api.themoviedb.org/3/search/movie?query=Avatar&api_key=MY_KEY_123&page=1 secret=\(secret) enc=\(strictEncoded) api_key%3DANOTHER_KEY%26x=1"

        let redacted = NetworkPolicy.redact(sample, secret: secret)
        #expect(!redacted.contains("MY_KEY_123"))
        #expect(!redacted.contains("ANOTHER_KEY"))
        #expect(!redacted.contains(secret))
        #expect(!redacted.contains(strictEncoded))
        #expect(redacted.contains("api_key=[REDACTED]"))
        #expect(redacted.contains("api_key%3D[REDACTED]"))
        #expect(redacted.contains("[REDACTED]"))
    }

    @Test("NetworkPolicy.sanitiseError removes failing URL userInfo keys and redacts secrets")
    func sanitisesNSErrorFailingURLKeys() throws {
        let secret = "tmdb+secret/token=42"
        let encodedSecret = "tmdb%2Bsecret%2Ftoken%3D42"
        let failingURLString = "https://api.themoviedb.org/3/search/movie?query=Dune&api_key=\(encodedSecret)"
        let failingURL = try #require(URL(string: failingURLString))

        let nsError = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotConnectToHost,
            userInfo: [
                NSLocalizedDescriptionKey: "Failed loading \(failingURLString) using \(secret)",
                NSURLErrorFailingURLStringErrorKey: failingURLString,
                NSURLErrorFailingURLErrorKey: failingURL
            ]
        )

        let sanitised = NetworkPolicy.sanitiseError(nsError, secret: secret)
        let description = String(describing: sanitised)
        let sanitisedNSError = sanitised as NSError

        #expect(sanitised is NetworkPolicyError)
        #expect(!description.contains(secret))
        #expect(!description.contains(encodedSecret))
        #expect(!description.contains("api_key=\(encodedSecret)"))
        #expect(sanitisedNSError.userInfo[NSURLErrorFailingURLStringErrorKey] == nil)
        #expect(sanitisedNSError.userInfo[NSURLErrorFailingURLErrorKey] == nil)
    }
}

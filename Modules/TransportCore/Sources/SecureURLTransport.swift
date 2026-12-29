import Foundation
import Security

/// Foundation transport resources are constructed and maintained in this module.
public final class URLSessionTransport: HTTPTransport {
    private static let memoryResponses = URLCache(
        memoryCapacity: URLCache.shared.memoryCapacity, diskCapacity: 0, directory: nil)
    private let session: URLSession
    init(ownedSession: URLSession) { session = ownedSession }
    deinit { session.finishTasksAndInvalidate() }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }

    public func data(for request: URLRequest, maximumBytes: Int?) async throws -> (
        Data, URLResponse
    ) {
        try await session.data(for: request, maximumBytes: maximumBytes)
    }

    public static func make(
        configuration: URLSessionConfiguration,
        followsRedirects: Bool = true,
        storesResponsesOnDisk: Bool = true
    ) -> any HTTPTransport {
        if !storesResponsesOnDisk {
            if configuration.urlCache === URLCache.shared {
                configuration.urlCache = memoryResponses
            } else if let cache = configuration.urlCache, cache.diskCapacity > 0 {
                configuration.urlCache = URLCache(
                    memoryCapacity: cache.memoryCapacity, diskCapacity: 0, directory: nil)
            }
        }
        let delegate: any URLSessionTaskDelegate =
            followsRedirects
            ? HTTPSUpgradingRedirectDelegate()
            : NoRedirectURLSessionDelegate()
        return URLSessionTransport(
            ownedSession: URLSession(
                configuration: configuration, delegate: delegate, delegateQueue: nil))
    }

    public static func clearSharedCache() {
        memoryResponses.removeAllCachedResponses()
        URLCache.shared.removeAllCachedResponses()
    }
}

/// 学校系统偶发将 HTTPS 重定向到 HTTP；所有学校网络链路统一在这里升级为 HTTPS。
public enum HTTPSURLUpgrade {
    public nonisolated static func upgradedURL(from url: URL) -> URL {
        guard url.scheme?.lowercased() == "http" else { return url }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.scheme = "https"
        if components?.port == 80 { components?.port = nil }
        return components?.url ?? url
    }

    public nonisolated static func upgradedURLString(from string: String) -> String {
        guard let url = URL(string: string) else { return string }
        return upgradedURL(from: url).absoluteString
    }

    public nonisolated static func resolvedURL(from location: String, relativeTo baseURL: URL)
        -> URL?
    {
        if let candidate = URL(string: location), candidate.scheme != nil {
            let resolved = upgradedURL(from: candidate)
            return isHTTPURL(resolved) ? resolved : nil
        }
        guard let relative = URL(string: location, relativeTo: baseURL)?.absoluteURL else {
            return nil
        }
        let resolved = upgradedURL(from: relative)
        return isHTTPURL(resolved) ? resolved : nil
    }

    nonisolated private static func isHTTPURL(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "http", "https":
            return true
        default:
            return false
        }
    }
}

/// 教务评教域名（pj.bit.edu.cn）的学校 DigiCert 证书已过期，
/// 仅在该域名且完整证书链与域名校验在证书有效期内通过时放行。
extension URLSessionTransport {
    fileprivate nonisolated static func handleEvaluationServerTrust(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard
            challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
            challenge.protectionSpace.host == "pj.bit.edu.cn",
            let trust = challenge.protectionSpace.serverTrust
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if SecTrustEvaluateWithError(trust, nil) {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let policy = SecPolicyCreateSSL(true, "pj.bit.edu.cn" as CFString)
        SecTrustSetPolicies(trust, policy)
        SecTrustSetVerifyDate(trust, Date(timeIntervalSince1970: 1_767_225_600) as CFDate)
        if SecTrustEvaluateWithError(trust, nil) {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

/// 认证请求手动检查 `Location`；这套 delegate 终止自动重定向。
public final class NoRedirectURLSessionDelegate: NSObject, URLSessionTaskDelegate {
    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        URLSessionTransport.handleEvaluationServerTrust(
            challenge, completionHandler: completionHandler)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// 正常跟随重定向；学校链接中的 HTTP 目标在此升级为 HTTPS。
public final class HTTPSUpgradingRedirectDelegate: NSObject, URLSessionTaskDelegate {
    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        URLSessionTransport.handleEvaluationServerTrust(
            challenge, completionHandler: completionHandler)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url else {
            completionHandler(nil)
            return
        }
        let upgradedURL = HTTPSURLUpgrade.upgradedURL(from: url)
        guard let scheme = upgradedURL.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else {
            completionHandler(nil)
            return
        }
        var secureRequest = request
        secureRequest.url = upgradedURL

        let remainsSameOrigin = AppURL.isSameOrigin(upgradedURL, as: response.url)
        if !remainsSameOrigin {
            let method = request.httpMethod?.uppercased() ?? "GET"
            guard method == "GET" || method == "HEAD" else {
                completionHandler(nil)
                return
            }
            secureRequest.setValue(nil, forHTTPHeaderField: "Authorization")
            secureRequest.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
            secureRequest.setValue(nil, forHTTPHeaderField: "Cookie")
            secureRequest.setValue(nil, forHTTPHeaderField: "fake-cookie")
            secureRequest.setValue(nil, forHTTPHeaderField: "X-Challenge-Token")
            secureRequest.httpBody = nil
            secureRequest.httpBodyStream = nil
        }

        completionHandler(secureRequest)
    }
}

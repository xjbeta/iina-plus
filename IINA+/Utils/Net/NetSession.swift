//
//  NetSession.swift
//  IINA+
//
//  Shared Alamofire session for every site request.
//

import Foundation
import Alamofire

/// One `Session` for all site calls, so timeouts and cache behaviour live in a
/// single place instead of being patched per request.
///
/// Streaming (Huya slices) and player traffic keep their own sessions.
enum NetSession {
    /// Site APIs answer in milliseconds; a request this slow means a dead CDN
    /// or a WAF stall, so fail early and let the caller retry.
    private static let requestTimeout: TimeInterval = 20
    private static let resourceTimeout: TimeInterval = 60

    /// Everything matches Alamofire's default configuration (headers included);
    /// only timeouts and caching differ.
    private static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.af.default
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        // `NetCoalescer` owns response caching; a URL cache would serve stale
        // bodies behind its back.
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Douyin login reads and writes the shared cookie store.
        configuration.httpCookieStorage = .shared
        configuration.httpShouldSetCookies = true
        // A silent multi-minute wait would only hide the failure.
        configuration.waitsForConnectivity = false
        return configuration
    }

    static let shared = Session(configuration: configuration, interceptor: NetRetrier())
}

/// Retries a GET once when the connection failed before any response arrived.
///
/// HTTP status codes are deliberately excluded: 403 / 429 / 5xx feed the
/// `NetLimiter` circuit breaker, and a transparent retry would hide them from it.
/// Timeouts are excluded too: retrying one doubles the wait for a dead endpoint
/// while it still holds a limiter slot, and a WAF stall fails at the connection
/// level rather than by timing out.
final class NetRetrier: RetryPolicy, @unchecked Sendable {
    init() {
        super.init(retryLimit: 1,
                   exponentialBackoffBase: 2,
                   exponentialBackoffScale: 0.4, // single retry waits 400ms
                   retryableHTTPMethods: [.get],
                   retryableHTTPStatusCodes: [],
                   retryableURLErrorCodes: [.networkConnectionLost,
                                            .cannotConnectToHost,
                                            .cannotFindHost,
                                            .dnsLookupFailed,
                                            .secureConnectionFailed])
    }

    override func shouldRetry(request: Request, dueTo error: any Error) -> Bool {
        let retry = super.shouldRetry(request: request, dueTo: error)
        if retry {
            Log("Net[retry] \(request.retryCount + 1)/\(retryLimit) \(error.localizedDescription) "
                + "\(request.request?.url?.absoluteString ?? "")")
        }
        return retry
    }
}

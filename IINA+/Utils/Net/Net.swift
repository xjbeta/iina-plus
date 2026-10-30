//
//  Net.swift
//  IINA+
//
//  Unified network entry point: every site request goes through here.
//

import Foundation
import Alamofire

// MARK: - Response

struct NetResponse: Sendable {
    let statusCode: Int
    let data: Data
    let headers: HTTPHeaders
    let url: URL?

    var isSuccess: Bool {
        (200 ..< 300).contains(statusCode)
    }

    /// Empty body yields an empty string.
    var string: String {
        String(data: data, encoding: .utf8) ?? ""
    }

    var stringValue: String? {
        String(data: data, encoding: .utf8)
    }

    var retryAfter: TimeInterval? {
        guard let raw = headers.first(where: { $0.name.lowercased() == "retry-after" })?.value else {
            return nil
        }
        return TimeInterval(raw)
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: data)
    }
}

// MARK: - Request

/// A site request. Value type, safe to pass across actors.
struct NetRequest: Sendable {
    var url: String
    var method: HTTPMethod
    var headers: HTTPHeaders
    var parameters: Parameters?
    var encoding: any ParameterEncoding
    /// Website identity, chosen by the caller. Never guessed from the URL.
    var site: Site
    var lane: NetLane
    var priority: NetPriority
    /// nil uses the site default; 0 means single-flight only, no cache.
    var cacheTTL: TimeInterval?
    /// false returns 4xx/5xx bodies too (bilibili 412 carries a readable body).
    var checkStatus: Bool
    var requestModifier: (@Sendable (inout URLRequest) throws -> Void)?

    init(url: String,
         method: HTTPMethod = .get,
         headers: HTTPHeaders = [],
         parameters: Parameters? = nil,
         encoding: any ParameterEncoding = URLEncoding.default,
         site: Site,
         lane: NetLane = .basic,
         /// nil follows the lane: polling is background, the rest is user.
         priority: NetPriority? = nil,
         cacheTTL: TimeInterval? = nil,
         checkStatus: Bool = true,
         timeout: TimeInterval? = nil) {
        self.url = url
        self.method = method
        self.headers = headers
        self.parameters = parameters
        self.encoding = encoding
        self.site = site
        self.lane = lane
        self.priority = priority ?? lane.defaultPriority
        self.cacheTTL = cacheTTL
        self.checkStatus = checkStatus
        if let timeout {
            self.requestModifier = { $0.timeoutInterval = timeout }
        } else {
            self.requestModifier = nil
        }
    }

    var resolvedCacheKey: String {
        var key = "\(method.rawValue) \(url)"
        if let parameters, !parameters.isEmpty {
            // Sort keys: dictionary order is unstable and would split cache entries.
            key += " " + parameters.keys.sorted()
                .map { "\($0)=\(String(describing: parameters[$0]!))" }
                .joined(separator: "&")
        }
        if !headers.isEmpty {
            // UA / Referer change the body, so they belong in the key.
            key += " " + headers.sorted { $0.name < $1.name }
                .map { "\($0.name):\($0.value)" }
                .joined(separator: ",")
        }
        return key
    }
}

// MARK: - Center

/// Internal. Callers only need `Net` and `NetRequest`.
private actor NetCenter {
    static let shared = NetCenter()

    private let coalescer = NetCoalescer()
    /// bucket → lane → limiter. Each lane counts separately, so throttled
    /// parsing never slows down the bookmark list.
    private var limiters: [Site.Bucket: [NetLane: NetLimiter]] = [:]

    func limiter(_ bucket: Site.Bucket, lane: NetLane = .basic) -> NetLimiter {
        if let limiter = limiters[bucket]?[lane] {
            return limiter
        }
        let limiter = NetLimiter(bucket: bucket, lane: lane)
        var lanes = limiters[bucket] ?? [:]
        lanes[lane] = limiter
        limiters[bucket] = lanes
        return limiter
    }

    func execute(_ request: NetRequest) async throws -> NetResponse {
        let bucket = request.site.bucket
        let lane = request.lane
        let limiter = limiter(bucket, lane: lane)
        let ttl = request.cacheTTL ?? NetPolicy.policy(for: lane).cacheTTL
        let label = "\(bucket.displayName)/\(lane.rawValue)"
        // Priority is not part of the cache key (one URL, one body), but it is
        // part of the single-flight key: a playback parse must not wait on a
        // background refresh that happens to fetch the same URL.
        let flightKey = "\(request.resolvedCacheKey)|\(request.priority.rawValue)"

        return try await coalescer.response(for: request.resolvedCacheKey,
                                            flightKey: flightKey,
                                            ttl: ttl,
                                            label: label,
                                            url: request.url) {
            try await NetCenter.perform(request, bucket: bucket, limiter: limiter, label: label)
        }
    }

    /// Gate → send → record status → release.
    ///
    /// Timing is logged as wait (token) and net (request) separately, so a slow
    /// call shows where it stalled.
    nonisolated static func perform(_ request: NetRequest,
                                    bucket: Site.Bucket,
                                    limiter: NetLimiter,
                                    label: String) async throws -> NetResponse {
        let waitStart = ContinuousClock.now
        do {
            try await limiter.enter(request.priority)
        } catch {
            let waited = seconds(waitStart.duration(to: .now))
            if let netError = error as? NetError, case let .circuitOpen(_, retryAfter) = netError {
                Log("Net[\(label)] circuit open, retry in \(Int(retryAfter.rounded(.up)))s: \(request.url)")
            } else {
                Log("Net[\(label)] gave up after \(ms(waited))ms waiting: \(error.localizedDescription) \(request.url)")
            }
            throw error
        }
        let waited = seconds(waitStart.duration(to: .now))

        let netStart = ContinuousClock.now
        do {
            let response = try await send(request)
            let netSeconds = seconds(netStart.duration(to: .now))
            logTiming(label: label, request: request, waited: waited, net: netSeconds, status: response.statusCode)
            await limiter.record(statusCode: response.statusCode, retryAfter: response.retryAfter)
            if request.checkStatus, !response.isSuccess {
                throw NetError.httpStatus(bucket: bucket, code: response.statusCode, url: request.url)
            }
            await limiter.leave()
            return response
        } catch {
            let netSeconds = seconds(netStart.duration(to: .now))
            Log("Net[\(label)] failed wait \(ms(waited))ms net \(ms(netSeconds))ms "
                + "\(request.method.rawValue) \(request.url): \(error.localizedDescription)")
            await limiter.leave()
            throw error
        }
    }

    /// Routine calls stay silent. Only a request that actually stalled gets a
    /// line, so the log points at the offender instead of listing every call.
    private nonisolated static func logTiming(label: String,
                                              request: NetRequest,
                                              waited: Double,
                                              net: Double,
                                              status: Int) {
        guard waited >= 0.5 || waited + net >= 2 else { return }
        Log("Net[\(label)] SLOW wait \(ms(waited))ms net \(ms(net))ms status \(status) "
            + "\(request.method.rawValue) \(request.url)")
    }

    private nonisolated static func seconds(_ duration: Duration) -> Double {
        let (s, attos) = duration.components
        return Double(s) + Double(attos) / 1_000_000_000_000_000_000
    }

    private nonisolated static func ms(_ seconds: Double) -> Int {
        Int((seconds * 1000).rounded())
    }

    private nonisolated static func send(_ request: NetRequest) async throws -> NetResponse {
        let dataRequest = NetSession.shared.request(request.url,
                                                    method: request.method,
                                                    parameters: request.parameters,
                                                    encoding: request.encoding,
                                                    headers: request.headers,
                                                    requestModifier: request.requestModifier)
        let dataResponse = await dataRequest.serializingData().response
        let statusCode = dataResponse.response?.statusCode ?? 0

        if let data = dataResponse.data {
            let rawHeaders = dataResponse.response?.allHeaderFields as? [String: String] ?? [:]
            return NetResponse(statusCode: statusCode,
                               data: data,
                               headers: HTTPHeaders(rawHeaders),
                               url: dataResponse.response?.url)
        }
        if let error = dataResponse.error {
            throw error
        }
        throw NetError.emptyResponse(url: request.url)
    }
}

// MARK: - Facade

/// The single entry point:
///
/// ```swift
/// let json = try await Net.get(url, site: .douyu).data
/// let html = try await Net.get(url, site: .bilibili, lane: .parse).string
/// let res = try await Net.send(NetRequest(url: url, site: .huya, ...))
/// ```
enum Net {
    /// `priority` follows the lane by default: polling is background, anything
    /// the user is waiting for is user.
    static func get(_ url: String,
                    site: Site,
                    lane: NetLane = .basic,
                    priority: NetPriority? = nil,
                    cacheTTL: TimeInterval? = nil,
                    headers: HTTPHeaders = []) -> NetRequest {
        NetRequest(url: url, headers: headers, site: site, lane: lane,
                   priority: priority, cacheTTL: cacheTTL)
    }

    static func post(_ url: String,
                     parameters: Parameters? = nil,
                     site: Site,
                     lane: NetLane = .basic,
                     priority: NetPriority? = nil,
                     headers: HTTPHeaders = [],
                     checkStatus: Bool = true) -> NetRequest {
        NetRequest(url: url, method: .post, headers: headers, parameters: parameters,
                   site: site, lane: lane, priority: priority,
                   cacheTTL: 0, checkStatus: checkStatus)
    }

    /// Executes a prebuilt request. Prefer `Net.get(...).data` and friends.
    static func send(_ request: NetRequest) async throws -> NetResponse {
        try await NetCenter.shared.execute(request)
    }
}

extension NetRequest {
    var response: NetResponse {
        get async throws { try await Net.send(self) }
    }

    var data: Data {
        get async throws { try await response.data }
    }

    var string: String {
        get async throws {
            guard let string = try await response.stringValue else {
                throw NetError.emptyResponse(url: url)
            }
            return string
        }
    }

    func decode<T: Decodable>(_ type: T.Type) async throws -> T {
        try await response.decode(type)
    }
}

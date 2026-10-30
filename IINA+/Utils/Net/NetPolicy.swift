//
//  NetPolicy.swift
//  IINA+
//
//  Per-site traffic policy for the unified network limiter.
//

import Foundation

/// Traffic tiers. Every request is classified by why it runs, not by site.
///
/// Each tier has its own bucket per site, so strict polling never delays
/// playback, and a one-off call never uses up the polling budget.
enum NetLane: String, Sendable, CaseIterable, Hashable {
    /// One-off calls: auth, link resolution, images, emotes, stream connect.
    /// Only the concurrency cap and circuit breaker apply.
    case basic
    /// Playback resolution. Must stay prompt, but repeated hammering is avoided.
    case parse
    /// Bookmark / feed / metadata polling. Strictly paced, cached, background.
    case status

    /// Polling yields to anything the user just asked for; the other lanes exist
    /// because a user is waiting. Callers may still override per request.
    var defaultPriority: NetPriority {
        self == .status ? .background : .user
    }
}

/// Traffic policy for one site + lane.
///
/// - `rate`: steady-state QPS (token refill speed)
/// - `burst`: bucket capacity, i.e. allowed burst
/// - `maxConcurrent`: in-flight request cap
/// - `cacheTTL`: default cache lifetime, 0 means no cache (single-flight only)
/// - `userReserve`: tokens background work may not take
struct NetPolicy: Sendable {
    let rate: Double
    let burst: Int
    let maxConcurrent: Int
    let cacheTTL: TimeInterval
    let userReserve: Int

    init(rate: Double,
         burst: Int,
         maxConcurrent: Int,
         cacheTTL: TimeInterval = 0,
         userReserve: Int = 0) {
        self.rate = max(0, rate)
        self.burst = max(1, burst)
        self.maxConcurrent = max(1, maxConcurrent)
        self.cacheTTL = max(0, cacheTTL)
        // Must stay below burst, or background requests never get a token.
        self.userReserve = min(max(0, userReserve), max(0, burst - 1))
    }

    /// One uniform policy per tier, applied to every site.
    ///
    /// Buckets are still per site; only the numbers are shared, so tuning stays
    /// a single edit until a site actually needs its own limits.
    static func policy(for lane: NetLane) -> NetPolicy {
        switch lane {
        case .basic:
            // Effectively unlimited: the concurrency cap is the only guard.
            return .init(rate: 20, burst: 20, maxConcurrent: 8, cacheTTL: 2)
        case .parse:
            // A parse is a handful of calls. Burst covers one playback start,
            // then the rate keeps repeated opens from looking automated.
            return .init(rate: 4, burst: 8, maxConcurrent: 4, userReserve: 2)
        case .status:
            // Polling is what trips risk control, but the bookmark list must not
            // spin either. 10/s with burst 24 drains ~50 requests in ~2.5s while
            // staying far below anything automated.
            //
            // The TTL stays below `DataManager`'s 20s refresh interval: a longer
            // one would serve the previous poll from cache and halve the real
            // refresh rate behind a "just refreshed" label.
            return .init(rate: 10, burst: 24, maxConcurrent: 4, cacheTTL: 10, userReserve: 1)
        }
    }
}

/// Request priority. User-initiated work jumps ahead of background refreshes.
enum NetPriority: Int, Sendable, Comparable {
    case background = 0
    case user = 1

    static func < (lhs: NetPriority, rhs: NetPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

enum NetError: LocalizedError, Sendable {
    /// Site is cooling down after rate limiting.
    case circuitOpen(bucket: Site.Bucket, retryAfter: TimeInterval)
    case httpStatus(bucket: Site.Bucket, code: Int, url: String)
    case emptyResponse(url: String)

    var errorDescription: String? {
        switch self {
        case let .circuitOpen(bucket, retryAfter):
            return "\(bucket.displayName) rate limited, retry in \(Int(retryAfter.rounded(.up)))s"
        case let .httpStatus(bucket, code, url):
            return "\(bucket.displayName) HTTP \(code): \(url)"
        case let .emptyResponse(url):
            return "Empty response: \(url)"
        }
    }
}

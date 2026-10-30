//
//  NetCoalescer.swift
//  IINA+
//
//  Single-flight + short TTL cache.
//

import Foundation

/// One request per key:
/// - concurrent callers share a single real request (single-flight)
/// - successful responses are cached for the TTL
///
/// Bookmark refresh, feeds and detail pages often hit the same endpoint at
/// once; coalescing saves traffic and avoids triggering rate limits.
actor NetCoalescer {
    private struct Entry {
        let response: NetResponse
        let storedAt: ContinuousClock.Instant
        let ttl: TimeInterval

        var size: Int { response.data.count }

        func isFresh(now: ContinuousClock.Instant) -> Bool {
            guard ttl > 0 else { return false }
            return age(now) < ttl
        }

        /// Freshness for a reader asking for its own TTL.
        ///
        /// The entry may outlive the caller's idea of fresh: a `.basic` request
        /// must not receive a body stored under the longer `.status` lifetime.
        func isFresh(now: ContinuousClock.Instant, ttl: TimeInterval) -> Bool {
            guard ttl > 0 else { return false }
            return age(now) < min(ttl, self.ttl)
        }

        func age(_ now: ContinuousClock.Instant) -> TimeInterval {
            storedAt.duration(to: now) / .seconds(1)
        }
    }

    private var cache: [String: Entry] = [:]
    private var inflight: [String: Task<NetResponse, Error>] = [:]
    private var totalBytes = 0

    private let maxEntries = 256
    /// Responses above this size stay out of the cache: images and long HTML
    /// are not worth keeping resident.
    private let maxCacheableBytes = 1_500_000
    /// Total cache budget, so a few hundred images cannot balloon memory.
    private let maxTotalBytes = 24 * 1024 * 1024

    func response(for key: String,
                  flightKey: String,
                  ttl: TimeInterval,
                  label: String,
                  url: String,
                  work: @escaping @Sendable () async throws -> NetResponse) async throws -> NetResponse {
        if ttl > 0, let entry = cache[key], entry.isFresh(now: .now, ttl: ttl) {
            Log("Net[\(label)] cache hit (\(Int(entry.age(.now) * 1000))ms old) \(url)")
            return entry.response
        }

        if let task = inflight[flightKey] {
            Log("Net[\(label)] joined in-flight \(url)")
            return try await task.value
        }

        let task = Task { try await work() }
        inflight[flightKey] = task

        do {
            let response = try await task.value
            inflight[flightKey] = nil
            if ttl > 0, response.isSuccess, response.data.count <= maxCacheableBytes {
                store(response, for: key, ttl: ttl)
            }
            return response
        } catch {
            inflight[flightKey] = nil
            throw error
        }
    }

    // MARK: - Internal

    private func store(_ response: NetResponse, for key: String, ttl: TimeInterval) {
        remove(key)
        let entry = Entry(response: response, storedAt: .now, ttl: ttl)
        cache[key] = entry
        totalBytes += entry.size
        prune()
    }

    private func remove(_ key: String) {
        guard let old = cache.removeValue(forKey: key) else { return }
        totalBytes -= old.size
    }

    private func prune() {
        guard cache.count > maxEntries || totalBytes > maxTotalBytes else { return }

        // Drop expired entries first, then evict oldest-stored.
        let now = ContinuousClock.now
        for (key, entry) in cache where !entry.isFresh(now: now) {
            remove(key)
        }

        guard cache.count > maxEntries || totalBytes > maxTotalBytes else { return }

        for (key, _) in cache.sorted(by: { $0.value.storedAt < $1.value.storedAt }) {
            if cache.count <= maxEntries, totalBytes <= maxTotalBytes { break }
            remove(key)
        }
    }
}

//
//  NetLimiter.swift
//  IINA+
//
//  Token bucket + concurrency cap + circuit breaker, one per site + lane.
//

import Foundation

/// Gate for one site bucket + lane.
///
/// Three limits stack:
/// 1. Token bucket (rate / burst): steady QPS and burst
/// 2. Concurrency cap: opening a pile of bookmarks cannot exhaust connections
/// 3. Circuit breaker: 429 / 403 / 5xx cool down per Retry-After
///
/// Cancellation-safe: a cancelled waiter leaves the queue without consuming a token.
actor NetLimiter {
    private struct Waiter {
        let id: UInt64
        let priority: NetPriority
        let continuation: CheckedContinuation<Void, Error>
    }

    private let bucket: Site.Bucket
    private let lane: NetLane
    private let policy: NetPolicy

    private var tokens: Double
    private var lastRefill: ContinuousClock.Instant

    private var active = 0
    private var waiters: [Waiter] = []
    /// Cancellations that arrived before `enter` registered its continuation.
    /// The body consumes the id when it runs; a cancel for an already dispatched
    /// request has no consumer, so the set is capped rather than kept forever.
    private var cancelledIDs: Set<UInt64> = []
    private var nextID: UInt64 = 0
    private var wakeTask: Task<Void, Never>?

    private var strikes = 0
    private var lastStrike: ContinuousClock.Instant?
    private var openUntil: ContinuousClock.Instant?

    init(bucket: Site.Bucket, lane: NetLane) {
        self.bucket = bucket
        self.lane = lane
        self.policy = NetPolicy.policy(for: lane)
        self.tokens = Double(self.policy.burst)
        self.lastRefill = .now
    }

    private var tag: String { "\(bucket.displayName)/\(lane.rawValue)" }

    // MARK: - Gate

    /// Takes one concurrency slot and one token. Returns when both are held.
    func enter(_ priority: NetPriority = .background) async throws {
        try checkCircuit()

        let id = nextID
        nextID &+= 1

        // Fast path: token available, nothing queued, slot free.
        refill()
        if waiters.isEmpty, active < policy.maxConcurrent, tokens >= minimumTokens(for: priority) {
            tokens -= 1
            active += 1
            return
        }

        // Slow path: queue and wait for a slot or a token. A waited request only
        // shows up in the log if the wait is long enough to matter (see
        // `NetCenter.logTiming`), so nothing is logged here.

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if cancelledIDs.remove(id) != nil {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append(Waiter(id: id, priority: priority, continuation: continuation))
                pump()
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    /// Releases the slot. Must pair one-to-one with `enter`.
    func leave() {
        active = max(0, active - 1)
        pump()
    }

    // MARK: - Circuit breaker

    func record(statusCode code: Int, retryAfter: TimeInterval?) {
        switch code {
        case 200 ..< 400:
            strikes = 0
            openUntil = nil
            lastStrike = nil
        case 429:
            // Already limited; don't gamble.
            open(for: retryAfter ?? 15)
        case 403, 412:
            countStrike()
            if strikes >= 2 {
                open(for: retryAfter ?? 30)
            }
        case 500 ..< 600:
            countStrike()
            if strikes >= 2 {
                let backoff = min(60, 5 * pow(2, Double(strikes - 2)))
                open(for: retryAfter ?? backoff)
            }
        default:
            break
        }
    }

    // MARK: - Internal

    /// Strikes are per bucket + lane, not per URL, so two unrelated failures —
    /// hours apart — must not add up to a circuit.
    private func countStrike() {
        let now = ContinuousClock.now
        if let last = lastStrike, last.duration(to: now) > .seconds(120) {
            strikes = 0
        }
        lastStrike = now
        strikes += 1
    }

    private func checkCircuit() throws {
        guard let until = openUntil else { return }
        let now = ContinuousClock.now
        guard now < until else {
            openUntil = nil
            strikes = 0
            return
        }
        let remaining = (until - now) / .seconds(1)
        throw NetError.circuitOpen(bucket: bucket, retryAfter: remaining)
    }

    private func open(for seconds: TimeInterval) {
        let secs = max(1, min(seconds, 300))
        openUntil = ContinuousClock.now.advanced(by: .seconds(secs))
        Log("NetLimiter[\(tag)] circuit open \(Int(secs))s (status strikes: \(strikes))")

        let pending = waiters
        waiters.removeAll()
        cancelledIDs.removeAll()
        pending.forEach {
            $0.continuation.resume(throwing: NetError.circuitOpen(bucket: bucket, retryAfter: secs))
        }
        wakeTask?.cancel()
        wakeTask = nil
    }

    /// Tokens a request needs in the bucket before it may run.
    ///
    /// Background work may only start with `userReserve` tokens to spare; it
    /// still spends one token, so the reserve stays available for user work.
    private func minimumTokens(for priority: NetPriority) -> Double {
        priority == .background ? 1 + Double(policy.userReserve) : 1
    }

    private func refill() {
        let now = ContinuousClock.now
        let elapsed = lastRefill.duration(to: now)
        lastRefill = now
        let seconds = elapsed / .seconds(1)
        guard seconds > 0 else { return }
        tokens = min(Double(policy.burst), tokens + seconds * policy.rate)
    }

    private func pump() {
        refill()

        while active < policy.maxConcurrent, !waiters.isEmpty {
            guard let index = bestWaiterIndex() else { break }
            if tokens < minimumTokens(for: waiters[index].priority) {
                break
            }
            let waiter = waiters.remove(at: index)
            if cancelledIDs.remove(waiter.id) != nil {
                waiter.continuation.resume(throwing: CancellationError())
                continue
            }
            tokens = max(0, tokens - 1)
            active += 1
            waiter.continuation.resume()
        }

        scheduleWake()
    }

    /// User first, FIFO within the same priority.
    private func bestWaiterIndex() -> Int? {
        guard !waiters.isEmpty else { return nil }
        if let index = waiters.firstIndex(where: { $0.priority == .user }) {
            return index
        }
        return 0
    }

    private func scheduleWake() {
        wakeTask?.cancel()
        wakeTask = nil

        guard !waiters.isEmpty, policy.rate > 0 else { return }
        guard let index = bestWaiterIndex() else { return }

        refill()
        let deficit = minimumTokens(for: waiters[index].priority) - tokens
        guard deficit > 0 else { return }

        let delay = deficit / policy.rate
        wakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.pump()
        }
    }

    private func cancel(_ id: UInt64) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
            pump()
        } else {
            cancelledIDs.insert(id)
            // A cancel arriving after dispatch is never consumed; cap the set.
            if cancelledIDs.count > 512 {
                cancelledIDs.removeAll()
            }
        }
    }
}

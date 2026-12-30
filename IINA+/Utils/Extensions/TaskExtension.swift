//
//  TaskExtension.swift
//  IINA+
//
//  Created by xjbeta on 2024/8/19.
//  Copyright © 2024 xjbeta. All rights reserved.
//

import Cocoa

extension Task where Success == Never, Failure == Never {
	public static func sleep(seconds duration: UInt64) async throws {
		try await sleep(nanoseconds: duration * 1_000_000_000)
	}
	
	public static func sleep(milliseconds duration: UInt64) async throws {
		try await sleep(nanoseconds: duration * 1_000_000)
	}
}

/// A TaskGroup with a concurrency cap.
///
/// Feeding a thousand tasks at once opens a thousand connections; this keeps at
/// most `limit` in flight and preserves input order.
func withBoundedTaskGroup<Element: Sendable, Result: Sendable>(
	_ elements: [Element],
	limit: Int,
	_ body: @escaping @Sendable (Element) async throws -> Result
) async throws -> [Result] {
	guard !elements.isEmpty else { return [] }
	let limit = max(1, min(limit, elements.count))
	return try await withThrowingTaskGroup(of: (Int, Result).self) { group in
		var next = 0
		while next < limit {
			let index = next
			let element = elements[index]
			group.addTask { (index, try await body(element)) }
			next += 1
		}

		var results = [(Int, Result)]()
		results.reserveCapacity(elements.count)
		for try await (index, result) in group {
			results.append((index, result))
			if next < elements.count {
				let index = next
				let element = elements[index]
				group.addTask { (index, try await body(element)) }
				next += 1
			}
		}
		return results.sorted { $0.0 < $1.0 }.map { $0.1 }
	}
}

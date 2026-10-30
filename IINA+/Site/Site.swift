//
//  Site.swift
//  IINA+
//
//  Created by xjbeta on 11/15/21.
//  Copyright © 2021 xjbeta. All rights reserved.
//

import Cocoa

/// A website IINA+ supports. The single site identity: URL parsing, bookmarks,
/// the UI filter and the network limiter all use this one type.
///
/// Page types of one website stay distinct (`b23` / `biliLive` / `bilibili` /
/// `bangumi`), while `bucket` folds them into one network budget.
enum Site {
    case b23
    case biliLive
    case bilibili
    case bangumi
    case douyu
    case huya
    case cc163
    case douyin
    case qieTV
    case local
    case unsupported

    /// Hosts that identify a site on their own. Matching is by suffix, so
    /// `v.douyu.com` and `www.douyu.com` share one entry. Order matters: the
    /// first match wins, so a specific host goes before its parent domain.
    ///
    /// `bilibili.com` is deliberately absent. It serves both video and bangumi
    /// pages, so the host cannot decide; the path does (see `BilibiliUrl`).
    private static let hostRules: [(host: String, site: Site)] = [
        ("live.bilibili.com", .biliLive),
        ("live.douyin.com", .douyin),
        ("live.qq.com", .qieTV),
        ("b23.tv", .b23),
        ("douyu.com", .douyu),
        ("huya.com", .huya),
        ("cc.163.com", .cc163),
        ("ds.163.com", .cc163),
        ("douyin.com", .douyin),
        ("qie.tv", .qieTV),
    ]

    /// Tokens for the bookmark filter. Bilibili and bangumi filter by path.
    private static let filterTokens: [Site: [String]] = [
        .b23: ["b23.tv"],
        .biliLive: ["live.bilibili.com"],
        .douyu: ["douyu.com"],
        .huya: ["huya.com"],
        .cc163: ["cc.163.com", "ds.163.com"],
        .douyin: ["live.douyin.com"],
        .qieTV: ["qie.tv"],
    ]

    init(url: String) {
        guard url != "",
              let comps = URLComponents(string: url),
              let rawHost = comps.host else {
            self = .unsupported
            return
        }
        let host = Site.normalizedHost(rawHost)
        guard !host.isEmpty else {
            self = .unsupported
            return
        }

        let path = comps.path.split(separator: "/").map(String.init)

        // Douyin keeps live rooms on a path of its main host.
        if host == "live.douyin.com" {
            self = path.first.flatMap(Int.init) == nil ? .unsupported : .douyin
            return
        }
        if host == "douyin.com" || host.hasSuffix(".douyin.com") {
            guard path.count >= 2, path[0] == "live", Int(path[1]) != nil else {
                self = .unsupported
                return
            }
            self = .douyin
            return
        }

        if let bUrl = BilibiliUrl(url: url) {
            switch bUrl.urlType {
            case .video:
                self = .bilibili
            case .bangumi:
                self = .bangumi
            case .unknown:
                self = .unsupported
            }
            return
        }

        self = Site(host: host) ?? .unsupported
	}

	var siteName: String {
		// Auto-generate with `bartycrouch update`
		switch self {
		case .biliLive:
			return NSLocalizedString("SupportSites.Bilibili Live", comment: "Bilibili Live")
		case .bilibili:
			return NSLocalizedString("SupportSites.Bilibili", comment: "Bilibili")
		case .bangumi:
			return NSLocalizedString("SupportSites.Bilibili Bangumi", comment: "Bilibili Bangumi")
		case .douyu:
			return NSLocalizedString("SupportSites.Douyu", comment: "Douyu")
		case .huya:
			return NSLocalizedString("SupportSites.Huya", comment: "Huya")
		case .cc163:
			return NSLocalizedString("SupportSites.CC163", comment: "CC163")
		case .douyin:
			return NSLocalizedString("SupportSites.DouYin", comment: "DouYin")
		case .qieTV:
			return NSLocalizedString("SupportSites.QieTV", comment: "QieTV")
		case .unsupported:
			return NSLocalizedString("SupportSites.Unsupported", comment: "Unsupported")
		case .b23, .local:
			return ""
		}
	}

    func supportWebPlayer() -> Bool {
		![.bilibili, .bangumi, .b23, .local].contains(self)
    }

	var urlFilterPredicate: String {
		switch self {
		case .bilibili:
			return "url CONTAINS 'bilibili.com/video/'"
		case .bangumi:
			return "url CONTAINS 'bilibili.com/bangumi/'"
		default:
			let tokens = Site.filterTokens[self] ?? []
			if tokens.isEmpty {
				return ""
			} else if tokens.count == 1 {
				return "url CONTAINS '\(tokens[0])'"
			} else {
				return tokens.map { "url CONTAINS '\($0)'" }.joined(separator: " || ")
			}
		}
	}

    /// Lowercased, without a trailing dot. `www.` is kept: suffix matching
    /// makes it irrelevant, and rewriting a host would hide the real one.
    private static func normalizedHost(_ host: String) -> String {
        var host = host.lowercased()
        if host.hasSuffix(".") {
            host.removeLast()
        }
        return host
    }

    /// `host` is the domain itself or a subdomain of it.
    private static func matches(_ host: String, _ domain: String) -> Bool {
        host == domain || host.hasSuffix("." + domain)
    }

    /// Resolves a host to the site that owns it. Hosts shared by several sites
    /// (bilibili video and bangumi) have no answer here; use `init(url:)`.
    init?(host: String) {
        let host = Site.normalizedHost(host)
        guard let rule = Site.hostRules.first(where: {
            Site.matches(host, $0.host)
        }) else {
            return nil
        }
        self = rule.site
    }

    static func isBilibiliHost(_ host: String?) -> Bool {
		guard let host else { return false }
        return Site.matches(Site.normalizedHost(host), "bilibili.com")
    }

    /// Network accounting unit. Every page type of one website maps to the same
    /// bucket, so a bilibili live room, a video page and a short link share one
    /// byte budget instead of each getting a full quota.
    enum Bucket: String, CaseIterable, Sendable {
        case bilibili
        case douyu
        case huya
        case douyin
        case cc163
        case qieTV
        case other

        var displayName: String {
            switch self {
            case .bilibili: return "bilibili"
            case .douyu: return "douyu"
            case .huya: return "huya"
            case .douyin: return "douyin"
            case .cc163: return "cc163"
            case .qieTV: return "qieTV"
            case .other: return "other"
            }
        }
    }

    var bucket: Bucket {
        switch self {
        case .b23, .biliLive, .bilibili, .bangumi: return .bilibili
        case .douyu: return .douyu
        case .huya: return .huya
        case .cc163: return .cc163
        case .douyin: return .douyin
        case .qieTV: return .qieTV
        case .local, .unsupported: return .other
        }
    }
}


enum LiveState: Int {
    case living = 1
    case offline = 0
    case video = -99
    case replay = 2
    case `none` = -1
    
    var raw: Int16 {
        get {
            return Int16(rawValue)
        }
    }
    
    var color: NSColor {
        get {
            let pref = Preferences.shared
            switch self {
            case .living:
                return pref.stateLiving
            case .offline:
                return pref.stateOffline
            case .video:
                return .clear
            case .replay:
                return pref.stateReplay
            case .none:
                return pref.stateUnknown
            }
        }
    }
}

protocol SupportSiteProtocol {
    func liveInfo(_ url: String) async throws -> LiveInfo
    func decodeUrl(_ url: String) async throws -> YouGetJSON
}

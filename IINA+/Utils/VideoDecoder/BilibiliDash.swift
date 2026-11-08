//
//  BilibiliDash.swift
//  IINA+
//
//  Created by xjbeta on 2024/7/23.
//  Copyright © 2024 xjbeta. All rights reserved.
//

import Cocoa
import Marshal

struct BilibiliDash: Unmarshaling {
	
	var duration: Int
	var minBufferTime: Double
	let video: [AVObject]
	let audio: [AVObject]
	
	init(object: MarshaledObject) throws {
		duration = try object.value(for: "duration")
		minBufferTime = try object.value(for: "minBufferTime")
		video = try object.value(for: "video")
		audio = (try? object.value(for: "audio")) ?? []
	}
	
	
	struct AVObject: Unmarshaling {
		var index = -1
		var description: String = ""
		
		let id: Int
		let url: String
		let backupUrl: [String]
		let bandwidth: Int
		let mimeType: String
		let codecs: String
		let width: Int
		let height: Int
		let frameRate: String
//		let sar: String
		let startWithSap: Int
		let segmentBase: SegmentBase
		
		init(object: MarshaledObject) throws {
			id = try object.value(for: "id")
			bandwidth = try object.value(for: "bandwidth")
			mimeType = try object.value(for: ["mimeType", "mime_type"])
			codecs = try object.value(for: "codecs")
			width = try object.value(for: "width")
			height = try object.value(for: "height")
			frameRate = try object.value(for: ["frameRate", "frame_rate"])
//			sar = try object.value(for: "sar")
				
			startWithSap = try object.value(for: ["startWithSap", "start_with_sap", "startWithSAP"])
			segmentBase = try object.value(for: ["SegmentBase", "segment_base"])
//			["SegmentBase", "segment_base"]
			
			
			var urls = [String]()
			urls.append(try object.value(for: ["baseUrl", "base_url"]))
			urls.append(contentsOf: (try? object.value(for: ["backupUrl", "backup_url"])) ?? [])
			urls = MBGA.update(urls)
			
			guard urls.count > 0 else {
				throw VideoGetError.invalidLink
			}
			
			url = urls.removeFirst()
			backupUrl = urls
		}
		
		struct SegmentBase: Unmarshaling {
			let initialization: String
			let indexRange: String
			
			init(object: MarshaledObject) throws {
				initialization = try object.value(for: "Initialization")
				indexRange = try object.value(for: "indexRange")
			}
		}
	}
	
	func preferVideo(_ id: Int) -> AVObject? {
		let preferVideos = video.filter {
			switch Preferences.shared.bilibiliCodec {
			case 0:
				return $0.codecs.starts(with: "av01") || $0.codecs.starts(with: "av1")
			case 1:
				return $0.codecs.starts(with: "hev")
			default:
				return $0.codecs.starts(with: "avc")
			}
		}
		
		let video = preferVideos.first {
			$0.id == id
		} ?? video.filter {
			$0.id == id
		}.first {
			$0.codecs.starts(with: "avc") ||
			$0.codecs.starts(with: "hev") ||
			$0.codecs.starts(with: "av01") ||
			$0.codecs.starts(with: "av1")
		}
		
		return video
	}
	
	func preferAudio() -> AVObject? {
		audio.max(by: { $0.bandwidth > $1.bandwidth })
	}
}


extension MarshaledObject {
	func value<A: ValueType>(for keys: [KeyType]) throws -> A {
		for key in keys {
			if let any = self.optionalAny(for: key),
			   let re = try? A.value(from: any) as? A {
				return re
			}
		}
		throw MarshalError.keyNotFound(key: keys.map({ $0.stringValue }).joined(separator: "|"))
	}
	
	func value<A: ValueType>(for keys: [KeyType], discardingErrors: Bool = false) throws -> [A] {
		for key in keys {
			if let any = self.optionalAny(for: key),
			   let re = try? Array<A>.value(from: any, discardingErrors: discardingErrors) {
				return re
			}
		}
		throw MarshalError.keyNotFound(key: keys.map({ $0.stringValue }).joined(separator: "|"))
	}
}

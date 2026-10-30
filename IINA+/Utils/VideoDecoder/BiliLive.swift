//
//  BiliLive.swift
//  IINA+
//
//  Created by xjbeta on 4/26/22.
//  Copyright © 2022 xjbeta. All rights reserved.
//

import Cocoa
import Marshal

actor BiliLive: SupportSiteProtocol {
    
    enum APIType {
        case playUrl, roomPlayInfo, html
    }
    
	func liveInfo(_ url: String) async throws -> any LiveInfo {
		var info = try await getBiliLiveRoomId(url)
		let uInfo = try await getBiliUserInfo(info.roomId)
		
		info.name = uInfo.name
		info.avatar = uInfo.avatar
		
		return info
	}
	
	func decodeUrl(_ url: String) async throws -> YouGetJSON {
		var re = YouGetJSON(rawUrl: url)
		
		let info = try await getBiliLiveRoomId(url, lane: .parse)
		re.title = info.title
		re.id = info.roomId
		
		func results() -> YouGetJSON {
			let ss = re.streams.filter {
				($0.value.url ?? "").count > 0
			}.max {
				$0.value.quality > $1.value.quality
			}?.value
			
			if let ss {
				re.streams.filter {
					$0.value.quality > ss.quality
				}.forEach {
					re.streams[$0.key] = nil
				}
			}
			return re
		}
		
		do {
			re = try await getBiliLiveJSON(re, with: .roomPlayInfo)
			return results()
		} catch {
#if DEBUG
			assert(false, error.localizedDescription)
#endif
			Log(error)
		}
		
		do {
			re = try await getBiliLiveJSON(re, with: .playUrl)
			return results()
		} catch {
#if DEBUG
			assert(false, error.localizedDescription)
#endif
			Log(error)
		}
		
		re = try await getBiliLiveJSON(re, with: .html)
		return results()
	}
    
    func getBiliLiveRoomId(_ url: String, lane: NetLane = .status) async throws -> BiliLiveInfo {
		let u = "https://api.live.bilibili.com/room/v1/Room/get_info?room_id=\(url.lastPathComponent)"
		
		let data = try await Net.get(u, site: .biliLive, lane: lane).data
		let json: JSONObject = try JSONParser.JSONObjectWithData(data)
		let longID: Int = try json.value(for: "data.room_id")

		var info = BiliLiveInfo()
		info.title = try json.value(for: "data.title")
		info.isLiving = try json.value(for: "data.live_status") == 1
		info.roomId = longID
		info.cover = try json.value(for: "data.user_cover")
		return info
    }
    
	func getBiliUserInfo(_ roomId: Int, lane: NetLane = .status) async throws -> BiliLiveInfo {
		let u = "https://api.live.bilibili.com/live_user/v1/UserInfo/get_anchor_in_room?roomid=\(roomId)"
		
		let data = try await Net.get(u, site: .biliLive, lane: lane).data
		let json: JSONObject = try JSONParser.JSONObjectWithData(data)
		
		var info = BiliLiveInfo()
		info.name = try json.value(for: "data.info.uname")
		info.avatar = try json.value(for: "data.info.face")
		return info
		
	}
    
	func getBiliLiveJSON(_ yougetJSON: YouGetJSON, _ quality: Int = 30000, with apiType: APIType = .roomPlayInfo) async throws -> YouGetJSON {
        
        let result = yougetJSON
        let roomID = result.id
        
        switch apiType {
        case .playUrl:
            let u = "https://api.live.bilibili.com/room/v1/Room/playUrl?cid=\(roomID)&qn=\(quality)&platform=web"
            
			let data = try await Net.get(u, site: .biliLive, lane: .parse).data
			let json: JSONObject = try JSONParser.JSONObjectWithData(data)
			
			let playUrl: BiliLiveOldPlayUrl = try BiliLiveOldPlayUrl(object: json)
			return playUrl.write(to: result)
        case .roomPlayInfo:
			// 4K dolby
            let u = "https://api.live.bilibili.com/xlive/web-room/v2/index/getRoomPlayInfo?room_id=\(roomID)&protocol=0,1&format=0,1,2&codec=0,1&qn=\(quality)&platform=web&ptype=8&dolby=5"

			let data = try await Net.get(u, site: .biliLive, lane: .parse).data
			let json: JSONObject = try JSONParser.JSONObjectWithData(data)
			
			if try json.value(for: "data.encrypted") == true,
			   try json.value(for: "data.pwd_verified") == false {
				throw VideoGetError.needPassWork
			}
			
			let playUrl: BiliLivePlayUrl = try BiliLivePlayUrl(object: json)
			return playUrl.write(to: result)
        case .html:
            let u = "https://live.bilibili.com/\(roomID)"
			
			let string = try await Net.get(u, site: .biliLive, lane: .parse).string
			let s = string.subString(from: "<script>window.__NEPTUNE_IS_MY_WAIFU__=", to: "</script>")
			let data = s.data(using: .utf8) ?? Data()
			
			let json: JSONObject = try JSONParser.JSONObjectWithData(data)
			let playUrl: BiliLivePlayUrl = try json.value(for: "roomInitRes")
			return playUrl.write(to: result)
        }
    }
    
    func getRoomList(_ url: String) async throws -> (String, [VideoTreeNode]) {
        var re = [VideoTreeNode]()
		
		let string = try await Net.get(url, site: .biliLive).string
		
		let initSelectors: [VideoTreeNode] = {
			let s = string.subString(from: "window.__initialState = ", to: ";\n")
			guard let data = s.data(using: .utf8),
				  let json: JSONObject = try? JSONParser.JSONObjectWithData(data) else { return [] }
			
			if let list: [BiliLiveRoomList] = try? json.value(for: "live-non-revenue-player") {
				re = list.first?.roomList.enumerated().map {
					VideoTreeNode(
						site: .biliLive,
						index: $0.offset,
						title: $0.element.tabText,
						id: $0.element.roomId)
				} ?? []
			} else {
				re = self.findAllRoomIds(s).enumerated().map {
					VideoTreeNode(
						site: .biliLive,
						index: $0.offset,
						title: "",
						id: $0.element)
				}
			}
			return re
		}()
		
		let infoData = try await liveInfos(initSelectors.compactMap({ Int($0.id) }))
		
		guard let json: JSONObject = try? JSONParser.JSONObjectWithData(infoData) else { return ("", []) }
		
		let rooms: [String: BiliLiveBaseInfo] = try json.value(for: "data.by_room_ids")
		
		re = re.map { node in
			let id = node.id
			guard let info = rooms[id] ?? rooms.values.first(where: { $0.shortId == Int(id) }) else {
				return VideoTreeNode(
					site: .biliLive,
					index: node.index,
					title: node.title,
					id: id,
					url: "https://live.bilibili.com/\(id)")
			}
			return VideoTreeNode(
				site: .biliLive,
				index: node.index,
				title: node.title == "" ? info.uname : node.title,
				id: id,
				url: info.url,
				isLiving: info.isLiving)
		}
		return ("", re)
    }
    
    func liveInfos(_ roomIds: [Int], lane: NetLane = .status) async throws -> Data {
        let s = roomIds.filter {
            $0 > 0
        }.map {
            "room_ids=\($0)"
        }.joined(separator: "&")
        
        guard s.count > 0 else { return Data() }
        
        let u = "https://api.live.bilibili.com/xlive/web-room/v1/index/getRoomBaseInfo?\(s)&req_biz=web_room_componet"
		return try await Net.get(u, site: .biliLive, lane: lane).data
    }
	
	private func findAllRoomIds(_ str: String) -> [String] {
		let key = #""roomId":""#
		var re = [String]()
		
		var ss = str
		while ss.contains(key) {
			ss = ss.subString(from: key)
			let rid = ss.subString(to: "\"")
			if let _ = Int(rid) {
				re.append(rid)
			}
		}
		
		return re
	}
}

struct BiliLiveInfo: Unmarshaling, LiveInfo {
    var title: String = ""
    var name: String = ""
    var avatar: String = ""
    var isLiving = false
    var roomId: Int = -1
    var cover: String = ""
    
    var site: Site = .biliLive
    
    init() {
    }
    
    init(object: MarshaledObject) throws {
        title = try object.value(for: "title")
        name = try object.value(for: "info.uname")
        avatar = try object.value(for: "info.face")
        isLiving = "\(try object.any(for: "live_status"))" == "1"
    }
}

struct BiliLiveBaseInfo: Unmarshaling {
    let roomId: Int
    let shortId: Int
    let isLiving: Bool
    let url: String
    
    let title: String
    let uname: String
    
    init(object: MarshaledObject) throws {
        roomId = try object.value(for: "room_id")
        shortId = try object.value(for: "short_id")
        isLiving = try object.value(for: "live_status") == 1
        url = try object.value(for: "live_url")
        title = try object.value(for: "title")
        uname = try object.value(for: "uname")
    }
}

struct BiliLiveOldPlayUrl: Unmarshaling {
    let currentQuality: Int
    let acceptQuality: [String]
    let currentQn: Int
    let qualityDescription: [QualityDescription]
    let durl: [Durl]
    
    struct QualityDescription: Unmarshaling {
        let qn: Int
        let desc: String
        init(object: MarshaledObject) throws {
            qn = try object.value(for: "qn")
            desc = try object.value(for: "desc")
        }
    }
    
    struct Durl: Unmarshaling {
        var url: String
        init(object: MarshaledObject) throws {
            url = try object.value(for: "url")
        }
    }
    
    init(object: MarshaledObject) throws {
        currentQuality = try object.value(for: "data.current_quality")
        acceptQuality = try object.value(for: "data.accept_quality")
        currentQn = try object.value(for: "data.current_qn")
        qualityDescription = try object.value(for: "data.quality_description")
        durl = try object.value(for: "data.durl")
    }
    
    func write(to yougetJson: YouGetJSON) -> YouGetJSON {
        var json = yougetJson
        let urls = durl.map {
            $0.url
        }
        let cqn = currentQn
        
        qualityDescription.forEach {
            var s = Stream(url: "")
            s.quality = $0.qn
            if cqn == $0.qn {
				var urls = MBGA.update(urls)
				s.url = urls.removeFirst()
				s.src = urls
            }
            json.streams[$0.desc] = s
        }
        return json
    }
}

struct BiliLivePlayUrl: Unmarshaling {
    let qualityDescriptions: [QualityDescription]
    let streams: [BiliLiveStream]

    struct QualityDescription: Unmarshaling {
        let qn: Int
        let desc: String
        init(object: MarshaledObject) throws {
            qn = try object.value(for: "qn")
            desc = try object.value(for: "desc")
        }
    }
    
    struct BiliLiveStream: Unmarshaling {
        let protocolName: String
        let formats: [Format]
        init(object: MarshaledObject) throws {
            protocolName = try object.value(for: "protocol_name")
            formats = try object.value(for: "format")
        }
    }
    
    struct Format: Unmarshaling {
        let formatName: String
        let codecs: [Codec]
        init(object: MarshaledObject) throws {
            formatName = try object.value(for: "format_name")
            codecs = try object.value(for: "codec")
        }
    }
    
    struct Codec: Unmarshaling {
        let codecName: String
        let currentQn: Int
        let acceptQns: [Int]
        let baseUrl: String
        let urlInfos: [UrlInfo]
        init(object: MarshaledObject) throws {
            codecName = try object.value(for: "codec_name")
            currentQn = try object.value(for: "current_qn")
            acceptQns = try object.value(for: "accept_qn")
            baseUrl = try object.value(for: "base_url")
            urlInfos = try object.value(for: "url_info")
        }
        
        func urls() -> [String] {
            urlInfos.map {
                $0.host + baseUrl + $0.extra
            }
        }
    }
    
    struct UrlInfo: Unmarshaling {
        let host: String
        let extra: String
        let streamTtl: Int
        init(object: MarshaledObject) throws {
            host = try object.value(for: "host")
            extra = try object.value(for: "extra")
            streamTtl = try object.value(for: "stream_ttl")
        }
    }
    
    init(object: MarshaledObject) throws {
        qualityDescriptions = try object.value(for: "data.playurl_info.playurl.g_qn_desc")
        streams = try object.value(for: "data.playurl_info.playurl.stream")
    }
    
    func write(to yougetJson: YouGetJSON) -> YouGetJSON {
        var json = yougetJson
        
        func write(_ codec: BiliLivePlayUrl.Codec) {
            qualityDescriptions.filter {
                codec.acceptQns.contains($0.qn)
            }.forEach {
                var s = Stream(url: "")
                s.quality = $0.qn
                if codec.currentQn == $0.qn {
                    var urls = MBGA.update(codec.urls())
                    s.url = urls.removeFirst()
                    s.src = urls
                }
                json.streams[$0.desc] = s
            }
        }
        
        if let codec = streams.first(where: { $0.protocolName == "http_stream" })?.formats.first(where: { $0.formatName == "flv" })?.codecs.first(where: { $0.codecName == "avc" }) {
			
			// FLV AVC
            write(codec)
        } else if let codec = streams.first(where: { $0.protocolName == "http_hls" })?.formats.first(where: { $0.formatName == "fmp4" })?.codecs.first(where: { $0.codecName == "avc" }) {
			
			// fmp4 AVC
			write(codec)
		}
        
        // M3U8 HEVC
        if Preferences.shared.bililiveHevc,
		   !Preferences.shared.enableFlvjs,
           let codec = streams.first(where: { $0.protocolName == "http_hls" })?.formats.first(where: { $0.formatName == "fmp4" })?.codecs.first(where: { $0.codecName == "hevc" }) {
            write(codec)
        }
		
		json.streams.forEach {
			if $0.value.url == nil,
			   $0.value.src.count == 0 {
				json.streams[$0.key] = nil
			}
		}
		
        return json
    }
}

struct BiliLiveRoomList: Unmarshaling {
    let defaultRoomId: String
    let roomList: [Room]
    
    struct Room: Unmarshaling {
        let roomId: String
        let tabText: String
        init(object: MarshaledObject) throws {
            roomId = try object.value(for: "roomId")
            tabText = try object.value(for: "tabText")
        }
    }
    
    init(object: MarshaledObject) throws {
        defaultRoomId = try object.value(for: "defaultRoomId")
        roomList = try object.value(for: "roomsConfig")
    }
}


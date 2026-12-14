//
//  ApiRequest.swift
//  BilibiliLive
//
//  Created by yicheng on 2021/4/25.
//

import Alamofire
import CryptoKit
import Foundation
import SwiftyJSON

struct LoginToken: Codable, Equatable {
    let mid: Int
    let accessToken: String
    let refreshToken: String
    let expiresIn: Int
    var expireDate: Date?
}

enum ApiRequest {
    // These replies are applied explicitly by AccountManager, not by URLSession.
    private static let credentialSession: Session = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return Session(configuration: configuration)
    }()

    static let appkey = "5ae412b53418aac5"
    static let appsec = "5b9cf6c9786efd204dcf0c1ce2d08436"

    enum EndPoint {
        static let loginQR = "https://passport.bilibili.com/x/passport-tv-login/qrcode/auth_code"
        static let verifyQR = "https://passport.bilibili.com/x/passport-tv-login/qrcode/poll"
        static let refresh = "https://passport.bilibili.com/api/v2/oauth2/refresh_token"
        static let ssoCookie = "https://passport.bilibili.com/api/login/sso"
        static let feed = "https://app.bilibili.com/x/v2/feed/index"
        static let season = "https://api.bilibili.com/pgc/view/v2/app/season"
    }

    enum LoginState {
        case success(token: LoginToken, cookies: [HTTPCookie])
        case fail
        case expire
        case waiting
    }

    static func getToken() -> LoginToken? {
        return AccountManager.shared.activeAccount?.token
    }

    static func isLogin() -> Bool {
        return AccountManager.shared.isLoggedIn
    }

    static func sign(for param: [String: Any]) -> [String: Any] {
        var newParam = param
        newParam["appkey"] = appkey
        newParam["ts"] = "\(Int(Date().timeIntervalSince1970))"
        newParam["local_id"] = "0"
        newParam["mobi_app"] = "iphone"
        newParam["device"] = "pad"
        newParam["device_name"] = "iPad"
        var rawParam = newParam
            .sorted(by: { $0.0 < $1.0 })
            .map({ "\($0.key)=\($0.value)" })
            .joined(separator: "&")
        rawParam.append(appsec)

        let md5 = Insecure.MD5
            .hash(data: rawParam.data(using: .utf8)!)
            .map { String(format: "%02hhx", $0) }
            .joined()
        newParam["sign"] = md5
        return newParam
    }

    static func logout(complete: ((Bool) -> Void)? = nil) {
        var hasAccount = false
        if let account = AccountManager.shared.activeAccount {
            hasAccount = AccountManager.shared.removeAccount(account)
        }
        complete?(hasAccount)
    }

    static func requestJSON(_ url: URLConvertible,
                            method: HTTPMethod = .get,
                            parameters: Parameters = [:],
                            auth: Bool = true,
                            encoding: ParameterEncoding = URLEncoding.default,
                            isolatedCredentials: Bool = false,
                            complete: ((Result<JSON, RequestError>) -> Void)? = nil)
    {
        var parameters = parameters
        if auth {
            parameters["access_key"] = getToken()?.accessToken
        }
        parameters = sign(for: parameters)
        let session = isolatedCredentials ? credentialSession : Session.default
        session.request(url, method: method, parameters: parameters, encoding: encoding).responseData { response in
            switch response.result {
            case let .success(data):
                let json = JSON(data)
                if !isolatedCredentials { print(json) }
                let errorCode = json["code"].intValue
                if errorCode != 0 {
                    if errorCode == -101, !isolatedCredentials {
                        AccountManager.shared.handleAuthenticationFailure()
                        if !AccountManager.shared.isLoggedIn {
                            AppDelegate.shared.showLogin()
                        }
                    }
                    let message = json["message"].stringValue
                    if !isolatedCredentials { print(errorCode, message) }
                    complete?(.failure(.statusFail(code: errorCode, message: message)))
                    return
                }
                complete?(.success(json))
            case let .failure(err):
                if !isolatedCredentials { print(err) }
                complete?(.failure(.networkFail))
            }
        }
    }

    static func request<T: Decodable>(_ url: URLConvertible,
                                      method: HTTPMethod = .get,
                                      parameters: Parameters = [:],
                                      auth: Bool = true,
                                      encoding: ParameterEncoding = URLEncoding.default,
                                      decoder: JSONDecoder = JSONDecoder(),
                                      isolatedCredentials: Bool = false,
                                      complete: ((Result<T, RequestError>) -> Void)?)
    {
        requestJSON(url, method: method, parameters: parameters, auth: auth, encoding: encoding, isolatedCredentials: isolatedCredentials) { result in
            switch result {
            case let .success(data):
                do {
                    let data = try data["data"].rawData()
                    let object = try decoder.decode(T.self, from: data)
                    complete?(.success(object))
                } catch let err {
                    let message = isolatedCredentials ? "Invalid credential response" : err.localizedDescription + String(describing: err)
                    if !isolatedCredentials { print(err) }
                    complete?(.failure(.decodeFail(message: message)))
                }
            case let .failure(err):
                complete?(.failure(err))
            }
        }
    }

    static func request<T: Decodable>(_ url: URLConvertible,
                                      method: HTTPMethod = .get,
                                      parameters: Parameters = [:],
                                      auth: Bool = true,
                                      encoding: ParameterEncoding = URLEncoding.default,
                                      decoder: JSONDecoder = JSONDecoder()) async throws -> T
    {
        try await withCheckedThrowingContinuation { configure in
            request(url, method: method, parameters: parameters, auth: auth, encoding: encoding, decoder: decoder) { resp in
                configure.resume(with: resp)
            }
        }
    }

    static func requestLoginQR(handler: ((String, String) -> Void)? = nil) {
        class Resp: Codable {
            let authCode: String
            let url: String
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        request(EndPoint.loginQR, method: .post, auth: false, decoder: decoder, isolatedCredentials: true) {
            (result: Result<Resp, RequestError>) in
            switch result {
            case let .success(res):
                handler?(res.authCode, res.url)
            case let .failure(error):
                print(error)
            }
        }
    }

    struct LoginResp: Codable {
        struct CookieInfo: Codable {
            let domains: [String]
            let cookies: [Cookie]
            func toCookies() -> [HTTPCookie] {
                domains.map { domain in
                    cookies.compactMap { $0.toCookie(domain: domain) }
                }.reduce([], +)
            }
        }

        struct Cookie: Codable {
            let name: String
            let value: String
            let httpOnly: Int
            let expires: Int

            func toCookie(domain: String) -> HTTPCookie? {
                HTTPCookie(properties: [.domain: domain,
                                        .name: name,
                                        .value: value,
                                        .expires: Date(timeIntervalSince1970: TimeInterval(expires)),
                                        HTTPCookiePropertyKey("HttpOnly"): httpOnly,
                                        .path: ""])
            }
        }

        var tokenInfo: LoginToken
        let cookieInfo: CookieInfo
    }

    static func verifyLoginQR(code: String, handler: ((LoginState) -> Void)? = nil) {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        request(EndPoint.verifyQR,
                method: .post, parameters: ["auth_code": code], auth: false, decoder: decoder, isolatedCredentials: true)
        {
            (result: Result<LoginResp, RequestError>) in
            switch result {
            case var .success(res):
                res.tokenInfo.expireDate = Date().addingTimeInterval(TimeInterval(res.tokenInfo.expiresIn))
                let cookies = res.cookieInfo.toCookies()
                handler?(.success(token: res.tokenInfo, cookies: cookies))
            case let .failure(error):
                switch error {
                case let .statusFail(code, _):
                    switch code {
                    case 86038: handler?(.expire)
                    case 86039: handler?(.waiting)
                    default:
                        break
                    }
                default:
                    break
                }
            }
        }
    }

    static func refreshToken() {
        let accounts = AccountManager.shared
        guard let (revision, previous) = accounts.beginRefresh() else { return }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        request(EndPoint.refresh, method: .post,
                parameters: ["refresh_token": previous.refreshToken, "access_key": previous.accessToken],
                auth: false, decoder: decoder, isolatedCredentials: true) {
            (result: Result<LoginResp, RequestError>) in
            defer { accounts.finishRefresh(revision: revision) }
            guard accounts.isCurrentSession(revision, token: previous) else { return }
            switch result {
            case var .success(res):
                res.tokenInfo.expireDate = Date().addingTimeInterval(TimeInterval(res.tokenInfo.expiresIn))
                accounts.applyRefresh(token: res.tokenInfo, cookies: res.cookieInfo.toCookies(),
                                      replacing: previous, revision: revision)
            case let .failure(.statusFail(code, _)) where code == -101:
                accounts.handleAuthenticationFailure()
                if !accounts.isLoggedIn { AppDelegate.shared.showLogin() }
            case .failure:
                Logger.warn("Account token refresh failed")
            }
        }
    }

    struct FeedResp: Codable {
        let items: [Items]

        struct Items: DisplayData, Codable {
            let can_play: Int?
            let title: String
            let param: String
            let args: Args
            let avatar_info: Avatar
            let player_args: PlayerArgs?
            let idx: Int
            let cover: String
            let goto: String
            let top_rcmd_reason: String?
            let bottom_rcmd_reason: String?
            let desc: String?
            let cover_left_text_1: String?
            let cover_left_text_2: String?
            let cover_left_text_3: String?
            let cover_right_text: String?

            enum CodingKeys: String, CodingKey {
                case can_play, title, param, args, idx, cover, goto, top_rcmd_reason, bottom_rcmd_reason, desc, player_args
                case cover_left_text_1, cover_left_text_2, cover_left_text_3, cover_right_text
                case avatar_info = "avatar"
            }

            var ownerName: String {
                return args.up_name ?? ""
            }

            var pic: URL? {
                return URL(string: cover)
            }

            var date: String? {
                if let top_rcmd_reason {
                    return top_rcmd_reason
                }
                if let bottom_rcmd_reason {
                    return bottom_rcmd_reason
                }
                if let desc, desc.contains("·") {
                    return desc.components(separatedBy: "·").last?.trimmingCharacters(in: .whitespaces)
                }
                return nil
            }

            var avatar: URL? { URL(string: avatar_info.cover ?? "") }
            var overlay: DisplayOverlay? {
                var leftItems = [DisplayOverlay.DisplayOverlayItem]()
                var rightItems = [DisplayOverlay.DisplayOverlayItem]()
                if let text = cover_left_text_1 {
                    leftItems.append(DisplayOverlay.DisplayOverlayItem(icon: "play.rectangle", text: text))
                }
                if let text = cover_left_text_2 {
                    leftItems.append(DisplayOverlay.DisplayOverlayItem(icon: "list.bullet.rectangle", text: text))
                }
                if let text = cover_right_text ?? cover_left_text_3 {
                    rightItems.append(DisplayOverlay.DisplayOverlayItem(icon: nil, text: text))
                }
                return DisplayOverlay(leftItems: leftItems, rightItems: rightItems)
            }
        }

        struct Args: Codable, Hashable {
            let up_name: String?
//            let aid: Int?
        }

        struct Avatar: Codable, Hashable {
            let cover: String?
        }

        struct PlayerArgs: Codable, Hashable {
            let aid: Int?
            let cid: Int?
            let duration: Int?
            let type: String?

            enum CodingKeys: String, CodingKey {
                case aid, cid, duration, type
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                if let intVal = try? container.decodeIfPresent(Int.self, forKey: .aid) {
                    aid = intVal
                } else if let stringVal = try? container.decodeIfPresent(String.self, forKey: .aid) {
                    aid = Int(stringVal)
                } else {
                    aid = nil
                }

                if let intVal = try? container.decodeIfPresent(Int.self, forKey: .cid) {
                    cid = intVal
                } else if let stringVal = try? container.decodeIfPresent(String.self, forKey: .cid) {
                    cid = Int(stringVal)
                } else {
                    cid = nil
                }

                if let intVal = try? container.decodeIfPresent(Int.self, forKey: .duration) {
                    duration = intVal
                } else if let stringVal = try? container.decodeIfPresent(String.self, forKey: .duration) {
                    duration = Int(stringVal)
                } else {
                    duration = nil
                }

                type = try? container.decodeIfPresent(String.self, forKey: .type)
            }
        }
    }

    static func getFeeds(lastIdx: Int = 0) async throws -> [FeedResp.Items] {
        let idx = "\(lastIdx)"
        let resp: FeedResp = try await request(EndPoint.feed, parameters: ["idx": idx, "flush": "0", "column": "4", "device": "pad", "pull": idx == "0" ? "1" : "0"])
        return resp.items.filter({ $0.goto == "av" })
    }

    static func requestDislike(aid: Int, dislike: Bool) {
        requestJSON("https://app.biliapi.net/x/v2/view/dislike", method: .post, parameters: ["aid": aid, "dislike": dislike ? 0 : 1])
    }

    struct BangumiInfo: Codable, Hashable {
        struct Stat: Codable, Hashable {
            let coins, danmakus, favorite, favorites: Int
            let likes, reply, share, views: Int
        }

        struct Rights: Codable, Hashable {
            let area_limit: Int
            let ban_area_show: Int
        }

        struct UserStatus: Codable, Hashable {
            let follow: Int
            let follow_status: Int
        }

        let title: String
        let cover: String
        let evaluate: String?
        let season_id: Int
        let season_title: String
        let user_status: UserStatus
        let stat: Stat
        let rights: Rights
    }

    static func requestBangumiInfo(epid: Int) async throws -> BangumiInfo {
        let info: BangumiInfo = try await request(EndPoint.season, parameters: ["ep_id": "\(epid)"])
        return info
    }

    static func requestBangumiInfo(seasonID: Int) async throws -> BangumiInfo {
        let info: BangumiInfo = try await request(EndPoint.season, parameters: ["season_id": "\(seasonID)"])
        return info
    }

    struct UpSpaceListData: Codable, Hashable, DisplayData, PlayableData {
        let title: String
        let author: String
        let param: String
        let cover: URL?
        let play: Int
        let danmaku: Int
        let duration: Int
        let ctime: Int

        // PlayableData
        var aid: Int { return Int(param) ?? 0 }
        var cid: Int { return 0 }

        // DisplayData
        var ownerName: String {
            return author
        }

        var pic: URL? { return cover }
        var date: String? { DateFormatter.stringFor(timestamp: ctime) }
        var overlay: DisplayOverlay? {
            var leftItems = [DisplayOverlay.DisplayOverlayItem]()
            var rightItems = [DisplayOverlay.DisplayOverlayItem]()
            leftItems.append(DisplayOverlay.DisplayOverlayItem(icon: "play.rectangle", text: play == 0 ? "-" : play.numberString()))
            leftItems.append(DisplayOverlay.DisplayOverlayItem(icon: "list.bullet.rectangle", text: danmaku == 0 ? "-" : danmaku.numberString()))
            rightItems.append(DisplayOverlay.DisplayOverlayItem(icon: nil, text: TimeInterval(duration).timeString()))
            return DisplayOverlay(leftItems: leftItems, rightItems: rightItems)
        }
    }

    static func requestUpSpaceVideo(mid: Int, lastAid: Int?, pageSize: Int = 20, order: String = "pubdate") async throws -> [UpSpaceListData] {
        struct Resp: Codable {
            let item: [UpSpaceListData]
        }

        var param: Parameters = ["vmid": mid, "ps": pageSize, "actionKey": "appkey", "disable_rcmd": 0, "fnval": 976, "fnver": 0, "force_host": 0, "fourk": 1, "order": order, "player_net": 1, "qn": 120]
        if let lastAid {
            param["aid"] = lastAid
        }
        let resp: Resp = try await request("https://app.bilibili.com/x/v2/space/archive/cursor", parameters: param)
        return resp.item
    }
}

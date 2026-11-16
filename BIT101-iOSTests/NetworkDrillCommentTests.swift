#if DEBUG
import Foundation
import ClientCore
@testable import ScheduleInfrastructure
import StorageCore
import MediaKit
import SchedulePorts
import ScorePorts
import ScoreDomain
import UIKit
import Testing
import ScheduleDomain
import TransportCore
import CommunityCore
import CommunityTransport
@testable import GalleryFeature
@testable import PaperFeature
@testable import MineFeature
import CourseFeature
@testable import BIT101_iOS

@MainActor
extension ReleaseNetworkDrillLifecycleTests {
    @Test(.timeLimit(.minutes(1)), arguments: CommunityWriteDrill.Kind.allCases)
    func directedRepliesUseEachProductionService(kind: CommunityWriteDrill.Kind) async throws {
        let transport = CommentTransport()
        let operations = commentOperations(transport)
        let destination = CommunityWriteDrill.CommentDestination(
            kind: kind, object: "comment42",
            replyObjectID: "comment43", replyUID: 7)
        let reply = try await operations.comment(destination, "功能验收", { _ in }, {})
        let payload = try #require(transport.submissions.last)
        #expect(payload["obj"] as? String == "comment42")
        #expect(
            payload["reply_obj"] as? String == "comment43" && payload["reply_uid"] as? Int == 7)
        #expect(payload["rate"] == nil && reply.rate == 0)
        #expect(reply.replyObj == "comment43" && reply.replyUser.id == 7)
        #expect(reply.images.count == (kind == .poster ? 1 : 0))
    }
    @Test(.timeLimit(.minutes(1))) func knownCommentReadsStopAtTheirPage() async throws {
        let transport = CommentTransport()
        let operations = commentOperations(transport)
        #expect(try await operations.comments("course42", [42]).map(\.id) == [42])
        #expect(transport.pages == ["new:0"])
        transport.pages.removeAll()
        #expect(Set(try await operations.comments("course42", nil).map(\.id)) == [41, 42])
        #expect(transport.pages == ["old:0", "old:1", "old:2"])
        transport.pages.removeAll()
        #expect(try await operations.comments("course42", [99]).allSatisfy { $0.id != 99 })
        #expect(transport.pages == ["new:0", "new:1", "new:2"])
    }
    private func commentOperations(_ transport: CommentTransport)
        -> CommunityWriteDrill.Operations
    {
        let session = CommunitySession(
            httpClient: HTTPClient(transport: transport, observer: nil),
            baseURL: AppURL.required("https://example.invalid"),
            credentials: {
                .init(identity: .init(accountIdentifier: "preset"), cookie: "preset")
            }, refresh: { _ in })
        return .production(
            papers: PaperService(session: session), courses: CourseService(session: session),
            gallery: GalleryService(
                session: session,
                preferences: {
                    CommunityPreferenceSnapshot(
                        hideBots: false, hiddenUserIDs: [], hideAnonymous: false,
                        useWebView: false, hideMakeupOutliers: false)
                }))
    }
    private final class CommentTransport: HTTPTransport {
        var submissions: [[String: Any]] = []
        var pages: [String] = []
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let url = try #require(request.url)
            let response: Any
            if url.path == "/upload/image" {
                response = ["mid": "preset-image", "url": "", "low_url": ""]
            } else if request.httpMethod == "POST" {
                let body = try #require(request.httpBody)
                let payload = try #require(
                    JSONSerialization.jsonObject(with: body) as? [String: Any])
                submissions.append(payload)
                response = comment(
                    id: 44, object: payload["obj"] as? String ?? "", payload: payload)
            } else {
                let query =
                    try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
                    .queryItems ?? []
                let order = query.first { $0.name == "order" }?.value ?? ""
                let page = Int(query.first { $0.name == "page" }?.value ?? "0") ?? 0
                pages.append("\(order):\(page)")
                response =
                    page < 2
                    ? [comment(id: order == "new" ? 42 - page : 41 + page, object: "course42")]
                    : []
            }
            return (
                try JSONSerialization.data(withJSONObject: response),
                try #require(
                    HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            )
        }
        private func comment(id: Int, object: String, payload: [String: Any] = [:]) -> [String:
            Any]
        {
            func user(_ id: Int) -> [String: Any] {
                [
                    "id": id, "create_time": "", "nickname": "功能验收", "motto": "",
                    "avatar": ["mid": "", "url": "", "low_url": ""],
                    "identity": [
                        "id": 1, "color": "", "text": "", "create_time": "", "update_time": "",
                    ],
                ]
            }
            let mids = payload["image_mids"] as? [String] ?? []
            return [
                "id": id, "obj": object,
                "images": mids.map { ["mid": $0, "url": "", "low_url": ""] },
                "user": user(1), "anonymous": false, "create_time": "", "update_time": "",
                "like": false,
                "like_num": 0, "comment_num": 0, "own": true,
                "rate": payload["rate"] as? Int ?? 0,
                "reply_user": user(payload["reply_uid"] as? Int ?? 0),
                "reply_obj": payload["reply_obj"] as? String ?? "",
                "text": payload["text"] as? String ?? "功能验收", "sub": [],
            ]
        }
    }

    final class CommunityWorld {
        var followsTarget = true
        var account = 1
        var nextID = 100
        var contents: [String: CommunityWriteDrill.Content] = [
            "poster77": .init(text: "原有内容", owned: true, liked: false),
            "course1": .init(text: "", owned: false, liked: true),
        ]
        var rows: [String: [CommunityComment]] = [:]
        var delayedContents: [String: CommunityWriteDrill.Content] = [:]
        var delayedRows: [String: [CommunityComment]] = [:]
        var delayedParent: String?
        var delayedFollow: Bool?
        var delayedCourseLike: Bool?
        var creationVisible = false
        var pending: Data?
        var commentDeletionRequests: [Int] = []
        var stage: String
        var injected = false
        var cancel: (() -> Void)?
        init(stage: String) { self.stage = stage }
        private func switchAccount(during operation: String) -> Bool {
            guard stage == "switch-" + operation, !injected else { return false }
            injected = true
            account = 2
            return true
        }
        private var user: CommunityUser { makeUser(1) }
        private func makeUser(_ id: Int) -> CommunityUser {
            CommunityUser(
                id: id, createTime: "", nickname: "功能验收",
                avatar: .init(mid: "", url: "", lowUrl: ""), motto: "",
                identity: .init(
                    id: 1, color: "", text: "", createTime: "", updateTime: "", deleteTime: nil)
            )
        }
        private func createContent(
            _ kind: CommunityWriteDrill.Kind, _ text: String,
            _ record: CommunityWriteDrill.Operations.RecordImage,
            _ submit: CommunityWriteDrill.Operations.RecordSubmission
        ) async throws -> Int {
            if self.stage == "upload-poster" { throw URLError(.networkConnectionLost) }
            if self.stage == "cancel-before-poster" { self.cancel?() }
            if self.stage == "invalid-paper" && kind == .paper {
                throw NSError(
                    domain: "BIT101.Paper", code: 400,
                    userInfo: [NSLocalizedDescriptionKey: "参数错误awa"])
            }
            if self.stage == "signed-out-paper" && kind == .paper {
                throw PaperServiceError.notLoggedIn
            }
            if self.stage == "broken-image" { try record("preset-image") }
            try submit()
            if self.stage == "unsent-poster" {
                throw CommunityWriteDrill.SubmissionNotSent(
                    underlying: CancellationError())
            }
            self.nextID += 1
            let id = self.nextID
            self.contents[kind.rawValue + String(id)] = .init(
                text: text, owned: true, liked: false,
                imageMids: [self.stage == "broken-image" ? "wrong" : "preset-image"],
                anonymous: self.stage == "create-anonymous-" + kind.rawValue,
                publicAccess: self.stage == "create-public-" + kind.rawValue,
                title: self.stage == "create-title"
                    ? "错误标题" : kind == .poster ? "功能验收" : text,
                intro: self.stage == "create-intro" ? "错误摘要" : text,
                tags: self.stage == "create-tags" ? ["错误标签"] : [],
                claimID: self.stage == "create-claim" ? 1 : 0,
                images: [
                    .init(
                        mid: "preset-image", url: "https://preset.invalid/image.jpg",
                        lowUrl: "https://preset.invalid/low.jpg")
                ])
            if self.stage == "persistent-find", kind == .paper, !self.injected {
                self.injected = true
                throw URLError(.networkConnectionLost)
            }
            if ["late-" + kind.rawValue, "hidden-" + kind.rawValue].contains(
                self.stage), !self.injected
            {
                self.injected = true
                if self.stage.hasPrefix("late-") {
                    let key = kind.rawValue + String(id)
                    self.delayedContents[key] = self.contents.removeValue(forKey: key)
                }
                throw URLError(.networkConnectionLost)
            }
            if self.stage == "lost-poster" && !self.injected {
                self.injected = true
                throw URLError(.networkConnectionLost)
            }
            return id
        }

        private func createComment(
            _ destination: CommunityWriteDrill.CommentDestination, _ text: String,
            _: CommunityWriteDrill.Operations.RecordImage,
            _ submit: CommunityWriteDrill.Operations.RecordSubmission
        ) async throws -> CommunityComment {
            let object = destination.object
            if self.stage == "upload-comment" { throw URLError(.networkConnectionLost) }
            if self.stage == "cancel-before-comment" { self.cancel?() }
            try submit()
            self.nextID += 1
            @MainActor func makeComment(_ id: Int, readback: Bool = false)
                -> CommunityComment
            {
                let reply = object.hasPrefix("comment")
                let wrongRate =
                    self.stage == "wrong-rating"
                    || self.stage == "readback-rating" && readback
                return CommunityComment(
                    id: id, obj: object,
                    images: [.init(mid: "preset-image", url: "", lowUrl: "")],
                    user: self.user,
                    anonymous: self.stage == "anonymous-reply" && reply,
                    createTime: "", updateTime: "", like: false, likeNum: 0,
                    commentNum: 0, own: true,
                    rate: object.hasPrefix("course") && !wrongRate ? 6 : 0,
                    replyUser: self.makeUser(
                        (self.stage == "wrong-reply-user" && reply
                            || self.stage == "wrong-directed-user"
                                && destination.replyUID != nil)
                            ? 77 : destination.replyUID ?? 0),
                    replyObj: (self.stage == "wrong-reply-object" && reply
                        || self.stage == "wrong-directed-object"
                            && destination.replyObjectID != nil)
                        ? "comment77" : destination.replyObjectID ?? "", text: text,
                    sub: [])
            }
            let value = makeComment(self.nextID)
            self.rows[object, default: []].append(
                makeComment(self.nextID, readback: true))
            let createdKind =
                destination.replyObjectID != nil
                ? "directed" : object.hasPrefix("comment") ? "reply" : "comment"
            if ["late-" + createdKind, "hidden-" + createdKind].contains(self.stage),
                !self.injected
            {
                self.injected = true
                self.delayedParent = object
                if self.stage.hasPrefix("late-") {
                    self.delayedRows[object] = self.rows.removeValue(forKey: object)
                }
                throw URLError(.networkConnectionLost)
            }
            if object.hasPrefix("comment") && !self.injected
                && ["lost-reply", "cancelled"].contains(self.stage)
            {
                self.injected = true
                self.cancel?()
                throw CancellationError()
            }
            if self.stage == "duplicate-comments", object.hasPrefix("comment"),
                let main = Int(object.dropFirst(7))
            {
                return makeComment(main)
            }
            return value
        }

        var operations: CommunityWriteDrill.Operations {
            .init(
                identity: { .init(accountIdentifier: String(self.account)) },
                account: { self.account }, course: { 1 },
                create: createContent,
                find: { kind, marker in
                    if self.stage == "persistent-find" && kind == .paper {
                        throw URLError(.timedOut)
                    }
                    if self.stage == "hidden-" + kind.rawValue, !self.creationVisible {
                        return []
                    }
                    return self.contents.compactMap { key, value in
                        guard key.hasPrefix(kind.rawValue), value.owned,
                            value.text.hasPrefix(marker)
                        else { return nil }
                        return Int(key.dropFirst(kind.rawValue.count))
                    }
                },
                read: { kind, id in
                    if self.stage == "route-read" {
                        throw NSError(domain: "BIT101.Gallery", code: 404)
                    }
                    if self.switchAccount(during: "read") { return nil }
                    return self.contents[kind.rawValue + String(id)]
                },
                edit: { kind, id, text in
                    let key = kind.rawValue + String(id)
                    self.contents[key] = .init(
                        text: text, owned: true, liked: false, imageMids: ["preset-image"],
                        anonymous: self.stage == "edit-anonymous-" + kind.rawValue,
                        publicAccess: self.stage == "edit-public-" + kind.rawValue,
                        title: self.stage == "edit-title"
                            ? "错误标题" : kind == .poster ? "功能验收" : text,
                        intro: self.stage == "edit-intro" ? "错误摘要" : text,
                        tags: self.stage == "edit-tags" ? ["错误标签"] : [],
                        claimID: self.stage == "edit-claim" ? 1 : 0)
                },
                delete: { kind, id in
                    try Task.checkCancellation()
                    if self.stage == "persistent-delete" && kind == .paper {
                        throw URLError(.timedOut)
                    }
                    if self.switchAccount(during: "delete") {
                        throw NSError(domain: "preset", code: 404)
                    }
                    if self.stage == "cleanup-failure" && !self.injected {
                        self.injected = true
                        throw URLError(.timedOut)
                    }
                    self.contents[kind.rawValue + String(id)] = nil
                },
                comments: { parent, _ in
                    if self.stage == "route-comments" {
                        throw NSError(domain: "BIT101.Gallery", code: 404)
                    }
                    if self.switchAccount(during: "comments") { return [] }
                    if self.delayedParent == parent, !self.creationVisible { return [] }
                    if self.stage == "deleted-parent-read", parent.hasPrefix("comment"),
                        let id = Int(parent.dropFirst(7)),
                        !self.rows.values.joined().contains(where: { $0.id == id })
                    {
                        throw NSError(
                            domain: "BIT101.Gallery", code: 500,
                            userInfo: [NSLocalizedDescriptionKey: "获取顶级对象失败Orz"])
                    }
                    return self.rows[parent] ?? []
                },
                comment: createComment,
                deleteComment: { id in
                    try Task.checkCancellation()
                    self.commentDeletionRequests.append(id)
                    if self.stage == "silent-comment-delete" { return }
                    if self.stage == "missing-comment" {
                        throw NSError(domain: "preset", code: 404)
                    }
                    if self.switchAccount(during: "comment-delete") {
                        throw NSError(domain: "preset", code: 404)
                    }
                    for parent in self.rows.keys {
                        self.rows[parent]?.removeAll { $0.id == id }
                    }
                    if self.stage == "lost-delete-response" && !self.injected {
                        self.injected = true
                        throw URLError(.networkConnectionLost)
                    }
                },
                like: { kind, id in
                    let key = kind.rawValue + String(id)
                    let old = try #require(self.contents[key])
                    if self.stage == "late-course-toggle", kind == .course {
                        self.delayedCourseLike = !old.liked
                        throw URLError(.timedOut)
                    }
                    if self.stage == "persistent-like" && kind == .course {
                        if !self.injected {
                            self.injected = true
                            self.contents[key] = .init(
                                text: old.text, owned: old.owned, liked: !old.liked,
                                imageMids: old.imageMids,
                                anonymous: old.anonymous, publicAccess: old.publicAccess)
                        }
                        throw URLError(.timedOut)
                    }
                    self.contents[key] = .init(
                        text: old.text, owned: old.owned, liked: !old.liked,
                        imageMids: old.imageMids,
                        anonymous: old.anonymous, publicAccess: old.publicAccess)
                    return !old.liked
                },
                likeComment: { _, id in
                    let parent = try #require(
                        self.rows.first(where: { $0.value.contains(where: { $0.id == id }) })?
                            .key)
                    let index = try #require(
                        self.rows[parent]?.firstIndex(where: { $0.id == id }))
                    let current = try #require(self.rows[parent]?[index])
                    let changed = !current.like
                    if self.stage != "comment-like-noop"
                        && !(self.stage == "comment-like-restore" && current.like)
                    {
                        self.rows[parent]?[index] = current.updatingLike(
                            changed, likeNum: changed ? 1 : 0)
                    }
                    return changed
                },
                verifyImages: { images in
                    guard !images.isEmpty, self.stage != "image-download" else {
                        throw URLError(.cannotDecodeContentData)
                    }
                }, followTarget: { 2 }, following: { _ in self.followsTarget },
                follow: { _ in
                    if self.stage == "late-follow-toggle" {
                        self.delayedFollow = !self.followsTarget
                        throw URLError(.timedOut)
                    }
                    if self.stage == "follow-noop"
                        || (self.stage == "follow-restore-noop" && !self.followsTarget)
                    {
                        return self.followsTarget
                    }
                    self.followsTarget.toggle()
                    if self.stage == "persistent-follow" { throw URLError(.timedOut) }
                    return self.stage == "follow-response-mismatch"
                        ? !self.followsTarget : self.followsTarget
                })
        }
        var drill: CommunityWriteDrill {
            .init(operations: operations, load: { self.pending }, save: { self.pending = $0 })
        }
    }
}

@MainActor
extension NetworkDrillResponseTests {
    func drillIdentity() -> CommunitySessionIdentity {
        .init(accountIdentifier: "preset")
    }

    func user(_ id: Int) -> CommunityUser {
        .init(
            id: id, createTime: "", nickname: "preset",
            avatar: .init(mid: "", url: "", lowUrl: ""), motto: "",
            identity: .init(
                id: 1, color: "", text: "", createTime: "", updateTime: "", deleteTime: nil))
    }

    final class MediaRoute: HTTPTransport {
        var calls: [(String, String)] = []
        var referenced: [[String]] = []
        var brokenReference = false
        var failUpload = false
        var onUpload: (() -> Void)?
        var image: [String: Any] {
            ["mid": "uploaded", "url": "https://example.invalid/image.jpg", "low_url": ""]
        }
        var user: [String: Any] {
            [
                "id": 1, "create_time": "", "nickname": "preset", "avatar": image, "motto": "",
                "identity": [
                    "id": 1, "color": "", "text": "", "create_time": "", "update_time": "",
                ],
            ]
        }
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let url = try #require(request.url)
            let method = request.httpMethod ?? "GET"
            calls.append((url.path, method))
            let result: [String: Any]
            if url.path == "/upload/image" {
                if failUpload { throw URLError(.networkConnectionLost) }
                #expect(
                    request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix(
                        "multipart/form-data;") == true)
                let body = try #require(request.httpBody)
                #expect(body.range(of: Data([0xFF, 0xD8])) != nil)
                result = image
                onUpload?()
            } else if method == "POST" {
                let body = try #require(request.httpBody)
                let payload = try #require(
                    JSONSerialization.jsonObject(with: body) as? [String: Any])
                referenced.append(try #require(payload["image_mids"] as? [String]))
                if url.path == "/posters" {
                    result = ["id": 9]
                } else {
                    result = [
                        "id": 10, "obj": "poster9", "images": [image], "user": user,
                        "anonymous": false,
                        "create_time": "", "update_time": "", "like": false, "like_num": 0,
                        "comment_num": 0,
                        "own": true, "rate": 0, "reply_user": user, "reply_obj": "",
                        "text": "preset", "sub": [],
                    ]
                }
            } else {
                result = [
                    "id": 9, "title": "preset", "text": "preset", "anonymous": false,
                    "claim": ["id": 0, "text": ""],
                    "comment_num": 0, "create_time": "", "edit_time": "",
                    "images": brokenReference ? [] : [image],
                    "like": false, "like_num": 0, "own": true, "plugins": "[]", "public": false,
                    "tags": [],
                    "update_time": "", "user": user,
                ]
            }
            return (
                try JSONSerialization.data(withJSONObject: result),
                try #require(
                    HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            )
        }
    }
}
#endif

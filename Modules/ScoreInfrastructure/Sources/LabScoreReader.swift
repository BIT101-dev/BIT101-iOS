import ClientCore
import Foundation
import ScoreDomain
import TransportCore

nonisolated enum LabScoreParser {
    private struct Envelope: Decodable, Sendable {
        struct Datas: Decodable, Sendable {
            struct Table: Decodable, Sendable {
                struct ExtParams: Decodable, Sendable {
                    let code: Int?
                    let msg: String?
                }
                let totalSize: Int?
                let rows: [RawRow]
                let extParams: ExtParams?
            }
            let cxzdxsdsycjlb: Table
        }
        let code: String?
        let datas: Datas

        enum CodingKeys: String, CodingKey {
            case code, datas
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if let text = try? container.decodeIfPresent(String.self, forKey: .code) {
                code = text
            } else if let number = try? container.decodeIfPresent(Int.self, forKey: .code) {
                code = String(number)
            } else {
                code = nil
            }
            datas = try container.decode(Datas.self, forKey: .datas)
        }
    }

    private struct RawRow: Decodable, Sendable {
        let wid: String?
        let term: String?
        let courseNumber: String?
        let courseName: String?
        let projectName: String?
        let scoreText: String
        let remark: String?

        enum CodingKeys: String, CodingKey {
            case wid = "WID"
            case term = "XNXQDM"
            case courseNumber = "KCH"
            case courseName = "KCM"
            case projectName = "SYXMMC"
            case score = "ZCJ"
            case remark = "CJBZ"
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            wid = try container.decodeIfPresent(String.self, forKey: .wid)
            term = try container.decodeIfPresent(String.self, forKey: .term)
            courseNumber = try container.decodeIfPresent(String.self, forKey: .courseNumber)
            courseName = try container.decodeIfPresent(String.self, forKey: .courseName)
            projectName = try container.decodeIfPresent(String.self, forKey: .projectName)
            remark = try container.decodeIfPresent(String.self, forKey: .remark)
            if let number = try? container.decodeIfPresent(Double.self, forKey: .score),
                number.isFinite
            {
                scoreText = LabScoreParser.formatNumericScore(number)
            } else if let integer = try? container.decodeIfPresent(Int.self, forKey: .score) {
                scoreText = String(integer)
            } else if let raw = try? container.decodeIfPresent(String.self, forKey: .score) {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if let number = Double(trimmed), number.isFinite {
                    scoreText = LabScoreParser.formatNumericScore(number)
                } else {
                    scoreText = trimmed.isEmpty ? "-" : trimmed
                }
            } else {
                scoreText = "-"
            }
        }
    }

    struct Page: Sendable {
        let totalSize: Int?
        let items: [ScoreLabItem]
    }

    @concurrent
    static func parsePage(_ data: Data, pageOffset: Int) async throws -> Page {
        try validateSchoolPayload(data)
        return try decodePage(data, pageOffset: pageOffset)
    }

    static func validateWarmup(_ data: Data) throws {
        try validateSchoolPayload(data)
    }

    private static func validateSchoolPayload(_ data: Data) throws {
        let prefix = String(decoding: data.prefix(16_384), as: UTF8.self)
        if let failure = SchoolServiceFailure.schoolResponse(prefix) {
            throw failure
        }
        let lowercased = prefix.lowercased()
        guard lowercased.contains("<html") || lowercased.contains("<!doctype html") else { return }
        if lowercased.contains("无权访问该资源") {
            throw SchoolServiceFailure.accessDenied
        }
        if lowercased.contains("统一身份认证") || lowercased.contains("cas/login")
            || lowercased.contains("login-page-flowkey")
        {
            throw SchoolServiceFailure.sessionExpired
        }
        throw ScoreServiceError.invalidResponse
    }

    static func decodePage(_ data: Data, pageOffset: Int = 0) throws -> Page {
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            throw ScoreServiceError.invalidResponse.caused(by: error)
        }
        let table = envelope.datas.cxzdxsdsycjlb
        if let code = envelope.code, code != "0" {
            throw ScoreServiceError.queryFailed(table.extParams?.msg ?? "实验分项成绩查询失败。")
        }
        if let extCode = table.extParams?.code, extCode != 1 {
            throw ScoreServiceError.queryFailed(table.extParams?.msg ?? "实验分项成绩查询失败。")
        }
        var items: [ScoreLabItem] = []
        items.reserveCapacity(table.rows.count)
        for (index, row) in table.rows.enumerated() {
            try Task.checkCancellation()
            let term = trimmed(row.term)
            let courseNumber = trimmed(row.courseNumber)
            let courseName = trimmed(row.courseName)
            let projectName = trimmed(row.projectName)
            guard !projectName.isEmpty, !courseName.isEmpty || !courseNumber.isEmpty else {
                throw ScoreServiceError.invalidResponse
            }
            let identifier = trimmed(row.wid)
            let fallbackID = "\(term)|\(courseNumber)|\(projectName)|\(pageOffset + index)"
            items.append(
                ScoreLabItem(
                    id: identifier.isEmpty ? fallbackID : identifier,
                    term: term,
                    courseNumber: courseNumber,
                    courseName: courseName,
                    projectName: projectName,
                    scoreText: row.scoreText,
                    remark: trimmed(row.remark)
                )
            )
        }
        return Page(totalSize: table.totalSize, items: items)
    }

    static func formatNumericScore(_ value: Double) -> String {
        if let exact = Int(exactly: value.rounded()), abs(value - Double(exact)) < 1e-9 {
            return String(exact)
        }
        let formatted = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
        var result = formatted
        while result.contains("."), result.hasSuffix("0") {
            result.removeLast()
        }
        if result.hasSuffix(".") {
            result.removeLast()
        }
        return result
    }

    private static func trimmed(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

struct LabScoreReader {
    private static let warmupPath =
        "/jwapp/sys/funauthapp/api/getAppConfig/sykpk-5516777468571471.do"
    private static let listPath = "/jwapp/sys/sykpk/modules/syfxcjcx/cxzdxsdsycjlb.do"
    private static let pageSize = 200
    private static let maximumPages = 10

    let client: HTTPClient
    let validate: () throws -> Void
    let deadline: ContinuousClock.Instant
    let explicitCookieHeader: String?

    func fetch(baseURL: URL) async throws -> [ScoreLabItem] {
        var warmup = URLRequest(url: try resource(Self.warmupPath, base: baseURL))
        applyCommonHeaders(&warmup)
        _ = try await send(warmup) { data in
            try LabScoreParser.validateWarmup(data)
        }

        var collected: [ScoreLabItem] = []
        for pageNumber in 1...Self.maximumPages {
            var request = URLRequest(url: try resource(Self.listPath, base: baseURL))
            request.httpMethod = "POST"
            applyCommonHeaders(&request)
            request.setValue(
                "application/json, text/javascript, */*; q=0.01", forHTTPHeaderField: "Accept")
            request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
            request.setValue(
                "application/x-www-form-urlencoded; charset=utf-8",
                forHTTPHeaderField: "Content-Type"
            )
            request.httpBody = HTTPFormEncoding.body([
                ("pageSize", String(Self.pageSize)),
                ("pageNumber", String(pageNumber)),
            ])
            let offset = collected.count
            let page = try await send(request) { data in
                try await LabScoreParser.parsePage(data, pageOffset: offset)
            }
            collected.append(contentsOf: page.items)
            let expectedTotal = page.totalSize ?? collected.count
            if page.items.isEmpty || collected.count >= expectedTotal {
                break
            }
        }
        return collected
    }

    private func applyCommonHeaders(_ request: inout URLRequest) {
        if let explicitCookieHeader, !explicitCookieHeader.isEmpty {
            request.setValue(explicitCookieHeader, forHTTPHeaderField: "Cookie")
        }
    }

    private func send<Value: Sendable>(
        _ original: URLRequest,
        decode: (Data) async throws -> Value
    ) async throws -> Value {
        try validate()
        var request = original
        let remaining = ContinuousClock.now.duration(to: deadline).components
        let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        guard seconds > 0 else { throw URLError(.timedOut) }
        request.timeoutInterval = min(25, seconds)
        let response: HTTPResponse
        do {
            response = try await client.send(request)
        } catch let HTTPClientError.unacceptableStatus(code, _) where code == 403 || code >= 500 {
            throw NativeSchoolAuthenticationError.serviceUnavailable(code)
        }
        try validate()
        let value = try await response.validated { data, http in
            guard http.url == request.url else { throw SchoolServiceFailure.sessionExpired }
            return try await decode(data)
        }
        try validate()
        return value
    }

    private func resource(_ path: String, base: URL) throws -> URL {
        let url: URL?
        if base.host == "webvpn.bit.edu.cn", path.hasPrefix("/jwapp/") {
            url = URL(string: base.absoluteString + path)
        } else {
            url = URL(string: path, relativeTo: base)?.absoluteURL
        }
        let expectedPrefix = base.host == "webvpn.bit.edu.cn" ? base.path + "/jwapp/" : "/jwapp/"
        guard let url, AppURL.isSameOrigin(url, as: base), url.scheme == "https",
            url.user == nil, url.password == nil, url.path.hasPrefix(expectedPrefix)
        else {
            throw ScoreServiceError.invalidResponse
        }
        return url
    }
}

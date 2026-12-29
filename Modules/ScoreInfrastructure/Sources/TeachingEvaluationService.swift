import ClientCore
import Foundation
import ScoreDomain
import TransportCore

/// 评教系统（pj.bit.edu.cn/pjxt2.0）列表与问卷表单解析。
nonisolated enum TeachingEvaluationParser {
    struct Option: Equatable, Sendable {
        let value: String
        let requiresRemark: Bool
        let remarkName: String?
    }

    struct Question: Equatable, Sendable {
        let index: Int
        let wjid: String
        let stlx: String
        let wjstid: String
        let options: [Option]
    }

    struct Questionnaire: Equatable, Sendable {
        let baseFields: [(String, String)]
        let questions: [Question]

        static func == (lhs: Questionnaire, rhs: Questionnaire) -> Bool {
            lhs.questions == rhs.questions
                && lhs.baseFields.count == rhs.baseFields.count
                && zip(lhs.baseFields, rhs.baseFields).allSatisfy {
                    $0.0 == $1.0 && $0.1 == $1.1
                }
        }
    }

    private struct SubmissionEntry: Encodable {
        let wjid: String
        let stlx: String
        let wjstid: String
        let bzsm: String
        let pjnr: String
    }

    static func parsePendingList(_ html: String) -> [TeachingEvaluationItem] {
        let rows = captures(rowExpression, in: html)
        var items: [TeachingEvaluationItem] = []
        var seen: Set<String> = []
        for row in rows {
            guard let argsText = firstCapture(evaluateCallExpression, in: row) else { continue }
            let args = parseQuotedArguments(argsText)
            guard args.count >= 16 else { continue }
            let rawCells = captures(cellExpression, in: row).map(cleanText)
            let term = rawCells.count > 1 ? rawCells[1] : ""
            let status = rawCells.count > 5 ? rawCells[5] : ""
            if status == "已评" || status == "未结课" { continue }
            let item = TeachingEvaluationItem(
                term: term,
                courseCode: args[13],
                courseName: args[14],
                teacherName: args[12],
                status: status.isEmpty ? "未评" : status,
                kcdldm: args[0],
                yxdm: args[1],
                zydm: args[2],
                njdm: args[3],
                jsdm: args[4],
                jszgh: args[5],
                rwh: args[6],
                zc: args[7],
                xqj: args[8],
                jc: args[9],
                skrq: args[10],
                kclbdm: args[11],
                wjid: args[15]
            )
            guard !item.courseName.isEmpty || !item.teacherName.isEmpty else { continue }
            if seen.insert(item.id).inserted {
                items.append(item)
            }
        }
        return items
    }

    static func parseQuestionnaire(_ html: String) throws -> Questionnaire {
        let tags = matches(inputTagExpression, in: html)
        var baseFields: [(String, String)] = []
        var wjidByIndex: [Int: String] = [:]
        var stlxByIndex: [Int: String] = [:]
        var wjstidByIndex: [Int: String] = [:]
        var optionsByIndex: [Int: [Option]] = [:]

        for tag in tags {
            let type = attribute("type", in: tag)?.lowercased() ?? "text"
            let name = attribute("name", in: tag) ?? ""
            let id = attribute("id", in: tag) ?? ""
            let value = SchoolLoginHTMLParser.decodeHTML(attribute("value", in: tag) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if type == "hidden" {
                if let index = suffixIndex(id, prefix: "wjid_") {
                    wjidByIndex[index] = value
                } else if let index = suffixIndex(id, prefix: "stlx_") {
                    stlxByIndex[index] = value
                } else if let index = suffixIndex(id, prefix: "wjstid_") {
                    wjstidByIndex[index] = value
                } else if !name.isEmpty, !["wjid", "stlx", "wjstid"].contains(name) {
                    baseFields.append((name, value))
                }
            } else if type == "radio" || type == "checkbox",
                let index = suffixIndex(name, prefix: "pjnr_"), !value.isEmpty
            {
                let onclick = SchoolLoginHTMLParser.decodeHTML(attribute("onclick", in: tag) ?? "")
                let remark = parseRemarkRequirement(from: onclick)
                optionsByIndex[index, default: []].append(
                    Option(value: value, requiresRemark: remark.required, remarkName: remark.name))
            }
        }

        let indices = stlxByIndex.keys.sorted()
        guard !indices.isEmpty else { throw ScoreServiceError.invalidResponse }
        let questions = indices.compactMap { index -> Question? in
            guard let wjid = wjidByIndex[index],
                let stlx = stlxByIndex[index],
                let wjstid = wjstidByIndex[index]
            else { return nil }
            return Question(
                index: index, wjid: wjid, stlx: stlx, wjstid: wjstid,
                options: optionsByIndex[index] ?? [])
        }
        guard !questions.isEmpty else { throw ScoreServiceError.invalidResponse }
        return Questionnaire(baseFields: baseFields, questions: questions)
    }

    static func submissionFields(
        for questionnaire: Questionnaire,
        stars: Int,
        comment: String
    ) throws -> [(String, String)] {
        let clampedStars = min(max(stars, 1), 5)
        let trimmedComment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedComment =
            trimmedComment.isEmpty ? TeachingEvaluationDraft.defaultComment : trimmedComment

        var entries: [SubmissionEntry] = []
        var answerFields: [(String, String)] = []
        for question in questionnaire.questions {
            answerFields.append(("wjid", question.wjid))
            answerFields.append(("stlx", question.stlx))
            answerFields.append(("wjstid", question.wjstid))

            if question.stlx == "01" || question.stlx == "1" {
                answerFields.append(("pjnr_\(question.index)", resolvedComment))
                entries.append(
                    SubmissionEntry(
                        wjid: question.wjid, stlx: question.stlx, wjstid: question.wjstid,
                        bzsm: "undefined", pjnr: resolvedComment))
            } else if question.stlx == "04" {
                answerFields.append(("tknr_\(question.index)", resolvedComment))
                entries.append(
                    SubmissionEntry(
                        wjid: question.wjid, stlx: question.stlx, wjstid: question.wjstid,
                        bzsm: "undefined", pjnr: resolvedComment))
            } else {
                guard !question.options.isEmpty else { throw ScoreServiceError.invalidResponse }
                let optionIndex = min(max(5 - clampedStars, 0), question.options.count - 1)
                let chosen = question.options[optionIndex]
                answerFields.append(("pjnr_\(question.index)", chosen.value))
                let bzsm: String
                if chosen.requiresRemark {
                    let remarkName = chosen.remarkName ?? "bzsm_\(question.index)"
                    answerFields.append((remarkName, resolvedComment))
                    bzsm = resolvedComment
                } else {
                    bzsm = "undefined"
                }
                entries.append(
                    SubmissionEntry(
                        wjid: question.wjid, stlx: question.stlx, wjstid: question.wjstid,
                        bzsm: bzsm, pjnr: chosen.value))
            }
        }

        let wjListData = try JSONEncoder().encode(entries)
        guard let wjList = String(data: wjListData, encoding: .utf8) else {
            throw ScoreServiceError.invalidResponse
        }

        let overrides: [String: String] = [
            "sftj": "1",
            "sfnm": "1",
            "xhgs": String(clampedStars * 20),
            "wjList": wjList,
        ]
        var fields: [(String, String)] = []
        var emittedKeys: Set<String> = []
        for (name, value) in questionnaire.baseFields {
            if let replacement = overrides[name] {
                if emittedKeys.insert(name).inserted {
                    fields.append((name, replacement))
                }
            } else {
                fields.append((name, value))
            }
        }
        for (key, value) in overrides where emittedKeys.insert(key).inserted {
            fields.append((key, value))
        }
        fields.append(contentsOf: answerFields)
        fields.append(("pjjy", resolvedComment))
        return fields
    }

    private static let rowExpression = try? NSRegularExpression(
        pattern: #"<tr\b[^>]*>([\s\S]*?)</tr\s*>"#, options: .caseInsensitive)
    private static let cellExpression = try? NSRegularExpression(
        pattern: #"<t[dh]\b[^>]*>([\s\S]*?)</t[dh]\s*>"#, options: .caseInsensitive)
    private static let evaluateCallExpression = try? NSRegularExpression(
        pattern: #"evaluateCourseInfo\s*\(([^)]*)\)"#, options: .caseInsensitive)
    private static let quotedArgumentExpression = try? NSRegularExpression(
        pattern: #"'((?:\\.|[^'\\])*)'"#)
    private static let inputTagExpression = try? NSRegularExpression(
        pattern: #"<input\b[^>]*>"#, options: .caseInsensitive)
    private static let tagExpression = try? NSRegularExpression(pattern: #"<[^>]+>"#)
    private static let whitespaceExpression = try? NSRegularExpression(pattern: #"\s+"#)

    private static func matches(_ expression: NSRegularExpression?, in text: String) -> [String] {
        guard let expression else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap
        {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }

    private static func captures(_ expression: NSRegularExpression?, in text: String) -> [String] {
        guard let expression else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap
        {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    private static func firstCapture(_ expression: NSRegularExpression?, in text: String) -> String?
    {
        guard let expression,
            let match = expression.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
            let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    private static func parseQuotedArguments(_ text: String) -> [String] {
        captures(quotedArgumentExpression, in: SchoolLoginHTMLParser.decodeHTML(text)).map {
            $0.replacingOccurrences(of: "\\'", with: "'")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func parseRemarkRequirement(
        from onclick: String
    ) -> (required: Bool, name: String?) {
        guard onclick.contains("aa(") else { return (false, nil) }
        let args = parseQuotedArguments(onclick)
        guard !args.isEmpty else { return (false, nil) }
        let required = args[0] == "1"
        let name = args.count > 2 ? args[2] : nil
        return (required, name)
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = #"\b"# + NSRegularExpression.escapedPattern(for: name)
            + #"\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
            let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag))
        else { return nil }
        for group in 1...3 {
            if let range = Range(match.range(at: group), in: tag) {
                return String(tag[range])
            }
        }
        return nil
    }

    private static func suffixIndex(_ text: String, prefix: String) -> Int? {
        guard text.hasPrefix(prefix) else { return nil }
        return Int(text.dropFirst(prefix.count))
    }

    private static func cleanText(_ html: String) -> String {
        let withoutTags =
            tagExpression?.stringByReplacingMatches(
                in: html, range: NSRange(html.startIndex..., in: html), withTemplate: "") ?? html
        let decoded = SchoolLoginHTMLParser.decodeHTML(withoutTags)
        let normalized =
            whitespaceExpression?.stringByReplacingMatches(
                in: decoded, range: NSRange(decoded.startIndex..., in: decoded), withTemplate: " ")
            ?? decoded
        return normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 教务评教原生请求客户端；支持校内直连与 WebVPN 会话。
struct TeachingEvaluationClient {
    let client: HTTPClient
    let validate: () throws -> Void
    let timeoutSeconds: TimeInterval = 25

    func fetchPendingEvaluations(session: SchoolAuthenticatedSession) async throws
        -> [TeachingEvaluationItem]
    {
        let url = try resource(
            "/pjxt2.0/stpj/queryListStpj.do?currentPage=1&showCount=500", base: session.baseURL)
        var request = makeFormRequest(url: url, baseURL: session.baseURL)
        request.httpBody = HTTPFormEncoding.body([
            ("orderBy", "order by zb.xn||xq,zb.kcmc"),
            ("orderby_zt", ""),
            ("gbPath", "stpj/queryListStpj.do"),
            ("ztTab", ""),
        ])
        let html = try await sendHTML(request)
        return TeachingEvaluationParser.parsePendingList(html)
    }

    func submitEvaluation(
        _ item: TeachingEvaluationItem,
        stars: Int,
        comment: String,
        session: SchoolAuthenticatedSession
    ) async throws {
        let detailURL = try resource("/pjxt2.0/stpj/evaluateCourseInfo.do", base: session.baseURL)
        var detailRequest = makeFormRequest(url: detailURL, baseURL: session.baseURL)
        detailRequest.httpBody = HTTPFormEncoding.body([
            ("kcdldm", item.kcdldm),
            ("yxdm", item.yxdm),
            ("zydm", item.zydm),
            ("njdm", item.njdm),
            ("jsdm", item.jsdm),
            ("jszgh", item.jszgh),
            ("rwh", item.rwh),
            ("zc", item.zc),
            ("xqj", item.xqj),
            ("jc", item.jc),
            ("skrq", item.skrq),
            ("kclbdm", item.kclbdm),
            ("jsxm", item.teacherName),
            ("kcdm", item.courseCode),
            ("kcmc", item.courseName),
            ("wjid", item.wjid),
        ])
        let questionnaireHTML = try await sendHTML(detailRequest)
        let questionnaire = try TeachingEvaluationParser.parseQuestionnaire(questionnaireHTML)
        let submissionFields = try TeachingEvaluationParser.submissionFields(
            for: questionnaire, stars: stars, comment: comment)

        let saveURL = try resource("/pjxt2.0/stpj/saveEvaluateInfo.do", base: session.baseURL)
        var saveRequest = makeFormRequest(url: saveURL, baseURL: session.baseURL)
        saveRequest.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        saveRequest.httpBody = HTTPFormEncoding.body(submissionFields)
        _ = try await sendHTML(saveRequest)
    }

    private func makeFormRequest(url: URL, baseURL: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeoutSeconds
        request.setValue(
            "application/x-www-form-urlencoded; charset=UTF-8",
            forHTTPHeaderField: "Content-Type")
        request.setValue(baseURL.absoluteString, forHTTPHeaderField: "Referer")
        if let host = url.host {
            request.setValue("https://" + host, forHTTPHeaderField: "Origin")
        }
        return request
    }

    private func sendHTML(_ request: URLRequest) async throws -> String {
        try validate()
        let response: HTTPResponse
        do {
            response = try await client.send(request)
        } catch let HTTPClientError.unacceptableStatus(code, _) where code == 403 || code >= 500 {
            throw NativeSchoolAuthenticationError.serviceUnavailable(code)
        }
        try validate()
        let html = try await response.validated { data, http in
            if let finalURL = http.url,
                finalURL.path.contains("login_toLogin") || finalURL.host == "sso.bit.edu.cn"
            {
                throw SchoolServiceFailure.sessionExpired
            }
            guard let text = String(data: data, encoding: .utf8) else {
                throw ScoreServiceError.invalidResponse
            }
            if let failure = SchoolServiceFailure.schoolResponse(text) { throw failure }
            return text
        }
        try validate()
        return html
    }

    private func resource(_ path: String, base: URL) throws -> URL {
        let url: URL?
        if base.host == "webvpn.bit.edu.cn", path.hasPrefix("/pjxt2.0/") {
            url = URL(string: base.absoluteString + path)
        } else {
            url = URL(string: path, relativeTo: base)?.absoluteURL
        }
        let expectedPrefix =
            base.host == "webvpn.bit.edu.cn" ? base.path + "/pjxt2.0/" : "/pjxt2.0/"
        guard let url, AppURL.isSameOrigin(url, as: base), url.scheme == "https", url.user == nil,
            url.password == nil, url.path.hasPrefix(expectedPrefix)
        else {
            throw ScoreServiceError.invalidResponse
        }
        return url
    }
}

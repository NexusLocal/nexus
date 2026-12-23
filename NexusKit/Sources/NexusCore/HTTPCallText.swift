import Foundation

// The texts of an opened HTTP call. The app, the web page, nexus dumps and read_dumps show the same
// texts. The script of the web page has the same rules. The sections, the hidden value and the size
// come from LinkRequestText, because a request through a public link shows the same parts.
public enum HTTPCallText {
    public static let requestHeadersTitle = LinkRequestText.requestHeadersTitle
    public static let dataTitle = LinkRequestText.dataTitle
    public static let answerTitle = LinkRequestText.answerTitle
    public static let answerDataTitle = "Answer data"
    public static let reasonKey = "Reason"

    public static let copyAddressHelp = "Copy the address of this call"
    public static let copyDataHelp = "Copy the data of this call"
    public static let copyAnswerHelp = "Copy the data of this answer"

    public static let streamedAnswer = "Nexus does not read a streamed answer, because your application would then lose its text. The time is the time until the answer began."
    public static let notAwaited = "The site did not wait for the answer. So Nexus has no status and no time of this call."
    public static let noDetail = "Nexus has no headers and no data of this call."
    public static let noData = "This call has no data."
    public static let noAnswerData = "This answer has no data."
    public static let shortenedAddress = "Nexus shortened the address, because it is very large."

    // A line of the section "Answer", for example "Status" with "422 Unprocessable Content".
    public struct Line: Sendable, Equatable {
        public let key: String
        public let value: String

        public init(key: String, value: String) {
            self.key = key
            self.value = value
        }
    }

    // The lines of the section "Answer". A failed connection shows its reason there. Without the
    // detail of the call only the status shows.
    public static func answerLines(status: HTTPCallStatus, data: HTTPCallData?, locale: Locale = .current) -> [Line] {
        var lines: [Line] = []

        if let text = status.text, !text.isEmpty {
            let reason = data?.reason ?? ""
            lines.append(Line(key: LinkRequestText.statusKey, value: reason.isEmpty ? text : "\(text) \(reason)"))
        }

        if let error = data?.error, !error.isEmpty {
            lines.append(Line(key: reasonKey, value: error))
        }

        if let type = data?.type, !type.isEmpty {
            lines.append(Line(key: LinkRequestText.typeKey, value: type))
        }

        if let bytes = data?.bytes {
            lines.append(Line(key: LinkRequestText.sizeKey, value: LinkRequestText.size(bytes, locale: locale)))
        }

        return lines
    }

    // Only a call with an answer has the section "Answer data".
    public static func showsAnswerData(status: HTTPCallStatus) -> Bool {
        status != .noAnswer && status != .notAwaited
    }

    // The note under the data of the call, or nil when the data shows in full.
    public static func dataNote(_ data: HTTPCallData, locale: Locale = .current) -> String? {
        note(body: data.requestBody, bytes: data.requestBytes, cut: data.requestCut, without: noData, locale: locale)
    }

    // The note under the data of the answer, or nil when it shows in full.
    public static func answerNote(_ data: HTTPCallData, locale: Locale = .current) -> String? {
        data.streamed ? streamedAnswer : note(body: data.body, bytes: data.bytes, cut: data.cut, without: noAnswerData, locale: locale)
    }

    // PHP leaves out a body that is not text and the body of a form with files. Its size stays.
    private static func note(body: String?, bytes: Int?, cut: Bool, without: String, locale: Locale) -> String? {
        if let body, !body.isEmpty {
            return cut ? LinkRequestText.cutBody : nil
        }

        guard let bytes, bytes > 0 else {
            return without
        }

        return "Nexus did not keep this body of \(LinkRequestText.size(bytes, locale: locale)), because it is not plain text."
    }
}

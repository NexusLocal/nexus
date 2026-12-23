import Foundation
import NexusCore
import Testing

struct HTTPCallTextTests {
    private static let english = Locale(identifier: "en_US")

    private func lines(_ detail: String?, _ data: HTTPCallData?) -> [HTTPCallText.Line] {
        HTTPCallText.answerLines(status: HTTPCallStatus(detail), data: data, locale: Self.english)
    }

    @Test func theAnswerShowsItsStatusWithTheReasonItsTypeAndItsSize() {
        let data = HTTPCallData(reason: "Unprocessable Content", type: "application/json", bytes: 71)

        #expect(lines("422", data) == [
            HTTPCallText.Line(key: "Status", value: "422 Unprocessable Content"),
            HTTPCallText.Line(key: "Type", value: "application/json"),
            HTTPCallText.Line(key: "Size", value: "71 bytes"),
        ])
        #expect(lines("204", HTTPCallData()) == [HTTPCallText.Line(key: "Status", value: "204")])
    }

    @Test func aFailedConnectionShowsItsReasonAndNoAnswerData() {
        let data = HTTPCallData(error: "cURL error 6: Could not resolve host: payments.example")

        #expect(lines("no answer", data) == [
            HTTPCallText.Line(key: "Status", value: "no answer"),
            HTTPCallText.Line(key: "Reason", value: "cURL error 6: Could not resolve host: payments.example"),
        ])
        #expect(!HTTPCallText.hasAnswer(status: .noAnswer))
        #expect(!HTTPCallText.hasAnswer(status: .notAwaited))
        #expect(HTTPCallText.hasAnswer(status: .answer(500)))
    }

    @Test func aRedirectedCallShowsTheAddressOfItsAnswer() {
        #expect(lines("200", HTTPCallData(reason: "OK", finalAddress: "https://api.example/login")) == [
            HTTPCallText.Line(key: "Status", value: "200 OK"),
            HTTPCallText.Line(key: "Address", value: "https://api.example/login"),
        ])
    }

    @Test func theHintSaysWhyAPartOfTheCallIsMissing() {
        let noReason = "This call did not get a complete answer. Nexus does not know the reason."

        #expect(HTTPCallText.hint(status: .answer(200), data: HTTPCallData()) == nil)
        #expect(HTTPCallText.hint(status: .answer(200), data: nil) == HTTPCallText.noDetail)
        #expect(HTTPCallText.hint(status: .answer(200), data: HTTPCallData(streamed: true)) == HTTPCallText.streamedAnswer)
        #expect(HTTPCallText.hint(status: .notAwaited, data: HTTPCallData()) == HTTPCallText.notAwaited)
        #expect(HTTPCallText.hint(status: .noAnswer, data: HTTPCallData(error: "Could not resolve host")) == "Could not resolve host")
        #expect(HTTPCallText.hint(status: .noAnswer, data: HTTPCallData(error: "")) == noReason)
        #expect(HTTPCallText.hint(status: .noAnswer, data: HTTPCallData(finalAddress: "https://api.example/loop")) == "\(noReason) The last address: https://api.example/loop")
    }

    @Test func aCallHasDataWhenItHasATextOrASize() {
        #expect(HTTPCallText.hasData(HTTPCallData(requestBody: "a=1")))
        #expect(HTTPCallText.hasData(HTTPCallData(requestBytes: 12)))
        #expect(!HTTPCallText.hasData(HTTPCallData(requestBody: "", requestBytes: 0)))
        #expect(!HTTPCallText.hasData(HTTPCallData()))
    }

    @Test func withoutTheDataOnlyTheStatusShows() {
        #expect(lines("200", nil) == [HTTPCallText.Line(key: "Status", value: "200")])
        #expect(lines(nil, nil).isEmpty)
    }

    @Test func aBodyThatIsNotCompleteHasANote() {
        let complete = HTTPCallData(requestBody: "{}", requestBytes: 2, bytes: 2, body: "{}")
        let cut = HTTPCallData(requestBody: "{", requestCut: true, body: "{", cut: true)
        let picture = HTTPCallData(requestType: "multipart/form-data", requestBytes: 12_000, type: "image/png", bytes: 3_400_000)

        #expect(HTTPCallText.dataNote(complete) == nil)
        #expect(HTTPCallText.answerNote(complete) == nil)
        #expect(HTTPCallText.dataNote(cut) == "Nexus keeps only the first 64 KB of this body.")
        #expect(HTTPCallText.answerNote(cut) == "Nexus keeps only the first 64 KB of this body.")
        #expect(HTTPCallText.dataNote(picture, locale: Self.english) == "Nexus did not keep this body of 12 KB, because it is not plain text.")
        #expect(HTTPCallText.answerNote(picture, locale: Self.english) == "Nexus did not keep this body of 3.4 MB, because it is not plain text.")
        #expect(HTTPCallText.dataNote(HTTPCallData()) == "This call has no data.")
        #expect(HTTPCallText.answerNote(HTTPCallData(bytes: 0, body: "")) == "This answer has no data.")
    }

    @Test func aStreamedAnswerSaysWhyItsDataIsMissing() {
        #expect(HTTPCallText.answerNote(HTTPCallData(streamed: true)) == "Nexus does not read a streamed answer, because your application would then lose its text. The time is the time until the answer began.")
    }
}

import Foundation
import NexusCore
import Testing

struct HTTPCallDataTests {
    private static let payment = #"""
    {"requestHeaders":[["Accept","application/json"],["Authorization",null]],
     "requestBody":"{\"amount\":\"0.00\"}","requestType":"application/json","requestBytes":17,"requestCut":false,
     "reason":"Unprocessable Content","type":"application/json","bytes":71,"body":"{\"error\":\"...\"}","cut":true,
     "streamed":false,"error":null}
    """#

    private func decode(_ json: String) throws -> HTTPCallData {
        try JSONDecoder().decode(HTTPCallData.self, from: Data(json.utf8))
    }

    private func call(kind: CaughtDump.Kind = .http, tree: String?) -> CaughtDump {
        CaughtDump(requestID: "a1", seq: 1, time: Date(timeIntervalSince1970: 0), kind: kind, label: "POST", text: "https://payments.example/v2/payments", treeJSON: tree, detail: "422")
    }

    @Test func theDataOfACallHasEachKeyOfTheFormat() throws {
        let data = try decode(Self.payment)

        #expect(data == HTTPCallData(
            requestHeaders: [HTTPCallData.Header(name: "Accept", value: "application/json"), HTTPCallData.Header(name: "Authorization", value: nil)],
            requestBody: #"{"amount":"0.00"}"#,
            requestType: "application/json",
            requestBytes: 17,
            requestCut: false,
            reason: "Unprocessable Content",
            type: "application/json",
            bytes: 71,
            body: #"{"error":"..."}"#,
            cut: true,
            streamed: false,
            error: nil
        ))
    }

    @Test func aHeaderWithoutAValueIsHidden() throws {
        let headers = try decode(Self.payment).requestHeaders

        #expect(headers.map(\.isHidden) == [false, true])
        #expect(headers.map(\.shownValue) == ["application/json", "Hidden by Nexus"])
    }

    @Test func eachKeyIsOptionalAndAnUnknownKeyIsIgnored() throws {
        #expect(try decode("{}") == HTTPCallData())
        #expect(try decode(#"{"streamed":true,"protocol":"2.0"}"#) == HTTPCallData(streamed: true))
    }

    @Test func aValueOfAnotherTypeDoesNotHideTheRestOfTheCall() throws {
        let data = try decode(#"{"requestHeaders":{"Accept":"*/*"},"bytes":"many","cut":1,"body":"Not found"}"#)

        #expect(data == HTTPCallData(body: "Not found"))
    }

    @Test func theDataSurvivesARoundTripWithItsHiddenHeader() throws {
        let data = try decode(Self.payment)

        let json = String(decoding: try JSONEncoder().encode(data), as: UTF8.self)

        #expect(try decode(json) == data)
        #expect(json.contains(#"["Authorization",null]"#))
        #expect(!json.contains(#""error""#))
    }

    @Test func aCallDecodesTheDataFromItsTree() {
        #expect(call(tree: Self.payment).decodedCall()?.reason == "Unprocessable Content")
        #expect(call(tree: Self.payment).decodedTree() == nil)
    }

    @Test(arguments: [nil, "", #"{"requestHeaders":[["Accept""#, "[]", "null", "12"])
    func aCallWithoutADataOrWithABrokenTextHasNoData(tree: String?) {
        #expect(call(tree: tree).decodedCall() == nil)
    }

    @Test func anotherKindOfEntryHasNoCallData() {
        #expect(call(kind: .log, tree: "{}").decodedCall() == nil)
    }
}

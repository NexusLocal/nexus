import Foundation

// The headers and the bodies of an HTTP call. PHP sends them as JSON text in the tree of the entry
// (section 7 of docs/plan-http-calls.md). PHP hides the secrets before it sends them.
//
// Each key is optional and an unknown key is ignored. A key with a value of another type counts as
// left out. So one wrong value does not hide the rest of the call. The script of the web page reads
// the text with the same rules.
public struct HTTPCallData: Codable, Sendable, Equatable {
    // A header is a pair of texts on the wire. A value of null means that PHP hid it.
    public struct Header: Codable, Sendable, Equatable {
        public let name: String
        public let value: String?

        public init(name: String, value: String?) {
            self.name = name
            self.value = value
        }

        public init(from decoder: any Decoder) throws {
            var pair = try decoder.unkeyedContainer()
            name = try pair.decode(String.self)
            value = try pair.decodeIfPresent(String.self)
        }

        public func encode(to encoder: any Encoder) throws {
            var pair = encoder.unkeyedContainer()
            try pair.encode(name)
            try pair.encode(value)
        }

        public var isHidden: Bool {
            value == nil
        }

        // The value, or "Hidden by Nexus" for a hidden header.
        public var shownValue: String {
            value ?? LinkRequestText.hiddenValue
        }
    }

    public var requestHeaders: [Header]
    // A body holds at most 65,536 bytes of text. requestCut and cut say that the real body was
    // longer. A body that is not text has no text here but keeps its type and its size.
    public var requestBody: String?
    public var requestType: String?
    public var requestBytes: Int?
    public var requestCut: Bool
    // The reason of the status, for example "Unprocessable Content".
    public var reason: String?
    public var type: String?
    public var bytes: Int?
    public var body: String?
    public var cut: Bool
    // Nexus did not read the answer, because a read would take its text away from the application.
    public var streamed: Bool
    // Why the connection failed.
    public var error: String?
    // The address of the last request after a redirect. The entry has the address of the first.
    public var finalAddress: String?

    public init(requestHeaders: [Header] = [], requestBody: String? = nil, requestType: String? = nil, requestBytes: Int? = nil, requestCut: Bool = false, reason: String? = nil, type: String? = nil, bytes: Int? = nil, body: String? = nil, cut: Bool = false, streamed: Bool = false, error: String? = nil, finalAddress: String? = nil) {
        self.requestHeaders = requestHeaders
        self.requestBody = requestBody
        self.requestType = requestType
        self.requestBytes = requestBytes
        self.requestCut = requestCut
        self.reason = reason
        self.type = type
        self.bytes = bytes
        self.body = body
        self.cut = cut
        self.streamed = streamed
        self.error = error
        self.finalAddress = finalAddress
    }

    enum CodingKeys: String, CodingKey {
        case requestHeaders
        case requestBody
        case requestType
        case requestBytes
        case requestCut
        case reason
        case type
        case bytes
        case body
        case cut
        case streamed
        case error
        case finalAddress
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        func value<Value: Decodable>(_ key: CodingKeys) -> Value? {
            try? container.decodeIfPresent(Value.self, forKey: key)
        }

        requestHeaders = value(.requestHeaders) ?? []
        requestBody = value(.requestBody)
        requestType = value(.requestType)
        requestBytes = value(.requestBytes)
        requestCut = value(.requestCut) ?? false
        reason = value(.reason)
        type = value(.type)
        bytes = value(.bytes)
        body = value(.body)
        cut = value(.cut) ?? false
        streamed = value(.streamed) ?? false
        error = value(.error)
        finalAddress = value(.finalAddress)
    }

    // A key without a value is left out, as PHP does it.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        if !requestHeaders.isEmpty {
            try container.encode(requestHeaders, forKey: .requestHeaders)
        }

        try container.encodeIfPresent(requestBody, forKey: .requestBody)
        try container.encodeIfPresent(requestType, forKey: .requestType)
        try container.encodeIfPresent(requestBytes, forKey: .requestBytes)
        try container.encode(requestCut, forKey: .requestCut)
        try container.encodeIfPresent(reason, forKey: .reason)
        try container.encodeIfPresent(type, forKey: .type)
        try container.encodeIfPresent(bytes, forKey: .bytes)
        try container.encodeIfPresent(body, forKey: .body)
        try container.encode(cut, forKey: .cut)
        try container.encode(streamed, forKey: .streamed)
        try container.encodeIfPresent(error, forKey: .error)
        try container.encodeIfPresent(finalAddress, forKey: .finalAddress)
    }
}

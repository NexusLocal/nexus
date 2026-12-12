import Foundation
import NexusCore
import Testing
@testable import NexusDumps

struct DumpRouteTests {
    private static let line = #"{"v":1,"type":"entries","request":{"id":"a1b2c3d4e5f6","kind":"http","method":"GET","url":"https://shop.test/orders/7","host":"shop.test","root":"/Users/tim/Sites/shop/public","started":1763040728.1,"pid":4242},"entries":[{"seq":1,"time":1763040728.12,"kind":"log","label":"error","text":"Order 7 has no invoice.","detail":"stack","route":"orders.show","truncated":false},{"seq":2,"time":1763040728.13,"kind":"log","label":"info","text":"Done.","truncated":false}]}"#

    @Test func aLogLineKeepsTheRouteOfItsRequestAlsoAfterASave() throws {
        guard case .entries(_, let entries) = try DumpLine.decode(Data(Self.line.utf8)) else {
            Issue.record("not an entries event")
            return
        }

        let saved = try JSONDecoder().decode(CaughtDump.self, from: try JSONEncoder().encode(entries[0]))

        #expect(entries.map(\.route) == ["orders.show", nil])
        #expect(saved.route == "orders.show")
        #expect(saved == entries[0])
    }
}

import NexusTestSupport
import Testing

struct TestPortsTests {
    @Test func noPortComesTwoTimesAlsoWhenTestsAskAtTheSameTime() async {
        let ports = await withTaskGroup(of: Int.self) { tasks in
            for _ in 0..<200 {
                tasks.addTask { TestPorts.free(in: 45_001...46_000) }
            }

            return await tasks.reduce(into: [Int]()) { $0.append($1) }
        }

        #expect(Set(ports).count == 200)
        #expect(ports.allSatisfy { (45_001...46_000).contains($0) })
    }

    @Test func aClaimedPortIsNotGivenAgain() {
        #expect(TestPorts.claim(44_999))
        #expect(!TestPorts.claim(44_999))
    }
}

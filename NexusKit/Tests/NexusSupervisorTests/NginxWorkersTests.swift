import Darwin
import Foundation
import Testing
@testable import NexusSupervisor

struct NginxWorkersTests {
    @Test func onlyAWorkerThatDoesNotStopAcceptsConnections() {
        #expect(NginxWorkers.accepts(title: "nginx: worker process"))
        #expect(!NginxWorkers.accepts(title: "nginx: worker process is shutting down"))
        #expect(!NginxWorkers.accepts(title: "nginx: master process /runtimes/nginx/1.30/sbin/nginx -p /config"))
        #expect(!NginxWorkers.accepts(title: "nginx: cache manager process"))
        #expect(!NginxWorkers.accepts(title: "/bin/sleep"))
    }

    @Test func theChildrenOfAProcessHoldEachProgramThatItStarted() throws {
        let started = try (1...2).map { _ in
            let process = Process()
            process.executableURL = URL(filePath: "/bin/sleep")
            process.arguments = ["30"]
            try process.run()
            return process
        }
        defer { started.forEach { $0.terminate() } }

        let children = NginxWorkers.children(of: getpid())

        #expect(Set(started.map(\.processIdentifier)).isSubset(of: children))
        #expect(!children.contains(getpid()))
        #expect(NginxWorkers.accepting(of: getpid()).isDisjoint(with: started.map(\.processIdentifier)))
    }
}

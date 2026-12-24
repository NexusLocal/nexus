import Foundation
import NexusCore
import NexusSQL

// nexus load-dump. nexusd puts it between the reader of a dump and the clients of MySQL or MariaDB. A
// separate program keeps a crash and the memory of a large file out of nexusd. NexusCLI.main runs
// it before the parser, so it is not in nexus --help.
//
//     nexus load-dump --plan <json>
//
// The plan is a SQLLoadPlan, and the report is a SQLLoadReport in the file that the plan names. The
// exit status tells what kind of failure stopped the load: see SQLLoadFailure.
enum LoadDumpRun {
    static let name = "load-dump"
    static let usageError: Int32 = 64

    static func run(_ arguments: [String]) -> Int32 {
        guard arguments.count == 2, arguments[0] == "--plan", let plan = try? JSONDecoder().decode(SQLLoadPlan.self, from: Data(arguments[1].utf8)) else {
            fail("Usage: nexus load-dump --plan <json>")
            return usageError
        }

        do {
            let report = try SQLLoader(plan: plan, descriptor: STDIN_FILENO).load()

            if let file = plan.report {
                try JSONEncoder().encode(report).write(to: URL(filePath: file), options: .atomic)
            }

            return 0
        } catch let failure as SQLLoadFailure {
            fail(failure.text)
            return failure.status
        } catch {
            fail(ErrorText.plain(error))
            return 1
        }
    }

    private static func fail(_ message: String) {
        FileHandle.standardError.write(Data("\(message)\n".utf8))
    }
}

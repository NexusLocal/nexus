import Foundation
import NexusSupervisor

// The program that sent a request to nexusd. activity.log names it, so a line shows if the app,
// the nexus command or another program asked for a change. A request of an agent names the agent
// itself.
public enum RequestSender {
    public static func name(ofProcess pid: Int32) -> String? {
        PortInspector.executablePath(of: pid).map(name(ofExecutable:))
    }

    static func name(ofExecutable path: String) -> String {
        if path.hasSuffix(".app/Contents/MacOS/Nexus") {
            return "app"
        }

        let program = (path as NSString).lastPathComponent

        return program == "nexus" ? "nexus command" : program
    }

    public static func summary(of request: NexusRequest, sender: String?) -> String {
        if case .fromAgent = request {
            return request.activitySummary
        }

        return "\(request.activitySummary)\(sender.map { " (\($0))" } ?? "")"
    }
}

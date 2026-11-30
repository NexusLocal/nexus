import Foundation
import NexusCore
import NexusEngine
import NexusIPC

final class DaemonService: NSObject, NSXPCListenerDelegate, NexusDaemonXPCService, @unchecked Sendable {
    private let engine: NexusEngine
    private let activity: ActivityLog
    private let requirement: String?
    private let watchers: NexusEventWatchers

    init(engine: NexusEngine, activity: ActivityLog) {
        self.engine = engine
        self.activity = activity
        self.requirement = CodeSigning.ownTeamIdentifier().map { "anchor apple generic and certificate leaf[subject.OU] = \"\($0)\"" }
        self.watchers = NexusEventWatchers { await engine.events() }
    }

    // Only programs that are signed by the same team as nexusd may connect, so another app on
    // the Mac cannot start or stop services.
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        if let requirement {
            connection.setCodeSigningRequirement(requirement)
        }

        connection.exportedInterface = NSXPCInterface(with: NexusDaemonXPCService.self)
        connection.exportedObject = self
        watchers.prepare(connection)
        connection.resume()
        return true
    }

    func handle(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        let engine = engine
        let activity = activity
        let sender = NSXPCConnection.current().flatMap { RequestSender.name(ofProcess: $0.processIdentifier) }

        Task {
            let response: NexusResponse

            do {
                let decoded = try NexusMessageCoding.decodeWithoutLoss(NexusRequest.self, from: request)
                response = await engine.handle(decoded)

                if !decoded.onlyReads || response.failed {
                    activity.write("request", "\(RequestSender.summary(of: decoded, sender: sender)): \(response.activitySummary)")
                }
            } catch let unknown as UnknownRequestFields {
                activity.write("request", "refused: \(unknown)")
                response = .unreadableRequest
            } catch {
                response = .unreadableRequest
            }

            reply((try? NexusMessageCoding.encode(response)) ?? Data())
        }
    }

    func watch() {
        watchers.watchCurrentConnection()
    }
}

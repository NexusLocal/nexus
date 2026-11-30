import Foundation
import NexusCore
import NexusIPC
import NexusSupervisor

// Herd can run again after the move (decision 5 of group 12, A9 in docs/group12-feedback.md). Its
// nginx and its servers listen on 127.0.0.1, and macOS gives a connection to 127.0.0.1 to the more
// specific socket. So the requests for .test and the database connections reach Herd, while each
// service of Nexus seems to run. The Overview names these ports until Herd quits.
extension NexusEngine {
    static let herdWebPorts = [OtherWebServers.webPorts.http, OtherWebServers.webPorts.https]
    static let herdServerKinds: Set<String> = ["mysql", "mariadb", "postgresql", "mongodb", "redis"]

    func checkHerdPorts() async {
        let services = publishedServices?.services ?? []
        let ports = await onOwnThread { Self.portsHeldByHerd(services: services, herdRuns: Self.isRunning(.herd), owners: PortInspector.owners(of:)) }

        guard ports != herdPorts else {
            return
        }

        herdPorts = ports
        activity?.write("herd", ports.isEmpty ? "Herd holds no port of Nexus" : "Herd holds ports \(ports.map(String.init).joined(separator: ", "))")
        servicesChanged()
    }

    // The nginx of Herd runs as root, so lsof does not show it. It listens on ports 80 and 443 while
    // Herd runs. The servers of Herd run as the user, so lsof shows them.
    static func portsHeldByHerd(services: [ServiceInfo], herdRuns: Bool, owners: (Int) -> [PortOwner]) -> [Int] {
        guard herdRuns else {
            return []
        }

        let webPorts = services.first { $0.id == ServiceCatalog.nginxID && $0.state.isActive }.map { nginx in
            herdWebPorts.filter(nginx.ports.contains)
        } ?? []

        let serverPorts = services
            .filter { herdServerKinds.contains($0.name) && $0.state.isActive }
            .flatMap(\.ports)
            .filter { port in owners(port).contains { $0.application == "Herd" } }

        return Array(Set(webPorts + serverPorts)).sorted()
    }
}

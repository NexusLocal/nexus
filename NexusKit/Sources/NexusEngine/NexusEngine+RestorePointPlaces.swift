import Foundation
import NexusCore
import NexusIPC
import NexusLaravel
import NexusRuntime

// The databases that can have restore points, the export, and the save before a command.
extension NexusEngine {
    func publishRestorePoints() {
        guard hasWatchers else {
            return
        }

        Task {
            publish(.restorePoints(await restorePointList(nil)))
        }
    }

    func restorePointPlaces(host: String, workspace: String?) async throws -> [RestorePointPlace] {
        []
    }

    func exportDatabase(_ export: DatabaseExport) async throws -> ExportedDatabase {
        throw RuntimeError.unsupported("Nexus cannot export yet.")
    }

    func prepareCommand(_ check: CommandCheck) async throws -> [SavedRestorePoint] {
        []
    }
}

import Foundation

// The PHP extensions sqlsrv and pdo_sqlsrv need the ODBC driver of Microsoft. That driver has its own
// license. So the PHP packages of Nexus do not have it, and the user installs it with Homebrew.
public enum SQLServerDriver {
    public static let extensions: Set<String> = ["pdo_sqlsrv", "sqlsrv"]
    public static let installCommand = "brew install microsoft/mssql-release/msodbcsql18"
    public static let missingTitle = "The driver for SQL Server is missing"

    private static let library = "/opt/homebrew/lib/libmsodbcsql.18.dylib"

    public static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: library)
    }

    // nil when no extension that is on needs the driver, or when the driver is there.
    public static func missingText(enabled: Set<String>, isInstalled: Bool = isInstalled) -> String? {
        let users = extensions.intersection(enabled).sorted()

        guard !isInstalled, !users.isEmpty else {
            return nil
        }

        return "\(EnglishList.joined(users)) \(users.count == 1 ? "needs" : "need") the ODBC driver of Microsoft. Install it with: \(installCommand)"
    }
}

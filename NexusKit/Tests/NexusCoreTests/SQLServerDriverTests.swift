import Testing
@testable import NexusCore

struct SQLServerDriverTests {
    @Test func aSwitchThatIsOnWithoutTheDriverGivesTheInstallCommand() {
        let one = SQLServerDriver.missingText(enabled: ["redis", "pdo_sqlsrv"], isInstalled: false)
        let both = SQLServerDriver.missingText(enabled: ["sqlsrv", "pdo_sqlsrv"], isInstalled: false)

        #expect(one == "pdo_sqlsrv needs the ODBC driver of Microsoft. Install it with: brew install microsoft/mssql-release/msodbcsql18")
        #expect(both == "pdo_sqlsrv and sqlsrv need the ODBC driver of Microsoft. Install it with: brew install microsoft/mssql-release/msodbcsql18")
    }

    @Test func thereIsNoTextWithTheDriverOrWithoutAnExtensionThatNeedsIt() {
        #expect(SQLServerDriver.missingText(enabled: ["sqlsrv", "pdo_sqlsrv"], isInstalled: true) == nil)
        #expect(SQLServerDriver.missingText(enabled: ["redis", "pdo_pgsql"], isInstalled: false) == nil)
    }
}

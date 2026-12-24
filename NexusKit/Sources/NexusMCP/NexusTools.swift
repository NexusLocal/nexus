import Foundation
import NexusCore

// The agent reads these texts to choose a tool. So they must be exact. The level of a tool is the
// lowest access level that offers it. The summary is for people, on the Agents screen of the app.
public struct NexusToolSpec: Sendable {
    public let name: String
    public let title: String
    public let summary: String
    public let level: AgentLevel
    public let description: String
    public let properties: [String: JSONValue]
    public let required: [String]

    public var tool: MCPTool {
        var schema: [String: JSONValue] = [
            "type": "object",
            "properties": .object(properties),
            "additionalProperties": false,
        ]

        if !required.isEmpty {
            schema["required"] = .array(required.map(JSONValue.string))
        }

        return MCPTool(name: name, title: title, description: description, inputSchema: .object(schema), readOnly: level == .read, destructive: level == .remove)
    }
}

public enum NexusTools {
    static let site: JSONValue = [
        "type": "string",
        "description": "A host such as shop.test, or a folder of a site or of a git worktree. The default is the project folder of this session.",
    ]

    static let database: JSONValue = [
        "type": "string",
        "description": "The name of the database, for a site with more than one. The default is the default connection of the site.",
    ]

    static let mailSite: JSONValue = [
        "type": "string",
        "description": "A host or a folder of a site, or all for the whole inbox. A site includes the mail of its workspaces. The default is the project folder of this session.",
    ]

    static let dumpSite: JSONValue = [
        "type": "string",
        "description": "A host such as shop.test, a folder of a site or of a git worktree, or all for each site. A site does not include its workspaces. The default is the project folder of this session, or all outside the sites.",
    ]

    public static let all: [NexusToolSpec] = [
        NexusToolSpec(
            name: "site_info",
            title: "Site info",
            summary: "The URL, folder, PHP version, databases, mail and workspaces of a site.",
            level: .read,
            description: "The URL, folder, type and PHP version of a site, its database connections with the password, its test database, where its mail goes, its workspaces and its public link. Call this before you guess a URL, a port or a password.",
            properties: ["site": site],
            required: []
        ),
        NexusToolSpec(
            name: "list_sites",
            title: "List sites",
            summary: "All sites and workspaces with their URL, folder and PHP version.",
            level: .read,
            description: "All sites and workspaces of Nexus with their URL, folder, type and PHP version.",
            properties: [:],
            required: []
        ),
        NexusToolSpec(
            name: "status",
            title: "Nexus status",
            summary: "The services with their version, state and port, and each problem.",
            level: .read,
            description: "If Nexus runs, its services with their version, state and port, the tasks that run now and any problems.",
            properties: [:],
            required: []
        ),
        NexusToolSpec(
            name: "list_packages",
            title: "List packages",
            summary: "The installed and the available versions of PHP, Node.js and the services.",
            level: .read,
            description: "The installed and the available versions of PHP, Node.js and the services.",
            properties: [:],
            required: []
        ),
        NexusToolSpec(
            name: "list_restore_points",
            title: "List restore points",
            summary: "The restore points of the databases of a site.",
            level: .read,
            description: "The restore points of the databases of a site, newest first: the number, the name, when and by whom it was saved, and until when Nexus keeps it. A restore point is the state of a database at one moment. Nexus also saves one before a command that empties the development database, for example php artisan migrate:fresh.",
            properties: [
                "database": database,
                "site": site,
            ],
            required: []
        ),
        NexusToolSpec(
            name: "php_extensions",
            title: "PHP extensions",
            summary: "The PHP extensions that a site needs, and if its PHP version has each one.",
            level: .read,
            description: "The PHP extensions that the site requires (ext-* in composer.json and composer.lock) and if its PHP version has each one on.",
            properties: ["site": site],
            required: []
        ),
        NexusToolSpec(
            name: "last_errors",
            title: "Last errors",
            summary: "The newest errors of a site: the Laravel log, PHP errors and failed requests.",
            level: .read,
            description: "The newest errors of a site, newest first: the Laravel log (error and worse, with the stack trace), the PHP errors of the site and the requests that failed with status 500 or higher. A Laravel error has class and at for its first exception (and exceptionMessage when that exception has another message than the log line), previous for each earlier exception of its chain (the cause is often there), context for the context of the log record, and request, command or job for what ran. Call this first when a page or a command fails.",
            properties: [
                "site": site,
                "limit": ["type": "integer", "minimum": 1, "maximum": 20, "description": "The number of errors. The default is 5."],
            ],
            required: []
        ),
        NexusToolSpec(
            name: "read_dumps",
            title: "Read dumps",
            summary: "The dumps, queries, HTTP calls, log lines and queue jobs of the newest requests of a site.",
            level: .read,
            description: "The newest requests of a site that Nexus caught from PHP, oldest first. Each request shows its dump() and dd() values, its queries with the time, the tags N+1, duplicate and slow and the line in the code, its HTTP calls to other servers, its log lines with their context, and its queue jobs. Call this after you open a page or run a command, to see what the code dumped, which queries it ran, which servers it called and what it logged. An HTTP call shows its time, the tags failed, duplicate and slow, the method, the address, the status and the line in the code. A failed call also shows the start of its answer or its error. With request, each call shows its headers and bodies. Nexus hides the secrets in them. Nexus catches the calls of the Http client of Laravel and of the WordPress functions such as wp_remote_get(). A call of a package with its own client does not show. Queries, HTTP calls and queue jobs show only when the user turned them on in Nexus.",
            properties: [
                "site": dumpSite,
                "request": ["type": "string", "description": "The id of one request, from the line `request <id>` of an earlier result or from the `From` line of a job."],
                "limit": ["type": "integer", "minimum": 1, "maximum": 50, "description": "The number of newest requests. The default is 20."],
            ],
            required: []
        ),
        NexusToolSpec(
            name: "read_link_requests",
            title: "Read link requests",
            summary: "The requests through the public link of a site with their headers and bodies.",
            level: .read,
            description: "The newest requests through the open public link of a site, oldest first. Each request shows its headers and its body, and the status, the headers and the size of its answer. Nexus hides the values of Cookie and Authorization. Use it to check a webhook. The line `request <id>` gives the id for read_dumps. read_dumps shows the dumps, queries, HTTP calls and log lines of the same request. Nexus keeps the requests only when the user turned on Keep a list of the requests for the link.",
            properties: [
                "site": site,
                "request": ["type": "string", "description": "The id of one request, from the line `request <id>` of an earlier result."],
                "limit": ["type": "integer", "minimum": 1, "maximum": 50, "description": "The number of newest requests. The default is 10."],
            ],
            required: []
        ),
        NexusToolSpec(
            name: "read_log",
            title: "Read a log",
            summary: "The last lines of a log of a site, its app, a service or Nexus.",
            level: .read,
            description: "The last lines of one log of Nexus: the log files of the app of a site (Laravel storage/logs, WordPress debug.log), the access log of a site, PHP-FPM, nginx, Apache, a service, a Node.js app or Nexus itself. Without `log`, it lists the logs. For the app of a site, each line is one entry with its time, level, message, exception and line of the app, oldest first.",
            properties: [
                "log": ["type": "string", "description": "The name of a log from the list, for example shop.test (all log files of the app of shop.test), shop.test/laravel.log, php-8.5, nginx, access:shop.test or nexus."],
                "lines": ["type": "integer", "minimum": 1, "maximum": 500, "description": "The number of lines or entries. The default is 50."],
                "contains": ["type": "string", "description": "Only the lines or entries with this text, without a difference between capitals and small letters in the log of an app."],
                "level": ["type": "string", "enum": ["error", "warning", "info", "debug"], "description": "Only for the log of an app: this level and the more serious ones. error also gives critical, alert and emergency."],
            ],
            required: []
        ),
        NexusToolSpec(
            name: "list_mail",
            title: "List mail",
            summary: "The newest mails of a site in the inbox of Nexus.",
            level: .read,
            description: "The newest mails of the site in the Nexus inbox: id, time, from, to and subject. Mail never leaves this Mac.",
            properties: [
                "site": mailSite,
                "limit": ["type": "integer", "minimum": 1, "maximum": 100, "description": "The number of mails. The default is 20."],
            ],
            required: []
        ),
        NexusToolSpec(
            name: "read_mail",
            title: "Read a mail",
            summary: "One mail with its text, links, codes and attachments.",
            level: .read,
            description: "One mail: the headers, the text, each link with its link text, the codes (for example a login code) and the attachments. Use the id `latest` for the newest mail.",
            properties: [
                "id": ["type": "string", "description": "The id from list_mail, or latest. The default is latest."],
                "site": mailSite,
            ],
            required: []
        ),
        NexusToolSpec(
            name: "wait_for_mail",
            title: "Wait for a mail",
            summary: "Waits for a mail to an address or with a subject.",
            level: .read,
            description: "Waits for a mail that matches `to` or `subject` and gives it as read_mail does. A mail counts from 60 seconds before the call. So call this after the action that sends the mail. It waits 30 seconds by default and 50 seconds at most. When no mail comes, call it again.",
            properties: [
                "to": ["type": "string", "description": "The address that gets the mail. With an address, the whole inbox counts."],
                "subject": ["type": "string", "description": "A word or a part of the subject."],
                "since": ["type": "string", "description": "An ISO 8601 time. Only a mail after this time counts. The default is 60 seconds before the call."],
                "seconds": ["type": "integer", "minimum": 1, "maximum": 50, "description": "How long to wait. The default is 30."],
                "site": mailSite,
            ],
            required: []
        ),
        NexusToolSpec(
            name: "start_service",
            title: "Start a service",
            summary: "Starts or restarts a service, for example MySQL 8.4.",
            level: .change,
            description: "Starts a service, for example MySQL 8.4. With `restart: true` it restarts a service that runs.",
            properties: [
                "service": ["type": "string", "description": "The service as status gives it, for example mysql-8.4, redis-8.2, php-8.5, nginx or mail."],
                "restart": ["type": "boolean", "description": "Restart the service when it runs."],
            ],
            required: ["service"]
        ),
        NexusToolSpec(
            name: "install_package",
            title: "Install a package",
            summary: "Installs a version of PHP, Node.js or a service.",
            level: .change,
            description: "Installs a version of PHP, Node.js or a service, for example PHP 8.4 or Redis 7.4. This can take a minute.",
            properties: [
                "package": ["type": "string", "description": "The package as list_packages gives it, for example php, node, mysql, mariadb, postgresql, mongodb, redis or mailpit."],
                "version": ["type": "string", "description": "The version line, for example 8.4."],
            ],
            required: ["package", "version"]
        ),
        NexusToolSpec(
            name: "set_php_extension",
            title: "Turn a PHP extension on or off",
            summary: "Changes one extension for one PHP version.",
            level: .change,
            description: "Turns a PHP extension on or off for one PHP version. PHP of that version restarts.",
            properties: [
                "extension": ["type": "string", "description": "The extension, for example xdebug, redis or imagick."],
                "on": ["type": "boolean", "description": "true turns it on, false turns it off."],
                "php": ["type": "string", "description": "The PHP version line, for example 8.4. The default is the PHP version of the site."],
                "site": site,
            ],
            required: ["extension", "on"]
        ),
        NexusToolSpec(
            name: "create_database",
            title: "Make a database",
            summary: "Makes an empty database, for example for the tests.",
            level: .change,
            description: "Makes an empty database on the database server of the site, for example a database for the tests.",
            properties: [
                "name": ["type": "string", "description": "The name of the new database, for example shop_testing."],
                "site": site,
            ],
            required: ["name"]
        ),
        NexusToolSpec(
            name: "save_restore_point",
            title: "Save a restore point",
            summary: "Saves the state of a database, for example before a migration.",
            level: .change,
            description: "Saves the state of a database of the site as a restore point. The database does not change, and the site keeps working. Call this before a migration, a data fix or another command that can lose data. restore_database goes back to it. Nexus removes a restore point of an agent after some days.",
            properties: [
                "name": ["type": "string", "description": "What comes after it, for example Before the new orders table."],
                "database": database,
                "site": site,
            ],
            required: ["name"]
        ),
        NexusToolSpec(
            name: "restore_database",
            title: "Go back to a restore point",
            summary: "Loads a restore point. Nexus saves the state of now first.",
            level: .change,
            description: "Gives a database of the site the state of a restore point again. All changes after that restore point go away. Nexus saves the state of now first, so the same tool can undo this. Call list_restore_points for the numbers. Ask the user before you go back to a restore point that you did not save yourself.",
            properties: [
                "number": ["type": "integer", "minimum": 1, "description": "The number of the restore point, as list_restore_points gives it."],
                "database": database,
                "site": site,
            ],
            required: ["number"]
        ),
        NexusToolSpec(
            name: "create_workspace",
            title: "Make a workspace",
            summary: "Makes a git worktree and a workspace with its own URL and database.",
            level: .change,
            description: "Makes a git worktree for a branch and a workspace for it with its own URL and database. A worktree from `git worktree add` gets a workspace by itself, so use this only when you need a new branch. Waits up to 50 seconds until the workspace is ready.",
            properties: [
                "branch": ["type": "string", "description": "The branch. A new branch starts from the current branch of the main checkout."],
                "databases": ["type": "string", "enum": ["copy", "empty", "dump"], "description": "copy, empty or dump. The default is the choice of the site."],
                "site": site,
            ],
            required: ["branch"]
        ),
        NexusToolSpec(
            name: "stop_workspace",
            title: "Stop a workspace",
            summary: "Stops a workspace. \(WorkspaceIdleText.startsAgain)",
            level: .change,
            description: "Stops the database server, the background processes and the Node.js app of a workspace. Use it when your work in the workspace is done. Its data stays. \(WorkspaceIdleText.startsAgain)",
            properties: [
                "workspace": ["type": "string", "description": "The name or the folder of the workspace. The default is the workspace of the project folder of this session."],
                "site": ["type": "string", "description": "The host of the site, when more sites have a workspace with this name."],
            ],
            required: []
        ),
        NexusToolSpec(
            name: "start_workspace",
            title: "Start a workspace",
            summary: "Starts a stopped workspace with its database server and its processes.",
            level: .change,
            description: "Starts a stopped workspace with its database server, background processes and Node.js app. It waits until the database server takes connections. A page, a command or a database connection also starts it. With `keep: true` it does not stop when idle.",
            properties: [
                "workspace": ["type": "string", "description": "The name or the folder of the workspace. The default is the workspace of the project folder of this session."],
                "site": ["type": "string", "description": "The host of the site, when more sites have a workspace with this name."],
                "keep": ["type": "boolean", "description": "true: the workspace does not stop when idle. The user can change this in Nexus."],
            ],
            required: []
        ),
        NexusToolSpec(
            name: "add_site",
            title: "Add a site",
            summary: "Serves a project folder as a site of Nexus.",
            level: .change,
            description: "Serves a project folder as a Nexus site at https://<name>.\(NexusVariant.current.tld).",
            properties: [
                "folder": ["type": "string", "description": "The project folder. The default is the project folder of this session."],
                "host": ["type": "string", "description": "The host, for example shop.test. The default is the folder name with the dev domain."],
                "php": ["type": "string", "description": "The PHP version line, for example 8.4. The default comes from the settings of Nexus."],
            ],
            required: []
        ),
        NexusToolSpec(
            name: "remove_workspace",
            title: "Remove a workspace",
            summary: "Removes a workspace and its git worktree. By default a dump stays in the trash.",
            level: .remove,
            description: "Removes a workspace and its git worktree. git refuses a worktree with changes that are not committed, a worktree with submodules and a locked worktree. Ask the user before you commit or discard changes in a worktree. By default Nexus keeps a dump of each database of the workspace in the trash. The settings \"Write a dump of each database first\" and \"Keep database dumps for\" of Nexus decide if and how long.",
            properties: [
                "workspace": ["type": "string", "description": "The name or the folder of the workspace. The default is the workspace of the project folder of this session."],
                "site": ["type": "string", "description": "The host of the site, when more sites have a workspace with this name."],
            ],
            required: []
        ),
        NexusToolSpec(
            name: "remove_site",
            title: "Remove a site",
            summary: "Nexus stops serving the site. Its folder and databases stay.",
            level: .remove,
            description: "Nexus stops serving the site. Its folder and its databases stay.",
            properties: [
                "site": ["type": "string", "description": "The host of the site, for example shop.test."],
            ],
            required: ["site"]
        ),
        NexusToolSpec(
            name: "stop_service",
            title: "Stop a service",
            summary: "Stops a service. The sites that use it get errors.",
            level: .remove,
            description: "Stops a service. Each site that uses it gets errors until it starts again.",
            properties: [
                "service": ["type": "string", "description": "The service as status gives it, for example mysql-8.4."],
            ],
            required: ["service"]
        ),
        NexusToolSpec(
            name: "clear_mail",
            title: "Remove mail",
            summary: "Removes the mails of a site, or one mail.",
            level: .remove,
            description: "Removes the mails of the site from the Nexus inbox, or one mail with `id`.",
            properties: [
                "id": ["type": "string", "description": "The id of one mail, or latest."],
                "site": mailSite,
            ],
            required: []
        ),
    ]

    public static func spec(_ name: String) -> NexusToolSpec? {
        all.first { $0.name == name }
    }

    public static var readToolNames: [String] {
        all.filter { $0.level == .read }.map(\.name)
    }
}

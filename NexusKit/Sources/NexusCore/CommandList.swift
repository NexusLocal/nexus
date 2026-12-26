// The nexus commands that the Command line page of the app lists, each with an example (D64).
// A test parses every example with the nexus command, and checks that the list has every
// command of nexus.
// examples are the commands that the test parses. The copy button copies the first one. A row of
// the design can show two commands, for example nexus workspace stop | start.
public struct CommandItem: Sendable, Identifiable {
    public let command: String
    public let help: String
    public let examples: [String]

    public var id: String { command }

    public init(command: String, help: String, examples: [String]? = nil) {
        self.command = command
        self.help = help
        self.examples = examples ?? [command]
    }
}

public struct CommandSection: Sendable, Identifiable {
    public let title: String
    public let commands: [CommandItem]

    public var id: String { title }

    public init(title: String, commands: [CommandItem]) {
        self.title = title
        self.commands = commands
    }
}

extension CommandSection {
    public static let all: [CommandSection] = [
        CommandSection(title: "Sites", commands: [
            CommandItem(command: "nexus site list", help: "Lists the sites."),
            CommandItem(command: "nexus site info", help: "Shows the URL, the databases with the password, the test database, the mail and the workspaces of the site of the current folder. --json prints JSON."),
            CommandItem(command: "nexus errors", help: "Shows the newest errors of the site of the current folder: the Laravel log, the PHP errors and the requests that failed."),
            CommandItem(command: "nexus open", help: "Opens the site or the workspace of the current folder in the browser. nexus open shop.test opens another one."),
            CommandItem(command: "nexus edit", help: "Opens the folder of the site or the workspace in the code editor of Settings > General."),
            CommandItem(command: "nexus share", help: "Opens a public link to the site of the current folder. nexus share shop.test --for 1h opens one for another site.", examples: ["nexus share", "nexus share shop.test --for 1h", "nexus share shop.test --address shop"]),
            CommandItem(command: "nexus share stop", help: "Stops the public link. --all stops each link.", examples: ["nexus share stop", "nexus share stop --all"]),
            CommandItem(command: "nexus share list", help: "Lists the public links that are open."),
            CommandItem(command: "nexus site add . --php 8.4", help: "Adds the current folder as a site."),
            CommandItem(command: "nexus new laravel foo --kit react", help: "Makes a new site from a template: laravel, wordpress, next, nuxt, vite or astro."),
            CommandItem(command: "nexus import ~/Downloads/foo.wpress", help: "Makes a WordPress site from a backup of Local, Jetpack, Studio, All-in-One WP Migration, UpdraftPlus or Duplicator, or from a folder with a dump."),
            CommandItem(command: "nexus import herd", help: "Moves the sites, databases and PHP settings of Herd to Nexus. Herd stays as it is."),
            CommandItem(command: "nexus site edit shop.test --server apache", help: "Changes the kind, the PHP version, the Node version, the webserver, the document root, the aliases or the workspace settings. --workspace-databases empty gives new workspaces an empty database."),
            CommandItem(command: "nexus site lines shop.test \"client_max_body_size 100m;\"", help: "Replaces the custom nginx or Apache lines of a PHP site and its workspaces. Without lines, it shows them."),
            CommandItem(command: "nexus site use-nexus shop.test", help: "Changes the .env of a Laravel site so that APP_URL, each database connection and Redis use Nexus. It lists the keys and asks first. --copy also copies the data of the default connection."),
            CommandItem(command: "nexus site remove shop.test", help: "Removes a site. The folder stays."),
            CommandItem(command: "nexus site defaults --php 8.4", help: "Changes the PHP version, the Node version or the webserver of a new site."),
            CommandItem(command: "nexus site probe .", help: "Shows which env key feeds each setting of a Laravel application."),
            CommandItem(command: "nexus site wordpress blog.test", help: "Shows the WordPress version and the database of a WordPress site. --set-up, --create-database and --set-db-host do what the buttons on the Site screen do."),
            CommandItem(command: "nexus park ~/Sites", help: "Makes each folder in ~/Sites a site."),
            CommandItem(command: "nexus unpark ~/Sites", help: "Stops a folder of projects. Its folders stay."),
        ]),
        CommandSection(title: "Workspaces", commands: [
            CommandItem(command: "nexus workspace create", help: "Makes a workspace for the current worktree. --databases empty gives it an empty database."),
            CommandItem(command: "nexus workspace create fix-login", help: "Makes a git worktree for a branch and its workspace, in the place of Settings > Workspaces."),
            CommandItem(command: "nexus workspace wait", help: "Waits until the workspace is ready."),
            CommandItem(command: "nexus workspace info --json", help: "Gives the URL, the databases and the ports."),
            CommandItem(command: "nexus workspace list", help: "Lists the workspaces of the current site. --old shows the old ones."),
            CommandItem(command: "nexus workspace stop | start", help: "Stops or starts a workspace. --keep keeps it running.", examples: ["nexus workspace stop", "nexus workspace start --keep"]),
            CommandItem(command: "nexus workspace remove", help: "Removes the workspace. By default Nexus keeps a dump."),
            CommandItem(command: "nexus workspace remove --merged --dry-run", help: "Shows which workspaces have a merged branch. Without --dry-run it removes them."),
            CommandItem(command: "nexus workspace env shop.test", help: "Shows which keys Nexus changes in the .env of a workspace."),
            CommandItem(command: "nexus workspace retry shop.test ticket-123", help: "Sets up a workspace again, for example after you fix why it is not isolated. --new-commands also runs each command that did not run there yet."),
            CommandItem(command: "nexus workspace settings --dumps off", help: "Changes the settings of Settings > Workspaces. Without options it shows them."),
        ]),
        CommandSection(title: "Services", commands: [
            CommandItem(command: "nexus status", help: "Lists the services and their state."),
            CommandItem(command: "nexus start mysql-8.4", help: "Starts a service."),
            CommandItem(command: "nexus stop mysql-8.4", help: "Stops a service."),
            CommandItem(command: "nexus restart mysql-8.4", help: "Stops a service and starts it again."),
            CommandItem(command: "nexus stop --all", help: "Stops every service."),
            CommandItem(command: "nexus start --stopped", help: "Starts the services again after nexus stop --all."),
            CommandItem(command: "nexus port mysql-8.4 13307", help: "Gives a service another port."),
        ]),
        CommandSection(title: "Packages", commands: [
            CommandItem(command: "nexus available", help: "Lists the packages that Nexus can install."),
            CommandItem(command: "nexus installed", help: "Lists the installed packages."),
            CommandItem(command: "nexus install redis 8.2", help: "Installs a package."),
            CommandItem(command: "nexus remove redis 8.2", help: "Removes a package."),
        ]),
        CommandSection(title: "Databases", commands: [
            CommandItem(command: "nexus db list", help: "Lists the database instances."),
            CommandItem(command: "nexus db connection", help: "Shows the database of the site or the workspace of the current folder, also as a URL. --json prints JSON."),
            CommandItem(command: "nexus db databases", help: "Lists the databases on the server of the site or the workspace. --instance lists them on an instance."),
            CommandItem(command: "nexus db create shop_testing", help: "Makes an empty database on the server of the site or the workspace, for example for the tests of an agent."),
            CommandItem(command: "nexus db import ~/Downloads/shop.sql.gz", help: "Loads a dump file into the database of the site or the workspace. A database that exists changes only with --replace-tables or --replace-database."),
            CommandItem(command: "nexus db copy shop --to mysql-8.4", help: "Imports a database from another server."),
            CommandItem(command: "nexus db open mysql-8.4 shop", help: "Opens a database in your database app."),
            CommandItem(command: "nexus db dumps", help: "Lists the dumps of removed workspaces in the Nexus trash."),
            CommandItem(command: "nexus db restore <dump> --to mysql-8.4 --as shop_ticket_1", help: "Restores a dump into a new database."),
            CommandItem(command: "nexus db export shop", help: "Writes a database to a file that also loads without Nexus."),
            CommandItem(command: "nexus db point save \"Before the upgrade\"", help: "Saves a restore point of the database of the current site."),
            CommandItem(command: "nexus db point list", help: "Lists the restore points of the current site."),
            CommandItem(command: "nexus db point restore", help: "Goes back to the newest restore point, or to the one that you name."),
            CommandItem(command: "nexus db point remove <number>", help: "Removes a restore point."),
            CommandItem(command: "nexus db account mysql-8.4 root", help: "Changes the user of an instance. --password gives it a password."),
        ]),
        CommandSection(title: "PHP and tools", commands: [
            CommandItem(command: "nexus php -v", help: "Runs the PHP of the site in the current folder."),
            CommandItem(command: "nexus debug artisan my:command", help: "Runs one command with Xdebug. Other commands never load Xdebug."),
            CommandItem(command: "nexus composer install", help: "Runs Composer with that PHP."),
            CommandItem(command: "nexus node -v", help: "Runs the Node of the site in the current folder."),
            CommandItem(command: "nexus npm ci", help: "Runs npm with the Node of the site."),
            CommandItem(command: "nexus wp option get siteurl", help: "Runs WP-CLI with the PHP of the site."),
            CommandItem(command: "nexus ext 8.4 xdebug on", help: "Turns a PHP extension on or off."),
            CommandItem(command: "nexus ini 8.4 \"memory_limit = 512M\"", help: "Replaces the custom php.ini lines of a PHP version."),
            CommandItem(command: "nexus module apache rewrite off", help: "Turns a webserver module on or off."),
        ]),
        CommandSection(title: "Mail", commands: [
            CommandItem(command: "nexus mail", help: "Opens the inbox of the mail service in the browser."),
            CommandItem(command: "nexus mail list --site shop.test", help: "Lists the newest mails, of one site or workspace with --site. --json prints JSON."),
            CommandItem(command: "nexus mail show latest", help: "Shows a mail with its text. --json gives the HTML, the headers and the files too."),
            CommandItem(command: "nexus mail wait --to ann@example.com", help: "Waits for a mail and shows its codes and links. A mail of the last minute counts too."),
            CommandItem(command: "nexus mail links latest", help: "Shows the links and the codes of a mail, for example the link of a password reset."),
            CommandItem(command: "nexus mail remove latest", help: "Removes one mail from the inbox, or more with more ids."),
            CommandItem(command: "nexus mail clear", help: "Removes all mails from the inbox."),
            CommandItem(command: "nexus mail outbox", help: "Shows the mails that wait for the mail service. --clear removes them."),
            CommandItem(command: "nexus mail settings --outbox-mails 500", help: "Changes the limits of the outbox and the inbox. Without options it shows them."),
            CommandItem(command: "nexus site mail shop.test", help: "Shows where a site sends its mail. --send-to-nexus sends the mail of a Laravel site to the inbox. --restore puts the old mail settings back. --turn-off-plugins turns off the mail plugins of a WordPress site."),
            CommandItem(command: "nexus sendmail -S 127.0.0.1:1025 -t", help: "Gives the mail on the input to the mail service. PHP runs it for mail()."),
        ]),
        CommandSection(title: "Dumps", commands: [
            CommandItem(command: "nexus dumps", help: "Shows the 20 newest entries under the line of their request, the newest last: dump() and dd() values, queries with their tags, HTTP calls to other servers, log lines and queue jobs. --limit changes the number. --json prints one JSON line for each entry."),
            CommandItem(command: "nexus dumps --site shop.test --follow", help: "Shows the entries of one site or workspace. With --follow it stays open and shows each new entry."),
            CommandItem(command: "nexus dumps --clear", help: "Removes all requests. With --site, only the requests of that site or workspace. With --public-link, only the requests of the public links."),
            CommandItem(command: "nexus dumps --public-link", help: "Shows the requests through a public link with their headers and bodies. The link needs the option Keep a list of the requests."),
            CommandItem(command: "nexus dumps open", help: "Opens the web page of the dumps in the browser."),
            CommandItem(command: "nexus dumps settings --page never", help: "Keeps each dump() out of the web page. automatic shows it only in a normal page, and always also in an API answer. Without options the command shows the settings."),
        ]),
        CommandSection(title: "Logs", commands: [
            CommandItem(command: "nexus logs", help: "Shows the 20 newest entries of the log files of the app of the site or the workspace of the current folder, the newest last: the time, the level, the message, the exception with the line of the app and a short context. --lines changes the number. --json prints one JSON line for each entry."),
            CommandItem(command: "nexus logs shop.test --level error --follow", help: "Shows only errors and worse of one site or workspace. With --follow it stays open and shows each new entry."),
            CommandItem(command: "nexus logs --search 1042", help: "Shows the entries with this text in any of the log files. --file laravel.log or --file \"PHP errors\" reads one file."),
        ]),
        CommandSection(title: "Coding agents", commands: [
            CommandItem(command: "nexus mcp", help: "The MCP server of Nexus. A coding agent such as Claude Code, Codex or Cursor starts it. The Agents screen of the app connects the agents."),
            CommandItem(command: "nexus mcp status", help: "Shows which coding agents are on this Mac and which ones use Nexus."),
            CommandItem(command: "nexus mcp install --agent claude-code", help: "Connects coding agents to Nexus. Without --agent, each agent on this Mac."),
            CommandItem(command: "nexus mcp uninstall --agent codex", help: "Removes the entry of Nexus from the settings of a coding agent."),
        ]),
        CommandSection(title: "Domains and certificates", commands: [
            CommandItem(command: "nexus tld internal", help: "Gives every site a name in another dev domain."),
            CommandItem(command: "nexus trust", help: "Trusts the Nexus root certificate."),
            CommandItem(command: "nexus cert shop.test", help: "Makes a certificate for one or more names."),
            CommandItem(command: "nexus hosts", help: "Lists the names that Nexus adds to /etc/hosts."),
            CommandItem(command: "nexus hosts add blog.local", help: "Sends a name to this Mac through /etc/hosts."),
            CommandItem(command: "nexus hosts remove blog.local", help: "Removes the /etc/hosts line of a name."),
            CommandItem(command: "nexus lan on", help: "Lets other devices on the network open the sites."),
            CommandItem(command: "nexus uninstall", help: "Removes everything that Nexus changed in macOS."),
        ]),
    ]
}

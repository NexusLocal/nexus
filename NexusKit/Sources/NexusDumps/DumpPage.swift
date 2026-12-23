import Foundation
import NexusCore

// The web page of the dumps: one HTML file with its style and its script. The design is the frame
// "Dumps Web Page" in nexus.pen. The page shows the same list, tabs and tree as the Dumps screen
// of the app and follows the colors of macOS in light and dark mode.
//
// The script puts each value of an entry into the page as text, never as HTML. So an entry cannot
// run a script in the page. The token goes with each request that changes something.
public enum DumpPage {
    static func response(token: String) -> PageResponse {
        let nonce = DumpPageServer.newToken()
        let html = html(token: token, nonce: nonce, title: "\(NexusVariant.current.name) Dumps")
        return PageResponse(status: 200, contentType: "text/html; charset=utf-8", body: Data(html.utf8), headers: ["Content-Security-Policy": PageParts.policy(nonce: nonce)])
    }

    static func html(token: String, nonce: String, title: String) -> String {
        let page = head + PageParts.style + markup + PageParts.logic + logic + PageParts.interface + interface
        return filled(page + "</script>\n</body>\n</html>\n", token: token, nonce: nonce, title: title)
    }

    // The part of the script that uses no page: the marks of the queries and the HTTP calls, and the
    // texts. The tests run it in JavaScriptCore and compare it with QueryMarks, HTTPCallMarks and
    // DumpText.
    static var logicScript: String {
        filled(PageParts.logic + logic, token: "", nonce: "", title: "")
    }

    // The marks use the limits of QueryMarks and HTTPCallMarks. So the page and the app mark the same
    // entries.
    private static func filled(_ text: String, token: String, nonce: String, title: String) -> String {
        let values = [
            "{{TOKEN}}": token,
            "{{NONCE}}": nonce,
            "{{TITLE}}": title,
            "{{REQUEST_LIMIT}}": String(DumpStore.requestLimit),
            "{{LINK_REQUEST_LIMIT}}": String(DumpStore.linkRequestLimit),
            "{{BUFFERED_BODY_LIMIT}}": String(LinkRequestText.bufferedBodyLimit),
            "{{OPEN_LIMIT}}": String(DumpNode.openChildrenLimit),
            "{{SLOW_MILLISECONDS}}": String(QueryMarks.slowMilliseconds),
            "{{DUPLICATE_COUNT}}": String(QueryMarks.duplicateCount),
            "{{N_PLUS_ONE_COUNT}}": String(QueryMarks.nPlusOneCount),
            "{{SLOW_CALL_MILLISECONDS}}": String(HTTPCallMarks.slowMilliseconds),
            "{{DUPLICATE_CALL_COUNT}}": String(HTTPCallMarks.duplicateCount),
        ]

        return values.reduce(text) { page, value in
            page.replacingOccurrences(of: value.key, with: HTMLText.escaped(value.value))
        }
    }

    private static let head = #"""
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta name="nexus-token" content="{{TOKEN}}">
    <link rel="icon" href="data:,">
    <title>{{TITLE}}</title>
    <style nonce="{{NONCE}}">

    """#

    private static let markup = #"""
    .banner {
      display: flex;
      align-items: center;
      gap: 12px;
      padding: 10px 14px;
      border-radius: 10px;
      background: var(--warning);
    }
    .banner-text { flex: 1; min-width: 0; }
    .banner-title { font-weight: 600; }
    .banner-message { font-size: 12px; color: var(--secondary); white-space: pre-line; }
    .banner-icon { color: var(--orange-text); font-size: 16px; }
    .requests {
      flex: 1;
      display: flex;
      min-height: 0;
      border-radius: 10px;
      background: var(--group);
      overflow: hidden;
    }
    .method { font: 600 11px ui-monospace, "SF Mono", Menlo, monospace; color: var(--secondary); }
    .target { flex: 1; min-width: 0; font-weight: 600; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .tabs-bar { display: flex; align-items: center; gap: 12px; padding: 10px 16px; border-bottom: 1px solid var(--separator); }
    .tabs-total { margin-left: auto; font-size: 11px; color: var(--secondary); white-space: nowrap; }
    .entries { flex: 1; overflow-y: auto; padding: 16px; }
    .entry + .entry { margin-top: 14px; }
    .source { display: flex; align-items: center; gap: 6px; font-size: 12px; }
    .source + .source { margin-top: 4px; }
    .message { flex: 1; min-width: 0; overflow-wrap: anywhere; }
    .code { font: 12px ui-monospace, "SF Mono", Menlo, monospace; }
    .time { font-size: 11px; color: var(--secondary); white-space: nowrap; }
    .time.slow { color: var(--red-text); font-weight: 600; }
    .member { display: flex; align-items: center; gap: 6px; padding: 6px 0 0; margin-top: 6px; border-top: 1px solid var(--separator); }
    .member-sql { flex: 1; min-width: 0; }
    .member .time { flex: none; font-family: -apple-system, BlinkMacSystemFont, system-ui, sans-serif; }
    .hint { margin-top: 6px; font-size: 11px; color: var(--secondary); }
    .jump { flex: none; padding: 0; border: 0; background: none; color: var(--accent); font-size: 12px; white-space: nowrap; }
    .jump:hover { text-decoration: underline; }
    .source svg { width: 13px; height: 13px; color: var(--secondary); flex: none; }
    .source .link {
      min-width: 0;
      padding: 0;
      border: 0;
      background: none;
      overflow: hidden;
      text-overflow: ellipsis;
      white-space: nowrap;
      direction: rtl;
      text-align: left;
    }
    .source .label { font-weight: 600; white-space: nowrap; }
    .source .spacer { flex: 1; }
    .kind { font: 11px ui-monospace, "SF Mono", Menlo, monospace; color: var(--secondary); }
    .mark { flex: none; display: inline-flex; color: var(--accent); }
    .mark svg { width: 11px; height: 11px; }
    .tag svg { width: 10px; height: 10px; margin-right: 3px; vertical-align: -1px; }
    .link-data { flex: none; max-height: 280px; overflow-y: auto; padding: 16px; border-bottom: 1px solid var(--separator); }
    .link-data.only { flex: 1; max-height: none; border-bottom: 0; }
    .header-line { white-space: pre-wrap; overflow-wrap: anywhere; }
    .header-name { color: var(--secondary); }
    .hidden-value { font-style: italic; color: var(--secondary); }
    .call-line {
      display: flex;
      align-items: baseline;
      gap: 6px;
      width: 100%;
      padding: 1px 0;
      border: 0;
      background: none;
      font: inherit;
      text-align: left;
      cursor: default;
    }
    .call-address { flex: 1; min-width: 0; overflow-wrap: anywhere; }
    .call-status { flex: none; font-weight: 600; color: var(--secondary); }
    .call-status.green { color: var(--green-text); }
    .call-status.orange { color: var(--orange-text); }
    .call-status.red { color: var(--red-text); }
    .call-detail { margin-top: 6px; }
    .call-member { margin-left: 16px; }
    .call-detail > .entry + .entry { margin-top: 6px; }
    .call-detail .head-line { margin-top: 0; font-family: -apple-system, system-ui, sans-serif; }
    .call-detail .head-line + .head-line { margin-top: 2px; }
    .call-detail .head-value { white-space: normal; overflow-wrap: anywhere; }
    dialog {
      width: 360px;
      padding: 20px;
      border: 1px solid var(--separator);
      border-radius: 12px;
      background: var(--window);
      color: var(--label);
      box-shadow: 0 16px 40px rgba(0, 0, 0, 0.25);
    }
    dialog::backdrop { background: var(--dim); }
    dialog h2 { margin: 0 0 8px; font-size: 15px; font-weight: 600; }
    dialog p { margin: 0; font-size: 12px; color: var(--secondary); }
    .buttons { display: flex; justify-content: flex-end; gap: 8px; margin-top: 16px; }
    .danger { color: var(--red-text); }
    </style>
    </head>
    <body>
    <header class="bar">
      <div class="title-block">
        <h1>{{TITLE}}</h1>
        <p class="subtitle" id="subtitle"></p>
      </div>
      <nav class="segmented page-switch" aria-label="Pages">
        <a class="segment" href="/" aria-current="page">Dumps</a>
        <a class="segment" href="/logs" id="logs-link">Logs</a>
      </nav>
      <span class="bar-spacer"></span>
      <span class="live" id="live"><span class="live-dot"></span><span id="live-text">Connects to Nexus</span></span>
      <select class="control" id="filter" aria-label="Filter"></select>
      <button class="control" id="clear" type="button">Clear…</button>
    </header>
    <main>
      <div id="banners"></div>
      <section class="requests" id="requests" hidden>
        <div class="list" id="list" role="listbox" tabindex="0" aria-label="Requests"></div>
        <div class="detail" id="detail"></div>
      </section>
      <p class="empty-line" id="empty" hidden></p>
      <p class="footer" id="footer">Nexus keeps the newest {{REQUEST_LIMIT}} requests. A click on a file opens it in your editor. Test runs send nothing.</p>
    </main>
    <dialog id="confirm">
      <h2 id="confirm-title"></h2>
      <p>This removes their dumps, queries, HTTP calls, log lines and jobs. You cannot get them back.</p>
      <div class="buttons">
        <button class="control" id="confirm-cancel" type="button">Cancel</button>
        <button class="control danger" id="confirm-clear" type="button">Clear</button>
      </div>
    </dialog>
    <div class="toast" id="toast" role="status" hidden></div>
    <script nonce="{{NONCE}}">

    """#

    private static let logic = #"""
    // The texts and the marks of the queries and the HTTP calls. They follow DumpText, QueryMarks and
    // HTTPCallMarks in Swift, as the app and nexus dumps show them. This part uses no page.

    const slowMilliseconds = {{SLOW_MILLISECONDS}};
    const duplicateCount = {{DUPLICATE_COUNT}};
    const nPlusOneCount = {{N_PLUS_ONE_COUNT}};
    const slowCallMilliseconds = {{SLOW_CALL_MILLISECONDS}};
    const duplicateCallCount = {{DUPLICATE_CALL_COUNT}};
    const streamedAnswerText = "Nexus does not read a streamed answer, because your application would then lose its text. The time is the time until the answer began.";
    const kinds = ["dump", "query", "http", "log", "job"];
    const errorLevels = new Set(["error", "critical", "alert", "emergency"]);
    const phpErrorDetails = new Set(["PHP error", "PHP fatal error"]);

    // "184 ms", "1.3 s" or "1 min 5 s", as DumpedRequest.durationText.
    function durationText(seconds) {
      const milliseconds = Math.round(seconds * 1000);

      if (milliseconds < 1000) {
        return `${milliseconds} ms`;
      }

      const tenths = Math.round(seconds * 10) / 10;

      if (tenths < 60) {
        return `${tenths.toFixed(1)} s`;
      }

      const whole = Math.round(seconds);
      return `${Math.floor(whole / 60)} min ${whole % 60} s`;
    }

    // "0.84 ms", "9.6 ms", "142 ms" or "1.4 s", as DumpEntryText.milliseconds: a short time gets
    // more digits, without zeros at the end. The number format of Swift rounds a half to the even
    // digit. So the page does that too. locale is for the tests.
    function millisecondsText(milliseconds, locale = undefined) {
      if (Math.round(milliseconds) >= 1000) {
        return durationText(milliseconds / 1000);
      }

      const digits = milliseconds < 1 ? 2 : (milliseconds < 100 ? 1 : 0);
      const format = new Intl.NumberFormat(locale, { maximumFractionDigits: digits, useGrouping: false, roundingMode: "halfEven" });
      return `${format.format(milliseconds)} ms`;
    }

    // DumpedRequest.displayMethod: JOB, CRON or ACTION for a job of a worker.
    function displayMethod(request) {
      switch (request.kind) {
        case "command": return "CLI";
        case "job": return { cron: "CRON", action: "ACTION" }[request.job?.system] ?? "JOB";
        default: return request.method ?? "";
      }
    }

    // A job has no title of a method. Its name is the title.
    function titleText(request) {
      return request.kind === "job" ? request.target : `${displayMethod(request)} ${request.target}`;
    }

    // DumpedRequest.statusText: a failed job gives its try.
    function statusText(request) {
      switch (request.kind) {
        case "command": return request.exitCode == null ? null : `exit ${request.exitCode}`;
        case "job": return outcomeText(request.job ?? {});
        default: return request.status == null ? null : String(request.status);
      }
    }

    // JobRun.tryText: "try 3 of 3", or "try 3" without a maximum.
    function tryText(job) {
      return job.attempt == null ? null : `try ${job.attempt}${job.maxTries == null ? "" : ` of ${job.maxTries}`}`;
    }

    // JobRun.outcomeText: "done", "released", or the try of a failed job.
    function outcomeText(job) {
      if (!job.outcome) {
        return null;
      }

      return job.outcome === "failed" ? (tryText(job) ?? job.outcome) : job.outcome;
    }

    // DumpBlock.isShown: a block shows only while a kind that it stops is switched on. A prepend
    // file of the site stops each kind.
    function blockIsShown(block, settings) {
      switch (block.reason) {
        case "var_dumper_format": return settings.catchDumps === true;
        case "savequeries": return settings.catchQueries === true;
        default: return [settings.catchDumps, settings.catchQueries, settings.catchLogs, settings.catchJobs, settings.catchHTTP].includes(true);
      }
    }

    // DumpBlock.title and DumpBlock.message, the texts of the approved design.
    function blockTitle(block) {
      switch (block.reason) {
        case "var_dumper_format": return `Nexus cannot catch the dumps of ${block.host}`;
        case "savequeries": return `Nexus cannot catch the queries of ${block.host}`;
        default: return `Nexus cannot catch anything from ${block.host}`;
      }
    }

    function blockMessage(block) {
      const source = (placeOfTheSetting) => block.file == null ? `${placeOfTheSetting} for ${block.host}` : `The ${block.file.split("/").pop()} of ${block.host}`;

      switch (block.reason) {
        case "var_dumper_format": return `${source("The environment of PHP")} sets VAR_DUMPER_FORMAT. Remove this key to see its dumps here.`;
        case "savequeries": return `${source("The wp-config.php")} sets SAVEQUERIES to false. Remove this line to see its queries here.`;
        default: return `${source("A .user.ini")} sets its own prepend file. PHP then runs that file and not the file of Nexus.`;
      }
    }

    function kindCount(request, kind) {
      switch (kind) {
        case "dump": return request.dumpCount ?? 0;
        case "query": return request.queryCount ?? 0;
        case "http": return request.httpCount ?? 0;
        case "log": return request.logCount ?? 0;
        default: return request.jobCount ?? 0;
      }
    }

    // At most two counts, so the status and the time fit in the row of the list. The tabs show the
    // other counts.
    function countTexts(request) {
      const nouns = { dump: ["dump", "dumps"], query: ["query", "queries"], http: ["HTTP call", "HTTP calls"], log: ["log line", "log lines"] };
      return Object.keys(nouns).filter((kind) => kindCount(request, kind) > 0).slice(0, 2).map((kind) => count(kindCount(request, kind), ...nouns[kind]));
    }

    // The info line of a request in the list, as DumpEntryText.summary: "3 dumps · 24 queries · 200 ·
    // 184 ms". A job starts with its outcome: "done · 4 queries · 220 ms". A failed job has the tag
    // failed and starts with its try.
    function summary(request) {
      const duration = request.duration == null ? null : durationText(request.duration);
      const counts = countTexts(request);

      if (request.kind !== "job") {
        return [...counts, statusText(request), duration].filter(Boolean).join(" · ");
      }

      const job = request.job ?? {};
      const start = job.outcome === "failed" ? tryText(job) : outcomeText(job);
      return [start, ...counts, duration].filter(Boolean).join(" · ");
    }

    // The Status line of a job: "Done · 220 ms" or "Failed on try 3 of 3 · 1.4 s".
    function jobStatusText(request) {
      const job = request.job ?? {};

      if (!job.outcome) {
        return null;
      }

      const failed = tryText(job) == null ? "Failed" : `Failed on ${tryText(job)}`;
      const word = job.outcome === "failed" ? failed : job.outcome[0].toUpperCase() + job.outcome.slice(1);
      return [word, request.duration == null ? null : durationText(request.duration)].filter(Boolean).join(" · ");
    }

    // The kinds that the request has, in the order of the tabs.
    function presentKinds(request) {
      return kinds.filter((kind) => kindCount(request, kind) > 0);
    }

    // The tabs of a request, as DumpEntryTab.tabs. A request with only dumps has no tabs.
    function requestTabs(request) {
      const present = presentKinds(request);
      return present.every((kind) => kind === "dump") ? [] : present;
    }

    // The texts of a request through a public link (group 4, 4f). They follow LinkRequestText.

    const bufferedBodyLimit = {{BUFFERED_BODY_LIMIT}};

    function linkFilterLabel(host, linkCount) {
      return linkCount > 1 ? `Public link of ${host}` : "Public link";
    }

    // "412 bytes", "1.2 KB" or "3.4 MB". 1000 bytes are 1 KB. A half rounds up, as in Swift.
    function sizeText(bytes, locale = undefined) {
      if (bytes < 1000) {
        return count(bytes, "byte");
      }

      const format = new Intl.NumberFormat(locale, { maximumFractionDigits: 1, useGrouping: false });
      const kilobytes = Math.floor((bytes + 50) / 100);

      if (kilobytes < 10000) {
        return `${format.format(kilobytes / 10)} KB`;
      }

      return `${format.format(Math.floor((bytes + 50000) / 100000) / 10)} MB`;
    }

    // The note under the body, or null when the body shows in full.
    function bodyNote(body, bytes, cut, locale = undefined) {
      if (body) {
        return cut ? "Nexus keeps only the first 64 KB of this body." : null;
      }

      if (!(bytes > 0)) {
        return "This request has no body.";
      }

      if (bytes > bufferedBodyLimit) {
        return `Nexus did not keep this body of ${sizeText(bytes, locale)}, because it is larger than 1 MB.`;
      }

      return `This body of ${sizeText(bytes, locale)} is not text. So Nexus does not show it.`;
    }

    // The JSON of a body with an indent of 2 spaces for each level. The keys keep their order and
    // each value keeps its text. null when the text is not one JSON value.
    function indentJSON(text) {
      try {
        JSON.parse(text);
      } catch {
        return null;
      }

      const spaces = " \t\n\r";
      let output = "";
      let depth = 0;
      let inString = false;
      let escaped = false;
      const lineBreak = () => `\n${"  ".repeat(depth)}`;

      for (let index = 0; index < text.length; index += 1) {
        const character = text[index];

        if (inString) {
          output += character;

          if (escaped) {
            escaped = false;
          } else if (character === "\\") {
            escaped = true;
          } else if (character === "\"") {
            inString = false;
          }

          continue;
        }

        switch (character) {
          case "\"":
            inString = true;
            output += character;
            break;
          case "{":
          case "[": {
            const close = character === "{" ? "}" : "]";
            let next = index + 1;

            while (next < text.length && spaces.includes(text[next])) {
              next += 1;
            }

            if (text[next] === close) {
              output += character + close;
              index = next;
              break;
            }

            depth += 1;
            output += character + lineBreak();
            break;
          }
          case "}":
          case "]":
            depth -= 1;
            output += lineBreak() + character;
            break;
          case ",":
            output += character + lineBreak();
            break;
          case ":":
            output += ": ";
            break;
          default:
            if (!spaces.includes(character)) {
              output += character;
            }
        }
      }

      return output;
    }

    // The indented JSON when the text starts with { or [ and is JSON, else the text itself.
    function shownBody(text) {
      const first = text.replace(/^[ \t\n\r]+/, "")[0];
      return first === "{" || first === "[" ? (indentJSON(text) ?? text) : text;
    }

    function entryKind(entry) {
      return entry.kind === "dd" ? "dump" : entry.kind;
    }

    function entryID(entry) {
      return `${entry.requestID}-${entry.seq}`;
    }

    // CaughtDump.isError: a log line of the level error or higher, or a PHP error.
    function isError(entry) {
      return entry.kind === "log" && (errorLevels.has((entry.label ?? "").toLowerCase()) || phpErrorDetails.has(entry.detail));
    }

    // The color of the tag of a log line or a job row, as DumpEntryText.tone: red for an error and
    // for a sync job that failed, orange for a warning, the accent for a queued job and gray for
    // the rest.
    function tone(entry) {
      if (entry.kind === "log") {
        return isError(entry) ? "red" : ((entry.label ?? "").toLowerCase() === "warning" ? "warning" : "gray");
      }

      if (entry.kind !== "job") {
        return "gray";
      }

      return { queued: "accent", failed: "red" }[entry.label] ?? "gray";
    }

    // CaughtDump.ranInRequest: a sync job, also one that failed. Its ms is the time of that run.
    function ranInRequest(entry) {
      return entry.kind === "job" && (entry.label === "sync" || entry.label === "failed");
    }

    function nPlusOneHint(number, laravel) {
      const hint = `This line runs the same query ${number} times with other values. One query for all values is faster.`;
      return laravel ? `${hint} In Laravel, load the relation with with().` : hint;
    }

    function droppedText(number) {
      return `Nexus did not keep ${count(number, "more query", "more queries")}.`;
    }

    // DumpEntryText.droppedCalls.
    function droppedCallsText(number) {
      return `Nexus did not keep ${count(number, "more call")}.`;
    }

    // DumpEntryText.text: a tree as text in the way of CliDumper, for the copy button of a log line.
    function treeText(node, depth = 0) {
      const indent = "  ".repeat(depth);
      const key = displayKey(node);
      const start = indent + (key === null ? "" : (node.access == null ? `${key} => ` : `${key}: `));
      const children = node.refersTo == null ? (node.children ?? []) : [];
      const cut = node.cut == null || node.cut === 0 ? null : node.cut;
      const leftOut = cut === null ? null : (cut < 0 ? "…" : `…${cut}`);

      switch (node.kind) {
        case "string":
          return [`${start}"${node.value ?? ""}"${leftOut ?? ""}`];
        case "array":
        case "object":
        case "resource": {
          const [head, open, close] = node.kind === "object"
            ? [node.class ?? "object", node.ref == null ? "{" : `{#${node.ref}`, "}"]
            : (node.kind === "resource" ? [`${node.class ?? "unknown"} resource${node.ref == null ? "" : ` @${node.ref}`}`, "{", "}"] : [`array:${node.count ?? node.children?.length ?? 0}`, "[", "]"]);

          if (children.length === 0) {
            const inside = leftOut === null ? "" : ` ${leftOut}`;
            return [open === "[" && (node.count ?? 0) === 0 ? `${start}[]` : `${start}${head} ${open}${inside}${close}`];
          }

          return [`${start}${head} ${open}`, ...children.flatMap((child) => treeText(child, depth + 1)), ...(leftOut === null ? [] : [`${indent}  ${leftOut}`]), `${indent}${close}`];
        }
        case "label":
          return [`${start}${node.value ?? ""}`];
        case "null":
        case "bool":
        case "int":
        case "float":
          return [`${start}${node.value ?? node.kind}`];
        default:
          return [`${start}${node.value ?? ""}`];
      }
    }

    // QueryMarks.pattern: the SQL with a ? for each string and number literal. The steps follow
    // the bytes of the Swift code. A character outside ASCII counts as a part of a name there.
    // A code unit of JavaScript above 0x7f gives the same answer.

    function isDigit(code) {
      return code >= 48 && code <= 57;
    }

    function isWordCode(code) {
      if (isDigit(code) || code === 95 || code === 36 || code >= 0x80) {
        return true;
      }

      const lower = code | 0x20;
      return lower >= 97 && lower <= 122;
    }

    // The index after the closing quote. A text without its closing quote ends at the end.
    function endOfQuote(text, quote, start) {
      let index = start + 1;

      while (index < text.length) {
        const code = text.charCodeAt(index);

        if (code === 92 && quote !== 96) {
          index += 2;
          continue;
        }

        if (code !== quote) {
          index += 1;
          continue;
        }

        if (index + 1 < text.length && text.charCodeAt(index + 1) === quote) {
          index += 2;
          continue;
        }

        return index + 1;
      }

      return text.length;
    }

    function endOfNumber(text, start) {
      let index = start;

      while (index < text.length && isDigit(text.charCodeAt(index))) {
        index += 1;
      }

      if (!(index + 1 < text.length && text.charCodeAt(index) === 46 && isDigit(text.charCodeAt(index + 1)))) {
        return index;
      }

      index += 1;

      while (index < text.length && isDigit(text.charCodeAt(index))) {
        index += 1;
      }

      return index;
    }

    function sqlPattern(sql) {
      const parts = [];
      let index = 0;

      while (index < sql.length) {
        const code = sql.charCodeAt(index);

        if (code === 39 || code === 34) {
          index = endOfQuote(sql, code, index);
          parts.push("?");
          continue;
        }

        if (code === 96) {
          const end = endOfQuote(sql, code, index);
          parts.push(sql.slice(index, end));
          index = end;
          continue;
        }

        if (!isDigit(code) || (index > 0 && isWordCode(sql.charCodeAt(index - 1)))) {
          parts.push(sql[index]);
          index += 1;
          continue;
        }

        const end = endOfNumber(sql, index);

        if (end < sql.length && isWordCode(sql.charCodeAt(end))) {
          parts.push(sql.slice(index, end));
          index = end;
          continue;
        }

        parts.push("?");
        index = end;
      }

      return parts.join("");
    }

    function queryPattern(query) {
      return query.pattern ?? sqlPattern(query.text);
    }

    function sourceKey(query) {
      return JSON.stringify([queryPattern(query), query.file ?? null, query.line ?? null]);
    }

    // QueryMarks.reads: only a select can be N+1.
    function reads(sql) {
      return sql.replace(/^[\s(]+/, "").slice(0, 6).toLowerCase() === "select";
    }

    // QueryMarks: slow, duplicate (the same text two times or more) and N+1 (one line of code ran
    // the same select pattern 5 times or more, with other texts). Gives the marks by the id of the
    // query, in the order n_plus_one, duplicate, slow. A query without marks has no key.
    function queryMarks(entries) {
      const queries = entries.filter((entry) => entry.kind === "query").map((query) => ({ query, source: sourceKey(query) }));
      const textCounts = new Map();
      const sources = new Map();

      for (const { query, source } of queries) {
        textCounts.set(query.text, (textCounts.get(query.text) ?? 0) + 1);
        const group = sources.get(source) ?? { count: 0, texts: new Set() };
        group.count += 1;
        group.texts.add(query.text);
        sources.set(source, group);
      }

      const marks = new Map();

      for (const { query, source } of queries) {
        const group = sources.get(source);
        const own = [];

        if (reads(query.text) && group.count >= nPlusOneCount && group.texts.size > 1) {
          own.push("n_plus_one");
        }

        if (textCounts.get(query.text) >= duplicateCount) {
          own.push("duplicate");
        }

        if ((query.ms ?? 0) >= slowMilliseconds) {
          own.push("slow");
        }

        if (own.length > 0) {
          marks.set(entryID(query), own);
        }
      }

      return marks;
    }

    // The rows of the Queries tab, as QueryRow.rows of the app. The queries of an N+1 line show as
    // one group, and so do the queries with the same text. A query that is both goes into the N+1
    // group. A group shows at the place of its first query. A group of one query is a single row.
    // A row has its queries, its tags, its time, its SQL and the hint of an N+1 group.
    function queryRows(entries) {
      const queries = entries.filter((entry) => entry.kind === "query");
      const marks = queryMarks(queries);
      const marksOf = (query) => marks.get(entryID(query)) ?? [];
      const groups = new Map();
      const rows = [];

      for (const query of queries) {
        const own = marksOf(query);
        const mark = own.includes("n_plus_one") ? "n_plus_one" : (own.includes("duplicate") ? "duplicate" : null);

        if (mark === null) {
          rows.push({ mark: null, queries: [query] });
          continue;
        }

        const key = mark === "n_plus_one" ? `n ${sourceKey(query)}` : `d ${query.text}`;

        if (!groups.has(key)) {
          groups.set(key, { mark, queries: [] });
          rows.push(groups.get(key));
        }

        groups.get(key).queries.push(query);
      }

      return rows.map((row) => {
        const first = row.queries[0];
        const slow = row.queries.some((query) => marksOf(query).includes("slow"));

        if (row.queries.length === 1) {
          const tags = [marksOf(first).includes("duplicate") ? "duplicate" : null, slow ? "slow" : null].filter(Boolean);
          return { mark: null, queries: row.queries, tags, slow, milliseconds: first.ms ?? null, hint: null, text: first.text };
        }

        const tags = [`${row.mark === "n_plus_one" ? "N+1" : "duplicate"} · ${row.queries.length}×`, ...(slow ? ["slow"] : [])];
        const milliseconds = row.queries.reduce((total, query) => total + (query.ms ?? 0), 0);
        const hint = row.mark === "n_plus_one" ? nPlusOneHint(row.queries.length, first.pattern != null) : null;
        const text = row.mark === "n_plus_one" ? queryPattern(first) : first.text;
        return { mark: row.mark, queries: row.queries, tags, slow, milliseconds, hint, text };
      });
    }

    // HTTPCallStatus: the status as a number, or null for a call without an answer.
    function callStatus(call) {
      return /^[0-9]+$/.test(call.detail ?? "") ? Number(call.detail) : null;
    }

    function callFailed(call) {
      return call.detail === "no answer" || callStatus(call) >= 400;
    }

    // HTTPCallStatus.tone: the color of the status.
    function callTone(call) {
      const status = callStatus(call);

      if (call.detail === "no answer" || status >= 500) {
        return "red";
      }

      if (status >= 400) {
        return "orange";
      }

      return status >= 200 && status < 300 ? "green" : "gray";
    }

    // Two addresses with another secret show the same text. PHP then gives each its own mark in ref.
    function calledAddress(call) {
      return JSON.stringify([call.text, call.ref ?? null]);
    }

    // HTTPCallMarks: failed, duplicate (the same address with GET two times or more) and slow. Gives
    // the marks by the id of the call. A call without marks has no key.
    function callMarks(entries) {
      const calls = entries.filter((entry) => entry.kind === "http");
      const addressCounts = new Map();

      for (const call of calls.filter((call) => call.label === "GET")) {
        addressCounts.set(calledAddress(call), (addressCounts.get(calledAddress(call)) ?? 0) + 1);
      }

      const marks = new Map();

      for (const call of calls) {
        const own = [];

        if (callFailed(call)) {
          own.push("failed");
        }

        if (call.label === "GET" && addressCounts.get(calledAddress(call)) >= duplicateCallCount) {
          own.push("duplicate");
        }

        if ((call.ms ?? 0) >= slowCallMilliseconds) {
          own.push("slow");
        }

        if (own.length > 0) {
          marks.set(entryID(call), own);
        }
      }

      return marks;
    }

    // The rows of the HTTP calls tab, as HTTPCallRow.rows of the app. The duplicate calls of one
    // address show as one row at the place of the first of them. shown is the call whose status the
    // row shows: the first failed call, or else the first call. milliseconds is null when no call of
    // the row has a time.
    function callRows(entries) {
      const calls = entries.filter((entry) => entry.kind === "http");
      const marks = callMarks(calls);
      const marksOf = (call) => marks.get(entryID(call)) ?? [];
      const groups = new Map();
      const rows = [];

      for (const call of calls) {
        if (marksOf(call).includes("duplicate") && groups.has(calledAddress(call))) {
          groups.get(calledAddress(call)).push(call);
          continue;
        }

        const row = [call];
        rows.push(row);

        if (marksOf(call).includes("duplicate")) {
          groups.set(calledAddress(call), row);
        }
      }

      return rows.map((row) => {
        const has = (mark) => row.some((call) => marksOf(call).includes(mark));
        const times = row.map((call) => call.ms).filter((time) => time != null);
        const tags = [has("failed") ? "failed" : null, has("duplicate") ? `duplicate · ${row.length}×` : null, has("slow") ? "slow" : null].filter(Boolean);
        const milliseconds = times.length === 0 ? null : times.reduce((total, time) => total + time, 0);
        return { calls: row, tags, slow: has("slow"), shown: row.find(callFailed) ?? row[0], milliseconds };
      });
    }

    // HTTPCallData: the headers and the bodies of a call. A key with a value of another type counts as
    // left out. null when the text of the call is missing or broken.
    function callData(call) {
      const data = parsedTree(call.tree);

      if (data === null || typeof data !== "object" || Array.isArray(data)) {
        return null;
      }

      const valueOf = (key, type) => typeof data[key] === type ? data[key] : null;
      const isPair = (header) => Array.isArray(header) && typeof header[0] === "string" && (header[1] == null || typeof header[1] === "string");
      const headers = data.requestHeaders;

      return {
        requestHeaders: Array.isArray(headers) && headers.every(isPair) ? headers.map(([name, value]) => ({ name, value: value ?? null })) : [],
        requestBody: valueOf("requestBody", "string"),
        requestBytes: valueOf("requestBytes", "number"),
        requestCut: data.requestCut === true,
        reason: valueOf("reason", "string"),
        type: valueOf("type", "string"),
        bytes: valueOf("bytes", "number"),
        body: valueOf("body", "string"),
        cut: data.cut === true,
        streamed: data.streamed === true,
        error: valueOf("error", "string"),
        finalAddress: valueOf("finalAddress", "string"),
      };
    }

    // HTTPCallText.answerLines: the lines of the section "Answer", each with its key and its value. A
    // failed connection shows its reason, and a redirected call the address that gave the answer.
    function callAnswerLines(call, data, locale = undefined) {
      const lines = [
        ["Status", call.detail ? [call.detail, data?.reason].filter(Boolean).join(" ") : null],
        ["Reason", data?.error],
        ["Address", data?.finalAddress],
        ["Type", data?.type],
        ["Size", data?.bytes == null ? null : sizeText(data.bytes, locale)],
      ];

      return lines.filter(([, value]) => value);
    }

    // HTTPCallText.hasAnswer.
    function callHasAnswer(call) {
      return call.detail !== "no answer" && call.detail !== "not awaited";
    }

    // HTTPCallText.hasData.
    function callHasData(data) {
      return Boolean(data.requestBody) || data.requestBytes > 0;
    }

    // HTTPCallText.hint: why a part of the call is missing, or null.
    function callHint(call, data) {
      if (!data) {
        return "Nexus has no headers and no data of this call.";
      }

      if (call.detail === "no answer") {
        const reason = data.error || "This call did not get a complete answer. Nexus does not know the reason.";
        return data.finalAddress ? `${reason} The last address: ${data.finalAddress}` : reason;
      }

      if (call.detail === "not awaited") {
        return "The site did not wait for the answer. So Nexus has no status and no time of this call.";
      }

      return data.streamed ? streamedAnswerText : null;
    }

    // HTTPCallText.dataNote and HTTPCallText.answerNote: the note under a body, or null when the body
    // shows in full.
    function callDataNote(data, locale = undefined) {
      return callBodyNote(data.requestBody, data.requestBytes, data.requestCut, "This call has no data.", locale);
    }

    function callAnswerNote(data, locale = undefined) {
      return data.streamed ? streamedAnswerText : callBodyNote(data.body, data.bytes, data.cut, "This answer has no data.", locale);
    }

    function callBodyNote(body, bytes, cut, without, locale) {
      if (body) {
        return bodyNote(body, bytes, cut, locale);
      }

      return bytes > 0 ? `Nexus did not keep this body of ${sizeText(bytes, locale)}, because it is not plain text.` : without;
    }

    """#

    private static let interface = #"""
    const token = document.querySelector('meta[name="nexus-token"]').content;
    const state = {
      list: null,
      requests: [],
      filter: "",
      filterLabel: null,
      choices: "",
      openID: null,
      tab: null,
      dumps: [],
      dumpsVersion: 0,
      queryRows: { version: -1, rows: [] },
      jobsByUUID: new Map(),
      shownEntries: "",
      loadProblem: null,
      boxes: new Map(),
      rows: new Map(),
      loading: false,
      requestedLast: null,
      generation: 0,
      lostConnection: false,
      linkDetail: null,
      linkDetailID: null,
      linkProblem: null,
      linkVersion: 0,
    };

    // The footer names the limit of a public link while the filter shows a link (group 4, 4f).
    const defaultFooter = document.getElementById("footer").textContent;
    const linkFooter = "Nexus keeps the newest {{LINK_REQUEST_LIMIT}} requests of each public link. It deletes them when the link ends.";

    const timeFormat = new Intl.DateTimeFormat(undefined, { hour: "numeric", minute: "2-digit" });
    const secondsFormat = new Intl.DateTimeFormat(undefined, { hour: "numeric", minute: "2-digit", second: "2-digit" });
    const dayFormat = new Intl.DateTimeFormat(undefined, { day: "numeric", month: "short" });
    const dateFormat = new Intl.DateTimeFormat(undefined, { day: "numeric", month: "short", year: "numeric" });

    // A request and a block both have a site and a workspace.
    function placeKey(place) {
      return JSON.stringify([place.site ?? null, place.workspace ?? null]);
    }

    function placeOfKey(key) {
      const [site, workspace] = JSON.parse(key);
      return { site, workspace };
    }

    function resultText(request) {
      const parts = [statusText(request), request.duration == null ? null : durationText(request.duration)].filter(Boolean);
      return parts.length ? parts.join(" · ") : null;
    }

    function daysAgo(date) {
      const start = (day) => new Date(day.getFullYear(), day.getMonth(), day.getDate()).getTime();
      return Math.round((start(new Date()) - start(date)) / 86400000);
    }

    function listTime(milliseconds) {
      const date = new Date(milliseconds);

      switch (daysAgo(date)) {
        case 0: return timeFormat.format(date);
        case 1: return "Yesterday";
        default: return dayFormat.format(date);
      }
    }

    function fullTime(milliseconds) {
      const date = new Date(milliseconds);
      const time = secondsFormat.format(date);

      switch (daysAgo(date)) {
        case 0: return `Today at ${time}`;
        case 1: return `Yesterday at ${time}`;
        default: return `${dateFormat.format(date)} at ${time}`;
      }
    }

    // The browser sends a GET without a body. So only the page of a GET request opens again.
    function pageURL(request) {
      if (request.kind !== "http" || request.method !== "GET" || !request.url) {
        return null;
      }

      try {
        const url = new URL(request.url);
        return url.protocol === "http:" || url.protocol === "https:" ? url.href : null;
      } catch {
        return null;
      }
    }

    function shortPath(file, projectFolder) {
      if (projectFolder && file.startsWith(`${projectFolder}/`)) {
        return file.slice(projectFolder.length + 1);
      }

      return file;
    }

    // The change itself comes back as an event, as it reaches the app.
    async function post(path, body) {
      try {
        const response = await fetch(path, {
          method: "POST",
          headers: { "Content-Type": "application/json", "X-Nexus-Token": token },
          body: JSON.stringify(body),
        });

        if (!response.ok) {
          const answer = await response.json().catch(() => ({}));
          showToast(answer.message ?? "Nexus did not do this.");
        }
      } catch {
        showToast("Nexus does not answer. Is Nexus running?");
      }
    }

    // The list and the changes

    // nexusd gives each setting, also the defaults of a setting that its file does not have.
    function catchesAnything() {
      const settings = state.list?.settings ?? {};
      return settings.catchDumps || settings.catchQueries || settings.catchLogs || settings.catchJobs || settings.catchHTTP;
    }

    // The list of a public link shows also without a Catch switch. The option of the link decides
    // (group 4, 4f).
    function showsList() {
      return Boolean(catchesAnything() || linkHosts().length > 0);
    }

    // The sorted local hosts of the links with a list and of the requests of a link in the list.
    function linkHosts() {
      const hosts = new Set(state.list?.linkHosts ?? []);

      for (const request of state.requests) {
        if (request.publicLink) {
          hosts.add(request.publicLink.host);
        }
      }

      return [...hosts].sort();
    }

    // A filter of a link has the key link:<host>. A key of a place is JSON. So the two never meet.
    function linkHostOfKey(key) {
      return key.startsWith("link:") ? key.slice(5) : null;
    }

    function visibleRequests() {
      if (!state.filter) {
        return state.requests;
      }

      const host = linkHostOfKey(state.filter);

      if (host !== null) {
        return state.requests.filter((request) => request.publicLink?.host === host);
      }

      return state.requests.filter((request) => placeKey(request) === state.filter);
    }

    function placeChoices() {
      const choices = new Map();

      for (const request of state.requests) {
        const key = placeKey(request);

        if (!choices.has(key)) {
          choices.set(key, { key, label: request.placeHost ?? "No site", hasSite: request.site != null });
        }
      }

      if (state.filter && linkHostOfKey(state.filter) === null && !choices.has(state.filter)) {
        choices.set(state.filter, { key: state.filter, label: state.filterLabel ?? "No site", hasSite: placeOfKey(state.filter).site != null });
      }

      return [...choices.values()].sort((first, second) => {
        if (first.hasSite !== second.hasSite) {
          return first.hasSite ? -1 : 1;
        }

        return first.label.localeCompare(second.label, undefined, { numeric: true });
      });
    }

    // One choice for each link. The link of the filter keeps its choice also after its end.
    function linkChoices() {
      const hosts = new Set(linkHosts());
      const filterHost = linkHostOfKey(state.filter);

      if (filterHost !== null) {
        hosts.add(filterHost);
      }

      const sorted = [...hosts].sort();
      return sorted.map((host) => ({ key: `link:${host}`, label: linkFilterLabel(host, sorted.length) }));
    }

    function applyList(list) {
      state.list = list;
      state.requests = list.requests;
      listChanged();
    }

    // The same steps as DumpChange.apply in Nexus.
    function applyChange(change) {
      if (change.cleared) {
        state.requests = [];
      }

      const gone = new Set(change.removed);
      state.requests = state.requests.filter((request) => !gone.has(request.id));

      for (const request of change.changed) {
        const index = state.requests.findIndex((known) => known.id === request.id);

        if (index >= 0) {
          state.requests[index] = request;
        } else {
          state.requests.unshift(request);
        }
      }

      removeDumps(change.removedDumps ?? []);
      listChanged();
    }

    // A load that started before the removal can bring a removed dump back. So that load goes,
    // and the next load asks after the highest dump that stays.
    function removeDumps(numbers) {
      if (numbers.length === 0) {
        return;
      }

      const gone = new Set(numbers);
      setDumps(state.dumps.filter((dump) => !gone.has(dump.number)));
      state.generation += 1;
      state.loading = false;
      state.requestedLast = null;
    }

    // The version tells the cached query rows that the entries changed.
    function setDumps(dumps) {
      state.dumps = dumps;
      state.dumpsVersion += 1;
    }

    // A released job runs again with the same uuid. The newest run comes first in the list. So a
    // job row links to that run.
    function indexJobs() {
      state.jobsByUUID = new Map();

      for (const request of state.requests) {
        const uuid = request.kind === "job" ? request.job?.uuid : null;

        if (uuid != null && !state.jobsByUUID.has(uuid)) {
          state.jobsByUUID.set(uuid, request);
        }
      }
    }

    function listChanged() {
      indexJobs();
      const visible = visibleRequests();

      if (!visible.some((request) => request.id === state.openID)) {
        openRequest(visible[0]?.id ?? null);
      }

      render();
      loadOpenDumps();
    }

    // The rendering

    function render() {
      renderHead();
      renderBanners();
      renderFilter();
      renderList();
      renderDetailHead();
    }

    function renderHead() {
      const visible = visibleRequests();
      const listShows = showsList() && visible.length > 0;

      $("subtitle").textContent = state.list ? subtitleText(visible) : "";
      $("clear").disabled = !listShows;
      $("filter").disabled = !showsList();
      $("requests").hidden = !listShows;
      $("empty").hidden = listShows || !state.list;
      $("empty").textContent = listShows ? "" : emptyText();
      $("footer").textContent = linkHostOfKey(state.filter) === null ? defaultFooter : linkFooter;
      $("logs-link").href = logsPageURL();
    }

    // The switch to the logs opens the logs of the site of the filter.
    function logsPageURL() {
      if (!state.filter || linkHostOfKey(state.filter) !== null || placeOfKey(state.filter).site == null || !state.filterLabel) {
        return "/logs";
      }

      return `/logs?${new URLSearchParams({ place: state.filterLabel })}`;
    }

    function subtitleText(visible) {
      if (!showsList()) {
        return "All Catch switches are off";
      }

      if (visible.length === 0) {
        return state.list.loaded ? "No requests" : "Nexus loads the requests";
      }

      const dumps = visible.reduce((total, request) => total + request.dumpCount, 0);
      return dumps > 0 ? `${count(visible.length, "request")} with ${count(dumps, "dump")}` : count(visible.length, "request");
    }

    function emptyText() {
      if (!showsList()) {
        return "Turn on Catch dumps, Catch queries, Catch HTTP calls, Catch log lines or Catch queue jobs in Nexus to see them here.";
      }

      if (state.list && !state.list.loaded) {
        return "Nexus loads the requests of its last run.";
      }

      const host = linkHostOfKey(state.filter);

      if (host !== null) {
        return `No request came through the public link of ${host} yet.`;
      }

      if (state.filter) {
        return `Nexus has no requests of ${state.filterLabel ?? "No site"}.`;
      }

      return "No dumps yet. Add dump($value) to the code of a site and open the page.";
    }

    function banner(title, message) {
      const box = element("div", "banner");
      const sign = element("span", "banner-icon");
      sign.append(icon("warning"));
      const text = element("div", "banner-text");
      text.append(element("div", "banner-title", title), element("div", "banner-message", message));
      box.append(sign, text);
      return box;
    }

    // A block of an older nexusd has no place. It shows only without a filter, as in the app.
    function renderBanners() {
      const banners = [];

      if (state.list && catchesAnything()) {
        if (state.list.problem) {
          banners.push(banner("The dump viewer has a problem", state.list.problem));
        }

        for (const block of state.list.blocked ?? []) {
          if (!blockIsShown(block, state.list.settings)) {
            continue;
          }

          if (state.filter && (!block.place || placeKey(block.place) !== state.filter)) {
            continue;
          }

          banners.push(banner(blockTitle(block), blockMessage(block)));
        }
      }

      $("banners").replaceChildren(...banners);
    }

    // The options change only with the places and the links. So an open menu stays open while dumps
    // arrive. A line separates the links from the places.
    function renderFilter() {
      const choices = placeChoices();
      const links = linkChoices();
      const key = JSON.stringify([choices, links]);
      const select = $("filter");

      if (key !== state.choices) {
        state.choices = key;
        const linkOptions = links.length === 0 ? [] : [document.createElement("hr"), ...links.map((choice) => new Option(choice.label, choice.key))];
        select.replaceChildren(new Option("All sites and workspaces", ""), ...choices.map((choice) => new Option(choice.label, choice.key)), ...linkOptions);
      }

      select.value = state.filter;
    }

    // A row is made again only when its request or its selection changed.
    function renderList() {
      const rows = visibleRequests().map((request) => {
        const selected = request.id === state.openID;
        const signature = `${selected} ${JSON.stringify(request)}`;
        const cached = state.rows.get(request.id);

        if (cached?.signature === signature) {
          return cached.row;
        }

        const row = requestRow(request, selected);
        state.rows.set(request.id, { signature, row });
        return row;
      });

      const known = new Set(state.requests.map((request) => request.id));

      for (const id of state.rows.keys()) {
        if (!known.has(id)) {
          state.rows.delete(id);
        }
      }

      show($("list"), rows);
    }

    function requestRow(request, selected) {
      const row = element("div", selected ? "row selected" : "row");
      row.setAttribute("role", "option");
      row.setAttribute("aria-selected", String(selected));
      row.setAttribute("aria-label", `${displayMethod(request)} ${request.target}, ${summary(request)}`);
      row.dataset.id = request.id;

      const top = element("div", "row-line");

      if (request.publicLink) {
        top.append(linkMark(request.publicLink.host));
      }

      top.append(element("span", "method", displayMethod(request)), element("span", "target", request.target), element("span", "small", listTime(request.started)));

      const bottom = element("div", "row-line");
      bottom.append(element("span", "small summary", summary(request)));

      if (request.marks?.includes("n_plus_one")) {
        const tag = element("span", "tag warning", "N+1");
        tag.title = "A line of code in this request runs the same query many times with other values.";
        bottom.append(tag);
      }

      if (request.hasDD) {
        const tag = element("span", "tag warning", "dd()");
        tag.title = "This request called dd(). PHP stopped there.";
        bottom.append(tag);
      }

      if (request.job?.outcome === "failed") {
        bottom.append(element("span", "tag red mono", "failed"));
      }

      bottom.append(element("span", "tag", request.placeHost ?? "No site"));
      row.append(top, bottom);
      return row;
    }

    // The globe of a request through a public link, as in the design "Dumps Web Page · Public link".
    function linkMark(host) {
      const mark = element("span", "mark");
      mark.title = `This request came through the public link of ${host}.`;
      mark.append(icon("globe"));
      return mark;
    }

    function openRequestData() {
      return state.requests.find((request) => request.id === state.openID) ?? null;
    }

    function headLine(key, value, link) {
      const line = element("div", "head-line");
      line.append(element("span", "head-key", key));

      if (!link) {
        line.append(element("span", "head-value", value));
        return line;
      }

      const anchor = element("a", "head-value", value);
      anchor.href = link;
      anchor.target = "_blank";
      anchor.rel = "noopener noreferrer";
      anchor.title = `Open ${value} in the browser`;
      line.append(anchor);
      return line;
    }

    // A line that opens another request of the list.
    function requestLine(key, value, id) {
      const line = element("div", "head-line");
      const button = element("button", "head-value link", value);
      button.type = "button";
      button.title = `Show ${value}`;
      button.addEventListener("click", () => showRequest(id));
      line.append(element("span", "head-key", key), button);
      return line;
    }

    // The entries keep their own container while the request stays open.
    function renderDetailHead() {
      const request = openRequestData();
      const detail = $("detail");

      if (!request) {
        detail.dataset.id = "";
        detail.replaceChildren(element("p", "center", "Choose a request."));
        return;
      }

      if (detail.dataset.id !== request.id) {
        detail.dataset.id = request.id;
        detail.replaceChildren(element("div", "head"), element("div", "link-data"), element("div", "tabs-bar"), element("div", "entries"));
      }

      const title = element("div", "head-title");
      title.append(element("h2", null, titleText(request)));

      if (request.publicLink) {
        const tag = element("span", "tag");
        tag.title = `This request came through the public link of ${request.publicLink.host}.`;
        tag.append(icon("globe"), "Public link");
        title.append(tag);
      }

      title.append(element("span", "tag", request.placeHost ?? "No site"));
      title.append(iconButton("trash", "Remove this request and its entries", () => post("/api/remove-request", { id: request.id })));

      const lines = [title, ...(request.kind === "job" ? jobHeadLines(request) : headLines(request))];
      lines.push(headLine("Time", fullTime(request.started)));
      detail.querySelector(".head").replaceChildren(...lines);
      renderTabs(request);
    }

    function headLines(request) {
      const lines = [];

      if (request.url) {
        lines.push(headLine("URL", request.url, pageURL(request)));
      }

      if (request.kind === "command" && request.root) {
        lines.push(headLine("Folder", request.root));
      }

      const script = request.kind === "command" ? request.scriptFolders?.[0] : null;

      if (script && script !== request.root) {
        lines.push(headLine("Script", script));
      }

      const result = resultText(request);

      if (result) {
        lines.push(headLine("Status", result));
      }

      if (request.publicLink?.visitor) {
        lines.push(headLine("Visitor", request.publicLink.visitor));
      }

      return lines;
    }

    // Queue, Status, Worker and From, as the head of a job in the app.
    function jobHeadLines(request) {
      const job = request.job ?? {};
      const lines = [];
      const queue = [job.queue, job.connection].filter(Boolean).join(" · ");
      const status = jobStatusText(request);

      if (queue) {
        lines.push(headLine("Queue", queue));
      }

      if (status) {
        const line = headLine("Status", status);
        line.lastChild.classList.toggle("failed", job.outcome === "failed");
        lines.push(line);
      }

      if (job.command) {
        lines.push(headLine("Worker", job.command));
      }

      const from = state.requests.find((other) => other.id === job.queuedBy);

      if (from) {
        lines.push(requestLine("From", `${displayMethod(from)} ${from.target} at ${secondsFormat.format(new Date(from.started))}`, from.id));
      }

      return lines;
    }

    function currentTab(request) {
      const tabs = requestTabs(request);
      return tabs.includes(state.tab) ? state.tab : (tabs[0] ?? "dump");
    }

    // A request with only dumps has no tabs, as in the app.
    function renderTabs(request) {
      const bar = $("detail").querySelector(".tabs-bar");
      const present = requestTabs(request);
      bar.hidden = present.length === 0;

      if (bar.hidden) {
        bar.replaceChildren();
        return;
      }

      const selected = currentTab(request);
      const names = { dump: "Dumps", query: "Queries", http: "HTTP calls", log: "Log lines", job: "Jobs" };
      const tabs = element("div", "segmented");
      tabs.setAttribute("role", "tablist");

      for (const kind of present) {
        const tab = element("button", "segment", `${names[kind]} (${kindCount(request, kind)})`);
        tab.type = "button";
        tab.setAttribute("role", "tab");
        tab.setAttribute("aria-selected", String(kind === selected));
        tab.addEventListener("click", () => {
          state.tab = kind;
          renderTabs(request);
          renderDumps();
        });
        tabs.append(tab);
      }

      const parts = [tabs];
      const totals = { query: request.queryMilliseconds ?? 0, http: request.httpMilliseconds ?? 0 };

      if (totals[selected] != null) {
        parts.push(element("span", "tabs-total", `${millisecondsText(totals[selected])} in total`));
      }

      bar.replaceChildren(...parts);
    }

    // The From line of a job and the Ran at link of a job row open another request. The filter
    // goes when it hides that request.
    function showRequest(id) {
      if (!state.requests.some((request) => request.id === id)) {
        return;
      }

      if (!visibleRequests().some((request) => request.id === id)) {
        state.filter = "";
        state.filterLabel = null;
      }

      openRequest(id);
      listChanged();
      $("list").querySelector(".row.selected")?.scrollIntoView({ block: "nearest" });
    }

    // The dumps of the open request

    function openRequest(id) {
      if (id === state.openID) {
        return;
      }

      state.openID = id;
      state.tab = null;
      state.generation += 1;
      setDumps([]);
      state.loadProblem = null;
      state.loading = false;
      state.requestedLast = null;
      state.linkDetailID = null;
      state.linkDetail = null;
      state.linkProblem = null;
      state.linkVersion += 1;
    }

    // A second click on a request whose dumps or whose detail did not load tries again, as in the
    // app.
    function loadAgain() {
      if (state.linkProblem) {
        state.linkDetailID = null;
        state.linkProblem = null;
        loadLinkDetail();
      }

      if (!state.loadProblem) {
        return;
      }

      state.loadProblem = null;
      state.requestedLast = null;
      loadOpenDumps();
    }

    // The numbers of the store follow the order in which the dumps arrived. So the page asks for
    // the dumps after the highest number that it has, once for each lastNumber, as the app does.
    async function loadOpenDumps() {
      const request = openRequestData();

      if (!request) {
        return;
      }

      loadLinkDetail();
      const kept = state.dumps.filter((dump) => dump.number >= request.firstNumber);

      if (kept.length < state.dumps.length) {
        setDumps(kept);
      }

      renderDumps();

      if (state.loading) {
        return;
      }

      const highest = state.dumps.reduce((top, dump) => Math.max(top, dump.number), 0);

      if (!(request.lastNumber > highest) || request.lastNumber === state.requestedLast) {
        return;
      }

      const generation = state.generation;
      state.requestedLast = request.lastNumber;
      state.loading = true;
      renderDumps();
      let dumps = [];
      let problem = null;

      try {
        const response = await fetch(`/api/dumps?request=${encodeURIComponent(request.id)}&after=${highest}`);

        if (response.ok) {
          dumps = await response.json();
        } else {
          problem = (await response.json().catch(() => ({}))).message ?? "Nexus did not load the entries.";
        }
      } catch {
        problem = "Nexus does not answer. Is Nexus running?";
      }

      if (generation !== state.generation) {
        return;
      }

      const known = new Set(state.dumps.map((dump) => dump.number));
      setDumps([...state.dumps, ...dumps.filter((dump) => !known.has(dump.number))]);
      state.loadProblem = problem;
      state.loading = false;
      loadOpenDumps();
    }

    // The headers and the body of the open request of a link load once from nexusd. A failure shows
    // its message in the tab.
    async function loadLinkDetail() {
      const request = openRequestData();

      if (!request?.publicLink || state.linkDetailID === request.id) {
        return;
      }

      const id = request.id;
      state.linkDetailID = id;
      state.linkDetail = null;
      state.linkProblem = null;
      state.linkVersion += 1;
      let detail = null;
      let problem = null;

      try {
        const response = await fetch(`/api/link-request?id=${encodeURIComponent(id)}`);

        if (response.ok) {
          detail = await response.json();
        } else {
          problem = (await response.json().catch(() => ({}))).message ?? "Nexus did not load the request.";
        }
      } catch {
        problem = "Nexus does not answer. Is Nexus running?";
      }

      if (state.linkDetailID !== id) {
        return;
      }

      state.linkDetail = detail;
      state.linkProblem = problem;
      state.linkVersion += 1;
      renderDumps();
    }

    // Each box stays while its entries and its texts stay, also after a switch of the tab. So an
    // open node of a tree stays open. A group of queries gets a new box when it gets a query. Each
    // change of the list calls this. It does nothing when the entries, the tab, the end of the
    // request and the runs of its jobs stay the same.
    function renderDumps() {
      const container = $("detail").querySelector(".entries");
      const request = openRequestData();

      if (!container || !request) {
        return;
      }

      renderLinkData(request, container);
      const tab = currentTab(request);
      const runs = tab === "job" ? state.dumps.filter((entry) => entry.kind === "job").map((row) => runSignature(ranRequest(row))) : [];
      const shown = JSON.stringify([request.id, state.dumpsVersion, tab, request.droppedQueries ?? 0, request.droppedCalls ?? 0, state.loading, state.loadProblem, runs]);

      if (shown === state.shownEntries && container.childElementCount > 0) {
        return;
      }

      state.shownEntries = shown;
      const numbers = new Set(state.dumps.map((dump) => dump.number));
      const boxes = new Map([...state.boxes].filter(([, cached]) => cached.numbers.every((number) => numbers.has(number))));
      const nodes = tabItems(tab, request).map((item) => {
        if (!boxes.has(item.key)) {
          boxes.set(item.key, { numbers: item.numbers, box: item.make(request.projectFolder) });
        }

        return boxes.get(item.key).box;
      });

      state.boxes = boxes;

      if (nodes.length === 0 && state.loading) {
        container.replaceChildren(element("p", "center", "Nexus loads the entries."));
        return;
      }

      if (state.loadProblem) {
        nodes.push(element("p", "note", `${state.loadProblem} Click the request to try again.`));
      }

      show(container, nodes);
    }

    // The rows are made again only when the entries changed.
    function cachedQueryRows() {
      if (state.queryRows.version !== state.dumpsVersion) {
        state.queryRows = { version: state.dumpsVersion, rows: queryRows(state.dumps) };
      }

      return state.queryRows.rows;
    }

    function runSignature(ran) {
      return ran ? `${ran.id} ${ran.started} ${statusText(ran) ?? ""}` : "";
    }

    // The boxes of one tab, each with a key that changes when its box must change. The Queries tab
    // ends with the number of queries that PHP did not keep, and the HTTP calls tab with the number of
    // calls.
    function tabItems(tab, request) {
      const entries = state.dumps.filter((entry) => entryKind(entry) === tab);
      const numbersOf = (list) => list.map((entry) => entry.number);

      switch (tab) {
        case "query": {
          const rows = cachedQueryRows().map((row) => ({
            key: `query ${row.tags.join("|")} ${numbersOf(row.queries).join(",")}`,
            numbers: numbersOf(row.queries),
            make: (projectFolder) => queryBox(row, projectFolder),
          }));

          if (rows.length > 0 && request.droppedQueries > 0) {
            rows.push({ key: `dropped ${request.droppedQueries}`, numbers: [], make: () => element("p", "note", droppedText(request.droppedQueries)) });
          }

          return rows;
        }
        case "http": {
          const rows = callRows(entries).map((row) => ({
            key: `http ${row.tags.join("|")} ${numbersOf(row.calls).join(",")}`,
            numbers: numbersOf(row.calls),
            make: (projectFolder) => callBox(row, projectFolder),
          }));

          if (rows.length > 0 && request.droppedCalls > 0) {
            rows.push({ key: `dropped calls ${request.droppedCalls}`, numbers: [], make: () => element("p", "note", droppedCallsText(request.droppedCalls)) });
          }

          return rows;
        }
        case "log":
          return entries.map((log) => ({ key: `log ${log.number}`, numbers: [log.number], make: (projectFolder) => logBox(log, projectFolder) }));
        case "job":
          return entries.map((row) => {
            const ran = ranRequest(row);
            return { key: `job ${row.number} ${runSignature(ran)}`, numbers: [row.number], make: (projectFolder) => jobBox(row, ran, projectFolder) };
          });
        default:
          return entries.map((dump) => ({ key: `dump ${dump.number}`, numbers: [dump.number], make: (projectFolder) => dumpBox(dump, projectFolder) }));
      }
    }

    // The request and the answer of a request through a public link are sections above the tabs
    // (frame "Dumps · Public link"), as in the app. Without entries they take the whole pane.
    function renderLinkData(request, container) {
      const data = $("detail").querySelector(".link-data");
      const hasEntries = presentKinds(request).length > 0;

      data.hidden = !request.publicLink;
      data.classList.toggle("only", !hasEntries);
      container.hidden = Boolean(request.publicLink) && !hasEntries;

      if (!request.publicLink) {
        return;
      }

      const shown = JSON.stringify([request.id, state.linkVersion, request.status ?? null, request.publicLink]);

      if (data.dataset.shown !== shown) {
        data.dataset.shown = shown;
        data.replaceChildren(...linkDataNodes(request));
      }
    }

    // The sections Request headers, Data and Answer. nexusd wrote "Hidden by Nexus" for the values
    // of the hidden headers already.
    function linkDataNodes(request) {
      const detail = state.linkDetailID === request.id ? state.linkDetail : null;
      const link = request.publicLink ?? {};
      const status = detail?.status ?? request.status;
      const size = detail?.size ?? link.size;
      const answer = element("div", "entry");
      const nodes = [];

      if (detail) {
        const headers = element("div", "entry");
        headers.append(element("div", "section-title", "Request headers"), headerBox(detail.requestHeaders ?? []));
        const note = bodyNote(detail.requestBody, detail.requestBodyBytes, detail.requestBodyCut);
        nodes.push(headers, bodySection("Data", detail.requestBody, note, "Copy the body of this request"));
      }

      answer.append(element("div", "section-title", "Answer"));

      if (status != null) {
        answer.append(headLine("Status", String(status)));
      }

      if (size != null) {
        answer.append(headLine("Size", sizeText(size)));
      }

      if (link.contentType) {
        answer.append(headLine("Type", link.contentType));
      }

      if (detail?.responseHeaders?.length) {
        answer.append(headerBox(detail.responseHeaders));
      }

      nodes.push(answer);

      if (state.linkProblem) {
        nodes.push(element("p", "note", state.linkProblem));
      }

      return nodes;
    }

    // A header of an HTTP call without a value is a header that PHP hid.
    function headerBox(headers) {
      const box = element("div", "box");

      for (const header of headers) {
        const line = element("div", "header-line");
        const value = header.value == null ? element("span", "hidden-value", "Hidden by Nexus") : element("span", null, header.value);
        line.append(element("span", "header-name", `${header.name}: `), value);
        box.append(line);
      }

      return box;
    }

    // The copy gives the body as nexusd sent it, without the indents.
    function bodySection(title, body, note, copyHelp) {
      const section = element("div", "entry");
      const head = element("div", "source");
      head.append(element("span", "section-title", title), element("span", "spacer"));

      if (body) {
        head.append(copyButton(body, copyHelp, "Nexus copied the body."));
      }

      section.append(head);

      if (body) {
        section.append(textBox(shownBody(body)));
      }

      if (note) {
        section.append(element("div", "note", note));
      }

      return section;
    }

    function fileLink(entry, projectFolder) {
      if (!entry.file) {
        return element("span", "soft", "No file");
      }

      const link = element("button", "link");
      link.type = "button";
      link.title = `Open ${entry.file} in your code editor`;
      link.append(element("bdi", null, shortPath(entry.file, projectFolder) + (entry.line ? `:${entry.line}` : "")));
      link.addEventListener("click", () => post("/api/open", { number: entry.number }));
      return link;
    }

    function dumpBox(dump, projectFolder) {
      const box = element("div", "entry");
      const source = element("div", "source");
      source.append(icon("file"), fileLink(dump, projectFolder));

      if (dump.label) {
        source.append(element("span", "label", dump.label));
      }

      source.append(element("span", "spacer"), element("span", "kind", dump.kind === "dd" ? "dd()" : "dump()"));
      source.append(copyButton(dump.text, "Copy the text of this dump", "Nexus copied the text of the dump."));
      source.append(iconButton("trash", "Remove this dump", () => post("/api/remove-dump", { number: dump.number })));

      const tree = parsedTree(dump.tree);
      box.append(source, tree ? treeBox(tree) : textBox(dump.text));

      if (dump.truncated) {
        box.append(element("div", "note", "Nexus shortened the text of this dump, because it is very large."));
      }

      return box;
    }

    // One query, or a group with its pattern. A group opens to show each query with its time.
    function queryBox(row, projectFolder) {
      const first = row.queries[0];
      const box = element("div", "entry");
      const source = element("div", "source");
      source.append(icon("file"), fileLink(first, projectFolder), element("span", "spacer"));

      for (const tag of row.tags) {
        source.append(element("span", tag === "slow" ? "tag red mono" : "tag warning", tag));
      }

      if (row.milliseconds != null) {
        source.append(element("span", row.slow ? "time slow" : "time", millisecondsText(row.milliseconds)));
      }

      source.append(copyButton(row.text, "Copy the SQL", "Nexus copied the SQL."));

      box.append(source, row.queries.length === 1 ? textBox(first.text) : groupBox(row, projectFolder));

      if (row.queries.some((query) => query.truncated)) {
        box.append(element("div", "note", "Nexus shortened the SQL, because it is very large."));
      }

      if (row.hint) {
        box.append(element("div", "hint", row.hint));
      }

      return box;
    }

    // A query of a duplicate group can come from another line. That query shows its line.
    function groupBox(row, projectFolder) {
      const wrapper = element("div", "box");
      const line = element("div", "node-line");
      const chevron = element("button", "chevron", "›");
      chevron.type = "button";
      const members = element("div", "children");
      const first = row.queries[0];
      let open = false;
      let filled = false;

      const member = (query) => {
        const item = element("div", "member");
        const sql = element("div", "member-sql");
        const slow = (query.ms ?? 0) >= slowMilliseconds;

        if (query.file !== first.file || query.line !== first.line) {
          const source = element("div", "source");
          source.append(icon("file"), fileLink(query, projectFolder));
          sql.append(source);
        }

        sql.append(element("pre", null, query.text));
        item.append(sql, element("span", slow ? "time slow" : "time", query.ms == null ? "" : millisecondsText(query.ms)), copyButton(query.text, "Copy the SQL of this query", "Nexus copied the SQL."));
        return item;
      };

      const showQueries = (shouldOpen) => {
        open = shouldOpen;
        chevron.classList.toggle("open", open);
        chevron.setAttribute("aria-label", open ? "Hide the queries" : "Show the queries");
        members.hidden = !open;

        if (open && !filled) {
          filled = true;
          members.append(...row.queries.map(member));
        }
      };

      chevron.addEventListener("click", () => showQueries(!open));
      line.append(chevron, element("span", null, row.text));
      wrapper.append(line, members);
      showQueries(false);
      return wrapper;
    }

    // One HTTP call, or the calls to the same address as one row. The box opens to show the call, or
    // each call of the row.
    function callBox(row, projectFolder) {
      const first = row.calls[0];
      const box = element("div", "entry");
      const source = element("div", "source");
      source.append(icon("file"), fileLink(first, projectFolder), element("span", "spacer"));

      for (const tag of row.tags) {
        source.append(element("span", tag.startsWith("duplicate") ? "tag warning" : "tag red mono", tag));
      }

      if (row.milliseconds !== null) {
        source.append(element("span", row.slow ? "time slow" : "time", millisecondsText(row.milliseconds)));
      }

      source.append(copyButton(first.text, "Copy the address of this call", "Nexus copied the address."));

      const line = [element("span", "method", first.label ?? ""), element("span", "call-address", first.text), callStatusText(row.shown)];
      const members = () => row.calls.map((call, index) => callMember(call, index + 1, first, projectFolder));
      box.append(source, openBox(line, row.calls.length === 1 ? () => callParts(first) : members));

      if (first.truncated) {
        box.append(element("div", "note", "Nexus shortened the address, because it is very large."));
      }

      return box;
    }

    // A call of a row with more calls. A call from another line of the code shows its line.
    function callMember(call, number, first, projectFolder) {
      const member = element("div", "entry call-member");
      const slow = (call.ms ?? 0) >= slowCallMilliseconds;

      if (call.file !== first.file || call.line !== first.line) {
        const source = element("div", "source");
        source.append(icon("file"), fileLink(call, projectFolder));
        member.append(source);
      }

      const time = element("span", slow ? "time slow" : "time", call.ms == null ? "" : millisecondsText(call.ms));
      member.append(openBox([element("span", "call-address", `Call ${number}`), time, callStatusText(call)], () => callParts(call)));
      return member;
    }

    function callStatusText(call) {
      return element("span", `call-status ${callTone(call)}`, call.detail ?? "");
    }

    // A box with a line that opens. The parts under the line are made at the first click.
    function openBox(line, makeParts) {
      const wrapper = element("div");
      const box = element("div", "box");
      const button = element("button", "call-line");
      const chevron = element("span", "chevron", "›");
      const detail = element("div", "call-detail");
      button.type = "button";
      button.setAttribute("aria-expanded", "false");
      chevron.setAttribute("aria-hidden", "true");
      detail.hidden = true;
      button.append(chevron, ...line);
      button.addEventListener("click", () => {
        if (detail.childElementCount === 0) {
          detail.append(...makeParts());
        }

        detail.hidden = !detail.hidden;
        chevron.classList.toggle("open", !detail.hidden);
        button.setAttribute("aria-expanded", String(!detail.hidden));
      });
      box.append(button);
      wrapper.append(box, detail);
      return wrapper;
    }

    // The sections Request headers, Data, Answer and Answer data. The hint comes first, because it says
    // why a part is missing.
    function callParts(call) {
      const data = callData(call);
      const hint = callHint(call, data);
      const nodes = [];

      if (hint) {
        nodes.push(element("div", "entry note", hint));
      }

      if (data?.requestHeaders.length > 0) {
        const headers = element("div", "entry");
        headers.append(element("div", "section-title", "Request headers"), headerBox(data.requestHeaders));
        nodes.push(headers);
      }

      if (data && callHasData(data)) {
        nodes.push(bodySection("Data", data.requestBody, callDataNote(data), "Copy the data of this call"));
      }

      const lines = callHasAnswer(call) ? callAnswerLines(call, data) : [];

      if (lines.length > 0) {
        nodes.push(callAnswer(call, lines));
      }

      if (data && callHasAnswer(call) && !data.streamed) {
        nodes.push(bodySection("Answer data", data.body, callAnswerNote(data), "Copy the data of this answer"));
      }

      return nodes;
    }

    function callAnswer(call, lines) {
      const answer = element("div", "entry");
      const box = element("div", "box");

      for (const [key, value] of lines) {
        const line = headLine(key, value);

        if (key === "Status") {
          line.lastElementChild.classList.add("call-status", callTone(call));
        }

        box.append(line);
      }

      answer.append(element("div", "section-title", "Answer"), box);
      return answer;
    }

    // The level, the message and the time, then the file and the channel, then the context.
    function logBox(log, projectFolder) {
      const box = element("div", "entry");
      const head = element("div", "source");
      const tree = parsedTree(log.tree);
      const copied = tree ? [log.text, ...treeText(tree)].join("\n") : log.text;
      head.append(toneTag(log), element("span", "message", log.text), element("span", "time", secondsFormat.format(new Date(log.time))));
      head.append(copyButton(copied, "Copy the message and the context of this log line", "Nexus copied the log line."));

      const source = element("div", "source");
      source.append(icon("file"), fileLink(log, projectFolder), element("span", "spacer"));

      if (log.detail) {
        source.append(element("span", "kind", log.detail));
      }

      box.append(head, source);

      if (tree) {
        box.append(treeBox(tree));
      }

      if (log.truncated) {
        box.append(element("div", "note", "Nexus shortened the message, because it is very large."));
      }

      return box;
    }

    function toneTag(entry) {
      const classes = { red: "tag red mono", warning: "tag warning", accent: "tag mono", gray: "tag gray mono" };
      return element("span", classes[tone(entry)], entry.label ?? entry.kind);
    }

    // A queued job that a worker ran links to the entry of that run.
    function ranRequest(row) {
      return row.ref == null ? null : (state.jobsByUUID.get(row.ref) ?? null);
    }

    function jobBox(row, ran, projectFolder) {
      const box = element("div", "entry");
      const head = element("div", "source");
      head.append(toneTag(row), element("span", "message code", row.text));

      if (ranInRequest(row)) {
        if (row.ms != null) {
          head.append(element("span", "time", millisecondsText(row.ms)));
        }
      } else if (ran) {
        const time = secondsFormat.format(new Date(ran.started));
        const link = element("button", "jump", [`Ran at ${time}`, statusText(ran)].filter(Boolean).join(" · "));
        link.type = "button";
        link.title = "Show the entry of this job";
        link.addEventListener("click", () => showRequest(ran.id));
        head.append(link);
      }

      const source = element("div", "source");
      source.append(icon("file"), fileLink(row, projectFolder), element("span", "spacer"));

      if (row.detail) {
        source.append(element("span", "kind", row.detail));
      }

      box.append(head, source);
      return box;
    }

    // The controls

    $("filter").addEventListener("change", (event) => {
      state.filter = event.target.value;
      state.filterLabel = event.target.selectedOptions[0]?.textContent ?? null;
      listChanged();
    });

    $("list").addEventListener("click", (event) => {
      const row = event.target.closest(".row");

      if (!row) {
        return;
      }

      if (row.dataset.id === state.openID) {
        loadAgain();
        return;
      }

      openRequest(row.dataset.id);
      listChanged();
    });

    // The arrow keys move through the list. Delete removes the open request, as in the app.
    $("list").addEventListener("keydown", (event) => {
      const visible = visibleRequests();
      const index = visible.findIndex((request) => request.id === state.openID);

      if (event.key === "ArrowDown" || event.key === "ArrowUp") {
        event.preventDefault();
        const next = visible[event.key === "ArrowDown" ? index + 1 : Math.max(index - 1, 0)];

        if (next) {
          openRequest(next.id);
          listChanged();
          $("list").querySelector(".row.selected")?.scrollIntoView({ block: "nearest" });
        }

        return;
      }

      if ((event.key === "Delete" || event.key === "Backspace") && state.openID) {
        event.preventDefault();
        post("/api/remove-request", { id: state.openID });
      }
    });

    // With the filter of a link, Clear removes the requests of that link (group 4, 4f).
    function clearTitle() {
      const host = linkHostOfKey(state.filter);

      if (host !== null) {
        return `Remove the requests of the public link of ${host}?`;
      }

      return state.filter ? `Remove the requests of ${state.filterLabel ?? "No site"}?` : "Remove all requests?";
    }

    function clearBody() {
      const host = linkHostOfKey(state.filter);

      if (host !== null) {
        return { link: host };
      }

      return state.filter ? { place: placeOfKey(state.filter) } : { all: true };
    }

    $("clear").addEventListener("click", () => {
      $("confirm-title").textContent = clearTitle();
      $("confirm").showModal();
    });

    $("confirm-cancel").addEventListener("click", () => $("confirm").close());

    $("confirm-clear").addEventListener("click", () => {
      $("confirm").close();
      post("/api/clear", clearBody());
    });

    // The events of Nexus. Nexus sends the whole list first. A change before that list is in the
    // list. After a lost connection the page loads again, because Nexus started again with a new
    // token.

    function setLive(isLive) {
      $("live").classList.toggle("on", isLive);
      $("live-text").textContent = isLive ? "Updates live" : "Waits for Nexus";
    }

    function connect() {
      const events = new EventSource("/api/events");

      events.addEventListener("open", () => {
        if (state.lostConnection) {
          location.reload();
          return;
        }

        setLive(true);
      });

      events.addEventListener("error", () => {
        state.lostConnection = true;
        setLive(false);
      });

      events.addEventListener("list", (event) => {
        applyList(JSON.parse(event.data));
      });

      events.addEventListener("change", (event) => {
        if (!state.list) {
          return;
        }

        applyChange(JSON.parse(event.data));
      });
    }

    connect();

    """#
}

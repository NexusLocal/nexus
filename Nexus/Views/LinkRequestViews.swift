import NexusCore
import NexusIPC
import SwiftUI

// The request and the answer of a request through a public link (group 4, 4f, frame "Dumps ·
// Public link"): the sections "Request headers", "Data" and "Answer" above the tabs of the
// entries. The detail comes from nexusd when the request opens. The values of Cookie and
// Authorization are "Hidden by Nexus" already. The status, the size and the type of the answer
// come from the list also without the detail.
struct LinkRequestData: View {
    @Environment(AppModel.self) private var model
    let request: DumpedRequest

    var body: some View {
        let detail = model.openLinkDetail

        VStack(alignment: .leading, spacing: 14) {
            if let detail {
                HeadersSection(title: LinkRequestText.requestHeadersTitle, headers: detail.requestHeaders.map(HTTPCallData.Header.init))
                BodySection(title: LinkRequestText.dataTitle, text: detail.requestBody, note: LinkRequestText.bodyNote(body: detail.requestBody, bytes: detail.requestBodyBytes, cut: detail.requestBodyCut), copyHelp: LinkRequestText.copyHelp)
            }

            LinkAnswer(request: request, detail: detail)

            if detail == nil, model.openLinkDetailProblem == nil {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
            }

            if let problem = model.openLinkDetailProblem {
                MessageText(problem)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct LinkAnswer: View {
    let request: DumpedRequest
    let detail: ShareRequestDetail?

    var body: some View {
        let status = detail?.status ?? request.status
        let size = detail?.size ?? request.publicLink?.size

        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: LinkRequestText.answerTitle)

            VStack(alignment: .leading, spacing: 6) {
                if let status {
                    HeaderLine(key: LinkRequestText.statusKey, value: String(status), keyWidth: 48)
                }

                if let size {
                    HeaderLine(key: LinkRequestText.sizeKey, value: LinkRequestText.size(size), keyWidth: 48)
                }

                if let type = request.publicLink?.contentType {
                    HeaderLine(key: LinkRequestText.typeKey, value: type, keyWidth: 48, truncation: .middle)
                }
            }

            if let headers = detail?.responseHeaders, !headers.isEmpty {
                HeaderLines(headers: headers.map(HTTPCallData.Header.init))
            }
        }
    }
}

private extension HTTPCallData.Header {
    init(_ header: ShareHeader) {
        self.init(name: header.name, value: header.value)
    }
}

// The sections of a request through a public link. An HTTP call shows the same sections.
struct SectionTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

struct HeadersSection: View {
    let title: String
    let headers: [HTTPCallData.Header]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: title)
            HeaderLines(headers: headers)
        }
    }
}

// PHP hides a header of an HTTP call without a value. That header shows in another style.
private struct HeaderLines: View {
    let headers: [HTTPCallData.Header]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                Text("\(Text(verbatim: "\(header.name): ").foregroundStyle(.secondary))\(value(of: header))")
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .entryBox()
    }

    private func value(of header: HTTPCallData.Header) -> Text {
        header.isHidden
            ? Text(verbatim: header.shownValue).italic().foregroundStyle(.tertiary)
            : Text(verbatim: header.shownValue)
    }
}

// The copy gives the text of the body as it came, without the indents.
struct BodySection: View {
    let title: String
    let text: String?
    let note: String?
    let copyHelp: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                SectionTitle(text: title)
                Spacer(minLength: 8)

                if let text, !text.isEmpty {
                    CopyButton(help: copyHelp) {
                        text
                    }
                }
            }

            if let text, !text.isEmpty {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(LinkRequestText.shownBodyParts(text).enumerated()), id: \.offset) { _, part in
                        Text(verbatim: part)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                .entryBox()
            }

            if let note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// The tag in the head of a request through a public link, as in the design "Dumps · Public link".
struct LinkRequestTag: View {
    let host: String

    var body: some View {
        SiteTag(text: LinkRequestText.filterLabel(host: host, linkCount: 1), systemImage: "globe")
            .help(LinkRequestText.markHelp(host: host))
    }
}

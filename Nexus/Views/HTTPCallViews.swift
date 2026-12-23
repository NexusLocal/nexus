import NexusCore
import SwiftUI

// The HTTP calls tab of the open request: the calls of the site to other servers in their order. The
// calls to the same address with GET are one row. The design is the frame "Dumps HTTP Calls", and
// "Dumps HTTP Call" shows an open row. The rows stay open while the request is open.
struct OpenCalls: View {
    @Environment(AppModel.self) private var model
    let droppedCalls: Int
    @State private var opened = OpenedRows()

    var body: some View {
        let rows = model.openEntries.callRows

        EntryList(isEmpty: rows.isEmpty) {
            ForEach(rows, id: \.entries[0].id) { row in
                CallBox(row: row, opened: $opened)
            }

            if droppedCalls > 0 {
                Text(DumpEntryText.droppedCalls(droppedCalls))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// One call, or the calls to the same address. A row with more calls opens to a line for each call.
private struct CallBox: View {
    let row: HTTPCallRow<ShownDump>
    @Binding var opened: OpenedRows

    var body: some View {
        let first = row.entries[0]

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                SourceLink(shown: first)
                Spacer(minLength: 8)

                ForEach(row.tags, id: \.text) { tag in
                    SiteTag(text: tag.text, tint: SiteTag.Tint(tag.tone), monospaced: true)
                }

                EntryTime(milliseconds: row.milliseconds, isSlow: row.marks.contains(.slow))

                CopyButton(help: HTTPCallText.copyAddressHelp) {
                    first.text
                }
            }
            .font(.callout)

            CallLine(method: first.label, title: first.text, status: row.status, isOpen: $opened[first.id])

            if first.truncated {
                CallNote(text: HTTPCallText.shortenedAddress)
            }

            if opened[first.id] {
                if row.entries.count == 1 {
                    CallParts(call: first)
                } else {
                    ForEach(Array(row.entries.enumerated()), id: \.element.id) { index, call in
                        CallMember(call: call, number: index + 1, showsSource: call.source != first.source, opened: $opened)
                    }
                }
            }
        }
    }
}

// One call of a row with more calls. The first call has the id of the row. So the line of a call has
// an id of its own. A call from another line of the code shows its line.
private struct CallMember: View {
    let call: ShownDump
    let number: Int
    let showsSource: Bool
    @Binding var opened: OpenedRows

    private var id: String {
        "call \(call.id)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if showsSource {
                SourceLink(shown: call)
                    .font(.callout)
            }

            CallLine(title: "Call \(number)", milliseconds: call.milliseconds, status: HTTPCallStatus(call.detail), isOpen: $opened[id])

            if opened[id] {
                CallParts(call: call)
            }
        }
        .padding(.leading, 16)
    }
}

// The line with the method, the address and the status. The line of a call in a row with more calls
// has its number and its time. A click opens and closes the call.
private struct CallLine: View {
    var method: String?
    let title: String
    var milliseconds: Double?
    let status: HTTPCallStatus
    @Binding var isOpen: Bool

    var body: some View {
        Button {
            isOpen.toggle()
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .foregroundStyle(.secondary)

                if let method {
                    Text(verbatim: method)
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)
                }

                Text(verbatim: title)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                EntryTime(milliseconds: milliseconds, isSlow: milliseconds ?? 0 >= HTTPCallMarks.slowMilliseconds)

                if let text = status.text {
                    Text(verbatim: text)
                        .fontWeight(.semibold)
                        .foregroundStyle(status.tone.color)
                        .fixedSize()
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel([isOpen ? "Hide" : "Show", method, title, status.text].compactMap { part in part }.joined(separator: " "))
        .entryBox()
    }
}

// The parts of an open call. The hint comes first, because it says why a part is missing.
private struct CallParts: View {
    let call: ShownDump

    var body: some View {
        let status = HTTPCallStatus(call.detail)
        let data = call.callData
        let hasAnswer = HTTPCallText.hasAnswer(status: status)
        let lines = hasAnswer ? HTTPCallText.answerLines(status: status, data: data) : []

        if let hint = HTTPCallText.hint(status: status, data: data) {
            CallNote(text: hint)
        }

        if let headers = data?.requestHeaders, !headers.isEmpty {
            HeadersSection(title: HTTPCallText.requestHeadersTitle, headers: headers)
        }

        if let data, HTTPCallText.hasData(data) {
            BodySection(title: HTTPCallText.dataTitle, text: data.requestBody, note: HTTPCallText.dataNote(data), copyHelp: HTTPCallText.copyDataHelp)
        }

        if !lines.isEmpty {
            CallAnswer(lines: lines, status: status)
        }

        if let data, hasAnswer, !data.streamed {
            BodySection(title: HTTPCallText.answerDataTitle, text: data.body, note: HTTPCallText.answerNote(data), copyHelp: HTTPCallText.copyAnswerHelp)
        }
    }
}

private struct CallAnswer: View {
    let lines: [HTTPCallText.Line]
    let status: HTTPCallStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: HTTPCallText.answerTitle)

            VStack(alignment: .leading, spacing: 2) {
                ForEach(lines, id: \.key) { line in
                    let isStatus = line.key == LinkRequestText.statusKey

                    HeaderLine(key: line.key, value: line.value, keyWidth: 48, color: isStatus ? status.tone.color : nil, weight: isStatus ? .semibold : .regular)
                }
            }
            .entryBox()
        }
    }
}

private struct CallNote: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}

private extension HTTPStatusTone {
    var color: Color {
        switch self {
        case .success: .greenText
        case .warning: .orangeText
        case .error: .redText
        case .neutral: .secondary
        }
    }
}

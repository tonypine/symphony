import AppKit
import SwiftUI
import SymphonyBarCore
import UniformTypeIdentifiers

// MARK: - The window model's Audit

extension SymphonyWindowModel {
    /// Symphony's today, the UTC day its audit files are named by.
    var auditToday: String { Audit.today(generatedAt: overviewState?.generatedAt) }

    /// Audit under its filters, the window's scope and Symphony's today; nil until the first read.
    var auditView: Audit? {
        auditRecords.map { records in
            Audit(
                records: records, verification: auditVerification, filter: auditFilter, scope: scope, today: auditToday,
                now: overviewState?.generatedAt ?? Date()
            )
        }
    }

    /// Opens Audit filtered to one ticket: the ticket page's Show Audit Records.
    func showAudit(ticket: String) {
        auditFilter = Audit.Filter(ticket: ticket)
        auditSelection = nil
        show(.audit)
        auditReadAt = nil
        readAuditIfDue()
    }

    /// Reads Audit's records under the filters the API applies, and the chain verification of their days, while
    /// Audit shows. Symphony answers both from its local audit files, with no Linear request.
    func readAuditIfDue() {
        guard selection == .audit, !showsPage, !readingAudit, state.countsKnown,
            auditReadAt.map({ Date().timeIntervalSince($0) >= Self.ticketSlowInterval }) ?? true
        else { return }
        readingAudit = true
        let filter = auditFilter.query
        let scope = scope
        let today = auditToday
        Task {
            let records = await client.get(Audit.path(filter, scope: scope, today: today))
            let verification = await client.get(Audit.verifyPath(filter, today: today))
            // Filters changed while the reads were out: read again for them instead.
            let current = filter == auditFilter.query && scope == self.scope
            if current {
                if case let .loaded(data) = records {
                    auditRecords = AuditRecord.records(data)
                    auditResult = nil
                } else {
                    auditResult = records
                }
                if case let .loaded(data) = verification {
                    auditVerification = AuditVerification.decode(data)
                } else {
                    auditVerification = nil
                }
            }
            auditReadAt = current ? Date() : nil
            readingAudit = false
            if !current { readAuditIfDue() }
        }
    }

    /// The way out of Audit's empty state.
    func perform(_ action: Audit.Empty.Action) {
        switch action {
        case .clearFilters: auditFilter = Audit.Filter()
        case .showAllRepos: scope = .all
        }
    }

    /// Export…: a save panel, then every record under the filters and the search from the API's NDJSON export,
    /// one per line, as Symphony wrote them.
    func exportAudit() {
        guard !auditExporting else { return }
        let filter = auditFilter
        let scope = scope
        let today = auditToday
        let panel = NSSavePanel()
        panel.title = "Export Audit Records"
        panel.nameFieldStringValue = Audit.exportFileName(filter, today: today)
        panel.allowedContentTypes = [UTType(filenameExtension: "ndjson") ?? .json]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        auditExporting = true
        auditExportError = nil
        Task {
            let result = await client.download(Audit.exportPath(filter, scope: scope, today: today))
            auditExporting = false
            guard case let .loaded(data) = result else {
                auditExportError = Audit.exportError(result)
                return
            }
            do {
                try Audit.exportBody(Audit.exportLines(data, filter: filter, scope: scope, today: today)).write(to: url, options: .atomic)
            } catch {
                auditExportError = "Couldn't write \(url.lastPathComponent): \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - D10: Audit

/// D10 for the window: the filters, each shown day's chain, the table and the inspector, or a placeholder.
struct AuditContent: View {
    @ObservedObject var model: SymphonyWindowModel

    var body: some View {
        Group {
            if let audit = model.auditView {
                AuditView(
                    audit: audit,
                    filter: $model.auditFilter,
                    selection: $model.auditSelection,
                    inspectorShown: $model.inspectorShown,
                    today: model.auditToday,
                    exportError: model.auditExportError,
                    openTicket: model.openTicket,
                    perform: model.perform,
                    controls: AuditBarControls(
                        page: model.pageBar, search: $model.auditFilter.search, searchRequested: $model.auditSearchRequested,
                        export: model.exportAudit, canExport: !model.auditExporting && model.auditRecords != nil
                    )
                )
            } else if model.auditResult == .unsupported {
                EmptyState(title: EndpointPlaceholder.updateSymphony, symbol: EndpointPlaceholder.updateSymbol)
            } else {
                EmptyState(title: "Reading the audit records…", symbol: SymphonyView.audit.symbol, showsSpinner: true)
            }
        }
    }
}

struct AuditView: View {
    let audit: Audit
    @Binding var filter: Audit.Filter
    @Binding var selection: String?
    @Binding var inspectorShown: Bool
    let today: String
    var exportError: String?
    var openTicket: (String) -> Void = { _ in }
    var perform: (Audit.Empty.Action) -> Void = { _ in }
    /// The window's part of the bar: the scope, the search and Export….
    var controls = AuditBarControls()
    @State private var sort: DesignTokens.Table.Sort? = DesignTokens.Table.Sort(AuditTable.timeColumn, ascending: false)

    var body: some View {
        VStack(spacing: 0) {
            AuditControlBar(audit: audit, filter: $filter, today: today, controls: controls)
            AuditHeader(audit: audit, exportError: exportError)
                .layoutPriority(1)
            // The hairline runs the page column's whole width.
            Divider()
                .pageFullBleed()
            if let empty = audit.empty {
                EmptyState(
                    title: empty.title,
                    symbol: SymphonyView.audit.symbol,
                    actions: empty.action.map { action in [(action.title, { perform(action) })] } ?? []
                )
            } else {
                AuditTable(rows: audit.rows, selection: $selection, sort: $sort, openTicket: openTicket) {
                    inspectorShown.toggle()
                }
            }
        }
        // Fill the detail from the top, as the other views do; otherwise the split view centres it.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .pageInspector(isPresented: $inspectorShown) {
            AuditInspector(row: audit.rows.first { $0.id == selection }, openTicket: openTicket)
                .inspectorColumnWidth(min: 260, ideal: 320, max: 480)
        }
    }
}

/// Each shown day's chain and what went wrong with an export, under the bar and outside the table so they also render
/// offscreen.
struct AuditHeader: View {
    let audit: Audit
    var exportError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
            ForEach(audit.chain) { line in
                AuditChainLineView(line: line)
            }
            if let exportError {
                Label(exportError, systemImage: DesignTokens.Status.problem.symbol)
                    .font(DesignTokens.TypeStyle.secondary.font)
                    .foregroundStyle(DesignTokens.Status.problem.tint)
            }
        }
        .padding(.bottom, DesignTokens.Space.s2)
        // No vertical fixedSize: the split view measures the detail at a near-zero width, where a fixed-height
        // header wraps a letter per line and grows the window's content taller than the window.
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The window's part of Audit's control bar (TP-1497): the scope, the search and Export….
struct AuditBarControls {
    var page = PageBar()
    var search: Binding<String> = .constant("")
    /// Set by ⌘F to put the keyboard in the search.
    var searchRequested: Binding<Bool> = .constant(false)
    var export: () -> Void = {}
    /// Off while an export is under way or before the first records are read.
    var canExport = true
}

/// Audit's control bar: the scope, the search, the kind and date pop-ups and the ticket a ticket page filtered to at
/// the left; how many records show and Export… at the right.
struct AuditControlBar: View {
    let audit: Audit
    @Binding var filter: Audit.Filter
    let today: String
    var controls = AuditBarControls()

    var body: some View {
        ControlBar("Audit controls") {
            controls.page.scopePopUp
            PageSearchField(prompt: Audit.searchPrompt, text: controls.search, matches: audit.rows.count, requested: controls.searchRequested)
            PopUp(
                "Kind", selection: $filter.kind,
                choices: [PopUpChoice(String?.none, "All kinds")]
                    + audit.kinds.enumerated().map { PopUpChoice(String?.some($1.id), $1.title, separatorBefore: $0 == 0) },
                size: .small
            )
            PopUp(
                "Date", selection: $filter.date,
                choices: [PopUpChoice(Audit.DateFilter.recent, Audit.title(.recent, today: today))]
                    + audit.days.enumerated().map { PopUpChoice(Audit.DateFilter.day($1), Audit.title(.day($1), today: today), separatorBefore: $0 == 0) },
                size: .small
            )
            if let ticket = filter.ticket {
                Button("Ticket \(ticket)") {
                    filter.ticket = nil
                }
                .directorButton(size: .small, glyph: "xmark.circle.fill")
                .help("Show every ticket's records")
                .accessibilityLabel("Filtered to \(ticket). Remove the filter")
            }
        } act: {
            Text(audit.countText)
                .textStyle(.secondary)
                .foregroundStyle(DesignTokens.TextColor.secondary.color)
                .monospacedDigit()
            Button(Audit.exportTitle, action: controls.export)
                .directorButton(.secondary, size: .small, glyph: "square.and.arrow.up")
                .help("Export the filtered records as NDJSON")
                .disabled(!controls.canExport)
        }
    }
}

/// A day's verification: a seal and words, never color alone.
struct AuditChainLineView: View {
    let line: Audit.ChainLine

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.s2) {
            Image(systemName: line.symbol)
                .foregroundStyle(line.verified ? DesignTokens.Status.done.tint : DesignTokens.Status.problem.tint)
                .accessibilityHidden(true)
            Text(line.day).font(DesignTokens.TypeStyle.secondary.font.weight(.semibold)).lineLimit(1)
            Text(line.text)
                .font(DesignTokens.TypeStyle.secondary.font)
                .foregroundStyle(line.verified ? .secondary : .primary)
                .lineLimit(3)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(line.accessibilityLabel)
    }
}

/// C19 on the shared table (C59): time, kind, ticket, repo, actor and summary, the summary taking the spare width; a
/// row's record shows in the inspector, Return or a double-click opens its ticket, and Space shows or hides the
/// inspector.
struct AuditTable: View {
    let rows: [Audit.Row]
    @Binding var selection: String?
    @Binding var sort: DesignTokens.Table.Sort?
    var openTicket: (String) -> Void
    var toggleInspector: () -> Void = {}

    static let timeColumn = "time"

    static let columns: [DataTableColumn<Audit.Row>] = [
        DataTableColumn(
            "Time", id: timeColumn, ascending: "oldest first", descending: "newest first", firstAscending: false,
            sortKey: { String($0.timeSort.timeIntervalSince1970) }, text: \.timeText
        ) { row in
            DataTableText(row.timeText, secondary: true, number: true)
        },
        DataTableColumn(
            "Kind", id: "kind", fitExtra: DesignTokens.Space.s1 + DesignTokens.Control.small.glyphSize, text: \.kindTitle
        ) { row in
            HStack(spacing: DesignTokens.Space.s1) {
                if row.breaksChain {
                    Image(systemName: Audit.brokenSymbol)
                        .foregroundStyle(DesignTokens.Status.problem.tint)
                        .help("The chain breaks at this record")
                }
                DataTableText(row.kindTitle)
            }
        },
        DataTableColumn("Ticket", id: "ticket", measuredAs: .mono, text: \.ticketText) { row in
            Text(row.ticketText).textStyle(.mono).lineLimit(1)
        },
        DataTableColumn("Repo", id: "repo", text: \.repoText),
        DataTableColumn("Actor", id: "actor", text: \.actor),
        DataTableColumn("Summary", id: "summary", width: .share(1, minimum: 160), text: \.summary),
    ]

    var body: some View {
        DataTable(
            "Audit records", columns: Self.columns, rows: rows, selection: $selection, sort: $sort,
            open: { row in row.record.issueIdentifier.map(openTicket) },
            secondary: { _ in toggleInspector() },
            rowMenu: { row in AnyView(menu(row)) }
        )
    }

    @ViewBuilder private func menu(_ row: Audit.Row) -> some View {
        if let identifier = row.record.issueIdentifier {
            Button("Open \(identifier)") { openTicket(identifier) }
        }
        Button("Copy Record") { copy(row.record.line) }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// The inspector: the selected record's facts and the whole record.
struct AuditInspector: View {
    let row: Audit.Row?
    var openTicket: (String) -> Void = { _ in }

    var body: some View {
        if let row {
            ScrollView {
                AuditInspectorBody(row: row, openTicket: openTicket)
            }
        } else {
            EmptyState(title: "Select a record.", symbol: "sidebar.right")
        }
    }
}

/// The inspector's facts and record, outside the scroll view so they also render offscreen.
struct AuditInspectorBody: View {
    let row: Audit.Row
    var openTicket: (String) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s4) {
            VStack(alignment: .leading, spacing: DesignTokens.Space.s1) {
                Text(row.kindTitle).font(DesignTokens.TypeStyle.rowTitle.font)
                if !row.summary.isEmpty {
                    Text(row.summary).font(DesignTokens.TypeStyle.body.font).fixedSize(horizontal: false, vertical: true)
                }
            }
            if row.breaksChain {
                Label("The day's chain breaks at this record.", systemImage: Audit.brokenSymbol)
                    .font(DesignTokens.TypeStyle.secondary.font)
                    .foregroundStyle(DesignTokens.Status.problem.tint)
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: DesignTokens.Space.s3, verticalSpacing: DesignTokens.Space.s2) {
                ForEach(Array(row.facts.enumerated()), id: \.offset) { _, fact in
                    GridRow {
                        Text(fact.label).foregroundStyle(.secondary).gridColumnAlignment(.leading)
                        Text(fact.value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .font(DesignTokens.TypeStyle.secondary.font)
            VStack(alignment: .leading, spacing: DesignTokens.Space.s1) {
                Text("Record").font(DesignTokens.TypeStyle.caption.font).foregroundStyle(.secondary)
                Text(row.record.prettyJSON)
                    .font(DesignTokens.TypeStyle.mono.font)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(DesignTokens.Space.s2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DesignTokens.Surface.separator.color.opacity(0.3), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.mark))
            }
            if let identifier = row.record.issueIdentifier {
                Button("Open \(identifier)") { openTicket(identifier) }
                    .directorButton(.primary)
            }
        }
        .padding(DesignTokens.Space.s4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

import AppKit
import FakturaCore
import SwiftUI
import UniformTypeIdentifiers

private struct InvoiceEditorContext: Identifiable {
    var id: UUID { draft.id }
    let draft: InvoiceDraft
    var issuedID: UUID? = nil
}

enum WorkspaceSection: String {
    case overview = "Přehled"
    case invoices = "Faktury"
    case clients = "Klienti"
    case catalog = "Ceník"
    case settings = "Nastavení"
}

private enum InvoiceFilter: String, CaseIterable {
    case all = "Všechny"
    case unpaid = "Neuhrazené"
    case overdue = "Po splatnosti"
    case paid = "Uhrazené"
    case drafts = "Koncepty"
    case archive = "Archiv"
    var receivables: Bool { self == .unpaid || self == .overdue }
}

struct InvoiceSummary {
    private(set) var total: Decimal = 0
    private(set) var outstanding: Decimal = 0
    private(set) var overdue: Decimal = 0
    var paid: Decimal { total - outstanding }
    var upcoming: Decimal { outstanding - overdue }

    init(invoices: [IssuedInvoice], balances: [UUID: Decimal], at date: Date = Date()) {
        for invoice in invoices {
            let balance = balances[invoice.id, default: invoice.total]
            total += invoice.total
            outstanding += balance
            if invoice.isPastDue(at: date) { overdue += balance }
        }
    }
}

struct RootView: View {
    @ObservedObject var store: AppStore
    @State private var section: WorkspaceSection
    init(store: AppStore, initialSection: WorkspaceSection? = nil) {
        self.store = store
        _section = State(initialValue: initialSection ?? (store.invoices.isEmpty ? .invoices : .overview))
    }
    @State private var destination: WorkspaceSection?
    @State private var restoreSummary = ""
    @State private var backupTask = ""
    @State private var sidebarVisible = true
    @State private var selectedInvoice: IssuedInvoice?
    @State private var editor: InvoiceEditorContext?
    @State private var pendingInvoiceID: UUID?
    @State private var pendingDraft: InvoiceEditorContext?
    @State private var pendingDraftDeletion: UUID?
    @State private var newInvoice = false
    @State private var importing = false
    @State private var error: String?
    @State private var overviewFilter: InvoiceFilter = .all
    @State private var filter: InvoiceFilter = .all
    @State private var search = ""
    @State private var page = 0
    private struct RowFocus: Hashable {
        let id: UUID
        let receivable: Bool
    }
    @FocusState private var focusedInvoice: RowFocus?
    @State private var pendingRestore: Data?
    @AppStorage("appearance") private var appearance = "system"
    private let pageSize = 50

    private var balances: [UUID: Decimal] {
        let paid = store.payments.filter { $0.reversedAt == nil }.reduce(into: [UUID: Decimal]()) {
            $0[$1.invoiceID, default: 0] += $1.amount
        }
        return Dictionary(
            uniqueKeysWithValues: (store.invoices + store.archivedInvoices).map { ($0.id, $0.total - paid[$0.id, default: 0]) })
    }
    private func sorted(_ left: IssuedInvoice, _ right: IssuedInvoice) -> Bool {
        left.issueDate == right.issueDate
            ? left.number.localizedStandardCompare(right.number) == .orderedDescending : left.issueDate > right.issueDate
    }
    private func filtered(_ balances: [UUID: Decimal], filter: InvoiceFilter, search: String = "") -> [IssuedInvoice] {
        guard filter != .drafts else { return [] }
        let source = filter == .archive ? store.archivedInvoices : store.invoices
        return source.filter { invoice in
            let remaining = balances[invoice.id, default: invoice.total]
            let matchesStatus =
                filter == .archive || filter == .all || (filter == .unpaid && remaining > 0)
                || (filter == .paid && remaining == 0) || (filter == .overdue && remaining > 0 && invoice.isPastDue())
            return matchesStatus
                && (search.isEmpty || "\(invoice.number) \(invoice.customer.name)".localizedStandardContains(search))
        }.sorted { left, right in
            if filter.receivables && left.dueDate != right.dueDate { return left.dueDate < right.dueDate }
            return sorted(left, right)
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            if sidebarVisible {
                sidebar
                Divider()
            } else {
                Button("Zobrazit navigaci", systemImage: "sidebar.left") { sidebarVisible = true }.labelStyle(.iconOnly).padding(
                    6)
            }
            Group {
                switch section {
                case .overview: overview
                case .clients: ClientsView(store: store)
                case .catalog: CatalogView(store: store)
                case .settings:
                    SettingsView(
                        store: store, backup: exportBackup, restore: chooseRestore, destination: $destination, section: $section)
                case .invoices:
                    if store.invoices.isEmpty && store.drafts.isEmpty && store.archivedInvoices.isEmpty
                        && !store.company.readyToInvoice
                    {
                        onboarding
                    } else {
                        invoicesView
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .disabled(!backupTask.isEmpty)
        .overlay {
            if !backupTask.isEmpty {
                ProgressView(backupTask).padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .onAppear { if store.needsSequenceConfirmation { section = .settings } }
        .onChange(of: store.restoration) {
            section = .settings
            search = ""
            filter = .all
            page = 0
            editor = nil
            newInvoice = false
            importing = false
            selectedInvoice = nil
        }
        .background {
            if !sidebarVisible {
                Button("Nastavení") {
                    sidebarVisible = true
                    section = .settings
                }.keyboardShortcut(",").opacity(0)
            }
        }
        .background(Desk.canvas).tint(Desk.accent)
        .onChange(of: store.invoices) {
            if let id = selectedInvoice?.id {
                selectedInvoice = (store.invoices + store.archivedInvoices).first { $0.id == id }
            }
        }
        .preferredColorScheme(appearance == "system" ? nil : (appearance == "dark" ? .dark : .light))
        .sheet(isPresented: $newInvoice, onDismiss: presentIssued) {
            InvoiceEditor(store: store, existing: nil, onIssued: showIssued)
        }
        .sheet(item: $editor, onDismiss: presentIssued) { context in
            InvoiceEditor(store: store, existing: context.draft, editingInvoiceID: context.issuedID, onIssued: showIssued)
        }
        .sheet(
            item: $selectedInvoice,
            onDismiss: {
                if let draft = pendingDraft {
                    pendingDraft = nil
                    editor = draft
                }
            }
        ) { invoice in
            VStack(spacing: 0) {
                HStack {
                    Text("Detail faktury").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Zavřít", systemImage: "xmark") { selectedInvoice = nil }.buttonStyle(DeskSecondaryButton())
                        .keyboardShortcut(.cancelAction)
                }.padding(.horizontal, 24).padding(.vertical, 12)
                Divider()
                InvoiceDetail(
                    store: store, invoice: invoice,
                    duplicate: { draft in
                        pendingDraft = InvoiceEditorContext(draft: draft)
                        selectedInvoice = nil
                    },
                    edit: { invoice in
                        pendingDraft = InvoiceEditorContext(draft: invoice.editableDraft(), issuedID: invoice.id)
                        selectedInvoice = nil
                    }, onArchived: { selectedInvoice = nil })
            }.frame(
                width: min(1040, (NSScreen.main?.visibleFrame.width ?? 1200) - 48),
                height: min(720, (NSScreen.main?.visibleFrame.height ?? 900) - 100)
            ).background(Desk.canvas)
        }
        .sheet(isPresented: $importing) { ImportInvoicesView(store: store) }
        .alert("Operaci se nepodařilo dokončit", isPresented: errorPresented) {
            Button("OK") { error = nil }
        } message: {
            Text(error ?? "")
        }
        .confirmationDialog(
            "Nahradit současná data zálohou?",
            isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } })
        ) {
            Button("Obnovit zálohu", role: .destructive) {
                guard let data = pendingRestore else { return }
                perform {
                    try store.restoreBackup(data: data)
                    selectedInvoice = nil
                    page = 0
                    section = .settings
                }
                pendingRestore = nil
            }
        } message: {
            Text(
                "\(restoreSummary)\nNejdříve se vytvoří bezpečnostní kopie. Po obnově zkontrolujte číslování podle poslední skutečně vydané faktury."
            )
        }
        .confirmationDialog(
            "Smazat koncept?",
            isPresented: Binding(get: { pendingDraftDeletion != nil }, set: { if !$0 { pendingDraftDeletion = nil } })
        ) {
            Button("Smazat koncept", role: .destructive) {
                if let id = pendingDraftDeletion { perform { try store.deleteDraft(id: id) } }
                pendingDraftDeletion = nil
            }
        } message: {
            Text("Koncept se odstraní. Před smazáním se uloží bezpečnostní kopie dat.")
        }
        .frame(minWidth: sidebarVisible ? 1000 : 810, minHeight: 590)
    }

    private var onboarding: some View {
        VStack(alignment: .leading, spacing: 22) {
            Image(systemName: "doc.badge.plus").font(.system(size: 30, weight: .light)).foregroundStyle(Desk.accent)
            VStack(alignment: .leading, spacing: 9) {
                Text("První faktura").font(.system(size: 26, weight: .semibold)).tracking(-0.6)
                Text(
                    store.company.hasValidICO
                        ? "V nastavení otevřete Platby a doplňte bankovní účet."
                        : "Vyplňte údaje firmy a účet pro převody. Zapsáno vystavuje faktury v korunách pro české neplátce DPH."
                ).lineSpacing(3).foregroundStyle(Desk.muted)
            }
            HStack(spacing: 16) {
                Button("Nastavit firmu", systemImage: "arrow.right") { section = .settings }.buttonStyle(DeskPrimaryButton())
                Button("Začít konceptem") { newInvoice = true }.buttonStyle(.plain).foregroundStyle(Desk.accent)
            }
            Divider()
            HStack {
                Button("Převést z iDokladu…") { importing = true }
                Button("Obnovit ze zálohy…", action: chooseRestore)
            }.buttonStyle(DeskSecondaryButton())
        }.padding(32).frame(maxWidth: 470, alignment: .leading).deskPanel()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func showAll(_ value: InvoiceFilter) {
        filter = value
        page = 0
        search = ""
        section = .invoices
    }
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                BrandMark().frame(width: 19, height: 19).foregroundStyle(.white).padding(3)
                    .background(Desk.primary, in: RoundedRectangle(cornerRadius: 7))
                Text(Brand.name).font(.system(size: 16, weight: .semibold)).tracking(-0.4)
                Spacer()
                Button("Skrýt navigaci", systemImage: "sidebar.left") { sidebarVisible = false }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(Desk.muted)
            }.padding(.horizontal, 18).padding(.vertical, 26)
            nav(.overview, icon: "square.grid.2x2")
            nav(.invoices, icon: "doc.text")
            nav(.clients, icon: "person.2")
            nav(.catalog, icon: "tag")
            Spacer()
            nav(.settings, icon: "gearshape").keyboardShortcut(",")
            Divider().padding(.horizontal, 16).padding(.vertical, 14)
            HStack(spacing: 10) {
                Image(systemName: "building.2").foregroundStyle(Desk.muted).frame(width: 30, height: 30)
                    .background(Desk.selection, in: RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 3) {
                    Text(store.company.name.isEmpty ? "Vaše podnikání" : store.company.name)
                        .font(.system(size: 12, weight: .medium)).lineLimit(2).help(store.company.name)
                    Text(
                        store.company.registrationNumber.isEmpty
                            ? "Nastavte svou firmu" : "IČO \(store.company.registrationNumber)"
                    )
                    .font(.system(size: 11)).foregroundStyle(Desk.muted)
                }
            }.padding(.horizontal, 16).padding(.bottom, 20)
        }.frame(width: 204).background(Desk.sidebar)
    }
    private func nav(_ title: WorkspaceSection, icon: String) -> some View {
        let active = section == title
        return Button {
            if section == .settings { destination = title } else { section = title }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 14)).frame(width: 18)
                    .foregroundStyle(active ? Desk.accent : Desk.muted)
                Text(title.rawValue).font(.system(size: 13, weight: active ? .semibold : .regular))
                Spacer()
                if title == .invoices && !store.drafts.isEmpty {
                    Text("\(store.drafts.count)").font(.caption.monospacedDigit()).foregroundStyle(Desk.muted)
                        .help("Počet konceptů").accessibilityLabel("Koncepty: \(store.drafts.count)")
                }
            }.padding(.horizontal, 10).frame(height: 34)
                .background(active ? Desk.selection : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }.buttonStyle(DeskRowButton()).clipShape(RoundedRectangle(cornerRadius: 6)).padding(.horizontal, 10).padding(.bottom, 3)
            .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var overview: some View {
        let currentBalances = balances
        let rows = filtered(currentBalances, filter: overviewFilter)
        return ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    DeskHeading(
                        title: "Přehled",
                        subtitle: Date().formatted(
                            .dateTime.weekday(.wide).day().month(.wide).year().locale(Locale(identifier: "cs_CZ"))))
                    Spacer()
                    newButton
                }
                metrics(InvoiceSummary(invoices: store.invoices, balances: currentBalances))
                if !store.company.readyToInvoice {
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Doplňte údaje dodavatele").font(.system(size: 14, weight: .medium))
                            Text("Načtěte firmu podle IČO a nastavte účet pro první fakturu.").font(.system(size: 12))
                                .foregroundStyle(Desk.muted)
                        }
                        Spacer()
                        Button("Nastavit firmu") { section = .settings }.buttonStyle(DeskSecondaryButton())
                    }.padding(20).background(Desk.surface, in: RoundedRectangle(cornerRadius: 8))
                }
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 14) {
                        DeskTabs(values: [.all, .unpaid, .overdue], selection: $overviewFilter) {
                            $0 == .all ? "Poslední faktury" : $0.rawValue
                        }
                        Spacer()
                        Button {
                            showAll(overviewFilter)
                        } label: {
                            HStack(spacing: 6) {
                                Text("Otevřít seznam")
                                Image(systemName: "arrow.right").font(.caption)
                            }.font(.system(size: 12, weight: .medium)).foregroundStyle(Desk.muted)
                        }.buttonStyle(.plain)
                    }
                    VStack(spacing: 0) {
                        if store.invoices.isEmpty {
                            firstInvoice
                        } else if rows.isEmpty {
                            Label(
                                overviewFilter == .overdue ? "Žádné faktury po splatnosti." : "Všechny faktury jsou uhrazené.",
                                systemImage: "checkmark.circle"
                            )
                            .foregroundStyle(Desk.muted).padding(32).frame(maxWidth: .infinity)
                        } else {
                            tableHeader(overviewFilter.receivables)
                            invoiceRows(Array(rows.prefix(8)), currentBalances, receivables: overviewFilter.receivables)
                        }
                    }.deskPanel()
                }
            }.padding(24)
        }.background(Desk.canvas)
    }

    private var newButton: some View {
        Button("Nová faktura", systemImage: "plus") { newInvoice = true }
            .buttonStyle(DeskPrimaryButton()).keyboardShortcut("n", modifiers: .command)
    }
    private func metrics(_ summary: InvoiceSummary) -> some View {
        let portions: [(title: String, value: Decimal, color: Color)] = [
            ("Uhrazeno", summary.paid, Desk.success),
            ("Do splatnosti", summary.upcoming, Desk.accent),
            ("Po splatnosti", summary.overdue, Desk.warning),
        ]
        return VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Zbývá uhradit").font(.system(size: 13, weight: .medium)).foregroundStyle(Desk.muted)
                    Text(money(summary.outstanding)).font(.system(size: 32, weight: .semibold)).tracking(-0.9)
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 5) {
                    Text("Celkem vystaveno").foregroundStyle(Desk.muted)
                    Text(money(summary.total)).fontWeight(.medium).monospacedDigit()
                }.font(.system(size: 13))
            }
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    ForEach(portions, id: \.title) { portion in
                        let value = portion.value
                        if value > 0 && summary.total > 0 {
                            let share = NSDecimalNumber(decimal: value / summary.total).doubleValue
                            RoundedRectangle(cornerRadius: 2)
                                .fill(portion.color)
                                .padding(.horizontal, 1).frame(width: geometry.size.width * share)
                        }
                    }
                }
            }.frame(height: 7).background(summary.total == 0 ? Desk.line : .clear).accessibilityHidden(true)
            HStack(spacing: 20) {
                ForEach(portions, id: \.title) { portion in
                    metric(portion.title, value: portion.value, color: portion.color)
                }
            }
        }.padding(22).deskPanel()
    }

    private func metric(_ title: String, value: Decimal, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(title).font(.system(size: 12)).foregroundStyle(Desk.muted)
            }
            Text(money(value)).font(.system(size: 17, weight: .medium))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var invoicesView: some View {
        let currentBalances = balances
        let rows = filtered(currentBalances, filter: filter, search: search)
        let remaining = rows.reduce(Decimal.zero) { $0 + currentBalances[$1.id, default: $1.total] }
        return VStack(alignment: .leading, spacing: 20) {
            HStack {
                DeskHeading(
                    title: "Faktury", subtitle: "Vystavené · \(store.invoices.count)     Koncepty · \(store.drafts.count)")
                Spacer()
                Button("Import PDF", systemImage: "square.and.arrow.down") { importing = true }.buttonStyle(DeskSecondaryButton())
                newButton
            }
            HStack(spacing: 8) {
                DeskTabs(values: InvoiceFilter.allCases, selection: $filter) { $0.rawValue }
                Spacer(minLength: 0)
                DeskSearchField(placeholder: "Číslo nebo odběratel", text: $search).frame(width: 175)
            }
            if filter == .drafts {
                draftsView
            } else {
                HStack(spacing: 10) {
                    Text("Doklady · \(rows.count)").foregroundStyle(Desk.muted)
                    Text("·").foregroundStyle(Desk.muted)
                    if filter == .archive {
                        Text("Archivované doklady nejsou v přehledu.")
                    } else {
                        Text("Zbývá uhradit \(money(remaining))").monospacedDigit()
                    }
                    Spacer()
                }.font(.system(size: 12))
                VStack(spacing: 0) {
                    tableHeader(filter.receivables)
                    Divider()
                    ScrollViewReader { reader in
                        ScrollView {
                            VStack(spacing: 0) {
                                invoiceRows(
                                    Array(rows.dropFirst(page * pageSize).prefix(pageSize)), currentBalances,
                                    receivables: filter.receivables)
                            }
                        }
                        .onChange(of: focusedInvoice) { if let focusedInvoice { reader.scrollTo(focusedInvoice.id) } }
                    }
                    .overlay { if rows.isEmpty { emptyInvoices } }
                    Divider()
                    HStack {
                        Text(
                            rows.isEmpty
                                ? "0 dokladů" : "\(page * pageSize + 1)–\(min((page + 1) * pageSize, rows.count)) z \(rows.count)"
                        ).foregroundStyle(Desk.muted)
                        Spacer()
                        if rows.count > pageSize {
                            Button("Předchozí") { page -= 1 }.disabled(page == 0)
                            Text("\(page + 1)").monospacedDigit()
                            Button("Další") { page += 1 }.disabled((page + 1) * pageSize >= rows.count)
                        }
                    }.font(.system(size: 11)).padding(.horizontal, 16).frame(height: 40)
                }.deskPanel()
            }
        }.padding(24).background(Desk.canvas)
            .onChange(of: search) { page = 0 }.onChange(of: filter) { page = 0 }
            .onChange(of: rows.map(\.id)) { page = min(page, max(0, (rows.count - 1) / pageSize)) }
    }
    private var draftsView: some View {
        let drafts = store.drafts.filter {
            search.isEmpty || $0.customer.name.localizedStandardContains(search)
                || ($0.requestedNumber ?? "").localizedStandardContains(search)
        }
        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(drafts) { draft in
                    HStack {
                        Button {
                            editor = InvoiceEditorContext(draft: draft)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "pencil").foregroundStyle(Desk.muted)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(draft.customer.name.isEmpty ? "Rozpracovaná faktura" : draft.customer.name).font(
                                        .system(size: 13, weight: .medium))
                                    Text("Koncept · \(dayText(draft.issueDate))").font(.system(size: 11)).foregroundStyle(
                                        Desk.muted)
                                }
                                Spacer()
                                Text(draft.requestedNumber ?? "Bez čísla").font(.system(size: 12)).foregroundStyle(Desk.muted)
                                Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(Desk.muted)
                            }.padding(16).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Button("Smazat koncept", systemImage: "trash", role: .destructive) { pendingDraftDeletion = draft.id }
                            .labelStyle(.iconOnly).padding(.trailing)
                    }
                    Divider()
                }
                if drafts.isEmpty {
                    ContentUnavailableView(
                        "Žádné odpovídající koncepty", systemImage: "pencil",
                        description: Text("Rozpracovanou fakturu můžete kdykoliv uložit jako koncept."))
                }
            }.deskPanel()
        }
    }
    private func tableHeader(_ receivables: Bool) -> some View {
        HStack(spacing: 12) {
            Text("Číslo").frame(width: 94, alignment: .leading)
            Text("Odběratel").frame(maxWidth: .infinity, alignment: .leading)
            Text("Vystaveno").frame(width: 96, alignment: .leading)
            Text("Splatnost").frame(width: 96, alignment: .leading)
            Text("Stav").frame(width: 112, alignment: .leading)
            Text(receivables ? "Zbývá" : "Celkem").frame(width: 124, alignment: .trailing)
            Spacer().frame(width: 10)
        }.deskColumnTitles()
    }
    private func invoiceRows(_ invoices: [IssuedInvoice], _ balances: [UUID: Decimal], receivables: Bool = false) -> some View {
        return ForEach(invoices) { invoice in
            let remaining = balances[invoice.id, default: invoice.total]
            Button {
                selectedInvoice = invoice
            } label: {
                HStack(spacing: 12) {
                    Text(invoice.number).font(.system(size: 12, design: .monospaced)).foregroundStyle(Desk.muted)
                        .lineLimit(1).help(invoice.number).frame(width: 94, alignment: .leading)
                    Text(invoice.customer.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                        .help(invoice.customer.name).frame(maxWidth: .infinity, alignment: .leading)
                    Group {
                        Text(dayText(invoice.issueDate))
                        Text(dayText(invoice.dueDate))
                    }.font(.system(size: 12)).monospacedDigit().foregroundStyle(Desk.muted).frame(width: 96, alignment: .leading)
                    invoice.paymentBadge(remaining: remaining).frame(width: 112, alignment: .leading)
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(money(receivables ? remaining : invoice.total)).font(.system(size: 13, weight: .semibold))
                        if remaining > 0 && remaining < invoice.total {
                            Text(receivables ? "Z " + money(invoice.total) : "Zbývá " + money(remaining)).font(.caption)
                                .foregroundStyle(Desk.accent)
                        }
                    }.monospacedDigit().frame(width: 124, alignment: .trailing)
                    Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(Desk.muted).frame(width: 10)
                }.padding(.horizontal, 16).frame(minHeight: 49).contentShape(Rectangle())
            }.buttonStyle(DeskRowButton())
                .id(invoice.id)
                .focused($focusedInvoice, equals: RowFocus(id: invoice.id, receivable: receivables))
                .onKeyPress(.return) {
                    selectedInvoice = invoice
                    return .handled
                }
                .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                    guard let index = invoices.firstIndex(where: { $0.id == invoice.id }) else {
                        return .ignored
                    }
                    let next = index + (key.key == .downArrow ? 1 : -1)
                    guard invoices.indices.contains(next) else { return .ignored }
                    focusedInvoice = RowFocus(id: invoices[next].id, receivable: receivables)
                    return .handled
                }
            Divider()
        }
    }
    private var firstInvoice: some View {
        ContentUnavailableView(
            "Vystavte první fakturu", systemImage: "doc.badge.plus",
            description: Text("Vytvořte nový doklad nebo importujte dosavadní PDF."))
    }
    @ViewBuilder private var emptyInvoices: some View {
        if store.invoices.isEmpty && filter == .all && search.isEmpty {
            firstInvoice
        } else {
            ContentUnavailableView {
                Label("Žádné odpovídající faktury", systemImage: "doc.text.magnifyingglass")
            } description: {
                Text("Změňte hledání nebo vyberte jiný stav úhrady.")
            } actions: {
                Button("Zrušit filtry") { showAll(.all) }.buttonStyle(DeskSecondaryButton())
            }
        }
    }
    private var errorPresented: Binding<Bool> { Binding(get: { error != nil }, set: { if !$0 { error = nil } }) }
    private func perform(_ action: () throws -> Void) { do { try action() } catch { self.error = error.localizedDescription } }
    private func showIssued(_ id: UUID) {
        showAll(.all)
        pendingInvoiceID = id
    }
    private func presentIssued() {
        if let id = pendingInvoiceID {
            pendingInvoiceID = nil
            selectedInvoice = (store.invoices + store.archivedInvoices).first { $0.id == id }
        }
    }
    private func exportBackup() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = Brand.name + "-zaloha.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        backupTask = "Exportuji zálohu…"
        Task {
            defer { backupTask = "" }
            do { try await store.writeBackup(to: url) } catch { self.error = error.localizedDescription }
        }
    }
    private func chooseRestore() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, UTType(filenameExtension: "fakturabackup") ?? .data]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        backupTask = "Kontroluji obsah zálohy…"
        Task {
            defer { backupTask = "" }
            do {
                let (data, summary) = try await Task.detached {
                    let data = try Data(contentsOf: url)
                    return (data, try AppStore.describeBackup(data))
                }.value
                restoreSummary = summary
                pendingRestore = data
            } catch { self.error = error.localizedDescription }
        }
    }
}

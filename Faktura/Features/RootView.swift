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

struct RootView: View {
    @ObservedObject var store: AppStore
    @State private var section: WorkspaceSection
    init(store: AppStore, initialSection: WorkspaceSection = .invoices) {
        self.store = store
        _section = State(initialValue: initialSection)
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
    private func filtered(_ balances: [UUID: Decimal]) -> [IssuedInvoice] {
        let source = filter == .archive ? store.archivedInvoices : store.invoices
        return source.filter { invoice in
            let remaining = balances[invoice.id, default: invoice.total]
            let matchesStatus =
                filter == .archive || filter == .all || (filter == .unpaid && remaining > 0)
                || (filter == .paid && remaining == 0) || (filter == .overdue && remaining > 0 && overdue(invoice))
            return matchesStatus
                && (search.isEmpty || "\(invoice.number) \(invoice.customer.name)".localizedStandardContains(search))
        }.sorted(by: sorted)
    }
    private func overdue(_ invoice: IssuedInvoice) -> Bool { invoice.dueDate.date() < Calendar.current.startOfDay(for: Date()) }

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
            BrandMark().frame(width: 44, height: 44).foregroundStyle(Desk.accent)
            Text("První faktura v Zapsáno").font(.largeTitle.bold())
            Text("Pro české neplátce DPH · Jedna firma · Koruny").foregroundStyle(Desk.muted)
            Divider()
            Label(
                store.company.hasValidICO ? "Doplňte bankovní účet v části Platby." : "Vyplňte údaje firmy a účet pro převody.",
                systemImage: "building.2")
            Button("Nastavit firmu", systemImage: "arrow.right") { section = .settings }.buttonStyle(DeskPrimaryButton())
            HStack {
                Button("Převést z iDokladu…") { importing = true }
                Button("Obnovit ze zálohy…", action: chooseRestore)
            }.buttonStyle(DeskSecondaryButton())
            Button("Začít konceptem") { newInvoice = true }.buttonStyle(.link)
        }.padding(36).frame(maxWidth: 560, alignment: .leading).background(Desk.surface, in: RoundedRectangle(cornerRadius: 16))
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
            HStack(spacing: 10) {
                BrandMark().frame(width: 23, height: 23).foregroundStyle(Desk.accent)
                Text(Brand.name).font(.system(size: 19, weight: .semibold)).fixedSize()
                Spacer()
                Button("Skrýt navigaci", systemImage: "sidebar.left") { sidebarVisible = false }.labelStyle(.iconOnly)
                    .buttonStyle(.plain)
            }.padding(.horizontal, 16).padding(.top, 24).padding(.bottom, 24)
            VStack(alignment: .leading, spacing: 5) {
                Text(store.company.name.isEmpty ? "Vaše podnikání" : store.company.name)
                    .font(.system(size: 12, weight: .medium)).lineLimit(2)
                Text(
                    store.company.registrationNumber.isEmpty
                        ? "Nastavte údaje dodavatele" : "IČO \(store.company.registrationNumber)"
                )
                .font(.system(size: 11)).foregroundStyle(Desk.muted)
            }.padding(.horizontal, 22).padding(.bottom, 24)
            nav(.overview, icon: "chart.bar.xaxis")
            nav(.invoices, icon: "doc.text")
            nav(.clients, icon: "person.2")
            nav(.catalog, icon: "list.bullet.rectangle")
            Spacer()
            nav(.settings, icon: "slider.horizontal.3").keyboardShortcut(",")
            Divider().padding(.horizontal, 22).padding(.vertical, 16)
            Label("Uloženo na tomto Macu", systemImage: "internaldrive")
                .font(.system(size: 11)).foregroundStyle(Desk.muted).padding(.horizontal, 22).padding(.bottom, 22)
        }.frame(width: 205).background(Desk.canvas)
    }
    private func nav(_ title: WorkspaceSection, icon: String) -> some View {
        Button {
            if section == .settings { destination = title } else { section = title }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 15)).frame(width: 20)
                Text(title.rawValue).font(.system(size: 13, weight: section == title ? .medium : .regular))
                Spacer()
            }.padding(.horizontal, 12).frame(height: 36)
                .foregroundStyle(section == title ? Color.primary : Desk.muted)
                .background(section == title ? Desk.selection : .clear, in: RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.plain).padding(.horizontal, 12).padding(.bottom, 4)
            .accessibilityAddTraits(section == title ? .isSelected : [])
    }
    private var overview: some View {
        let currentBalances = balances
        let pending = store.invoices.filter { currentBalances[$0.id, default: $0.total] > 0 }.sorted { $0.dueDate < $1.dueDate }
        return ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    DeskHeading(title: "Přehled", subtitle: "Vystavené faktury a pohledávky k dnešnímu dni")
                    Spacer()
                    newButton
                }
                metrics(currentBalances)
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
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Čeká na úhradu").font(.system(size: 15, weight: .semibold))
                        Text("\(pending.count)").font(.system(size: 12)).foregroundStyle(Desk.muted)
                        Spacer()
                        if !pending.isEmpty { Button("Všechny pohledávky") { showAll(.unpaid) }.buttonStyle(.link) }
                    }
                    if pending.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.circle").foregroundStyle(Desk.muted)
                            Text(
                                store.invoices.isEmpty
                                    ? "Pohledávky se objeví po vystavení první faktury."
                                    : "Všechny vystavené faktury jsou uhrazené."
                            )
                            .font(.system(size: 13)).foregroundStyle(Desk.muted)
                            Spacer()
                        }.padding(20).background(Desk.surface, in: RoundedRectangle(cornerRadius: 8))
                    } else {
                        VStack(spacing: 0) {
                            tableHeader(true)
                            invoiceRows(Array(pending.prefix(5)), currentBalances, receivables: true)
                        }
                        .background(Desk.surface, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Poslední doklady").font(.system(size: 15, weight: .semibold))
                        Spacer()
                        Button("Všechny faktury") { showAll(.all) }.buttonStyle(.link)
                    }
                    VStack(spacing: 0) {
                        if store.invoices.isEmpty {
                            emptyInvoices
                        } else {
                            invoiceRows(Array(store.invoices.sorted(by: sorted).prefix(4)), currentBalances)
                        }
                    }.background(Desk.surface, in: RoundedRectangle(cornerRadius: 8))
                }
            }.padding(24)
        }.background(Desk.canvas)
    }
    private var newButton: some View {
        Button("Nová faktura", systemImage: "plus") { newInvoice = true }
            .buttonStyle(DeskPrimaryButton()).keyboardShortcut("n", modifiers: .command)
    }
    private func metrics(_ balances: [UUID: Decimal]) -> some View {
        let unpaid = store.invoices.reduce(Decimal.zero) { $0 + balances[$1.id, default: $1.total] }
        let late = store.invoices.filter(overdue).reduce(Decimal.zero) { $0 + balances[$1.id, default: $1.total] }
        return HStack(spacing: 0) {
            metric(
                "Zbývá uhradit", value: unpaid, detail: "Ze všech vystavených faktur",
                color: unpaid > 0 ? Desk.accent : Desk.muted, prominent: true)
            Divider().padding(.vertical, 20)
            metric("Po splatnosti", value: late, detail: "K dnešnímu dni", color: late > 0 ? Desk.warning : Desk.muted)
            Divider().padding(.vertical, 20)
            metric(
                "Celkem vystaveno", value: store.invoices.reduce(0) { $0 + $1.total },
                detail: "Doklady · \(store.invoices.count)", color: .primary)
        }.frame(height: 112).background(Desk.surface, in: RoundedRectangle(cornerRadius: 8))
    }
    private func metric(_ title: String, value: Decimal, detail: String, color: Color, prominent: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 12)).foregroundStyle(Desk.muted)
            Text(money(value)).font(.system(size: prominent ? 29 : 22, weight: .semibold))
                .monospacedDigit().foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.75)
            Text(detail).font(.system(size: 11)).foregroundStyle(Desk.muted)
        }.padding(.horizontal, 20).frame(maxWidth: .infinity, alignment: .leading)
    }
    private var invoicesView: some View {
        let currentBalances = balances
        let rows = filtered(currentBalances)
        let remaining = rows.reduce(Decimal.zero) { $0 + currentBalances[$1.id, default: $1.total] }
        return VStack(alignment: .leading, spacing: 20) {
            HStack {
                DeskHeading(
                    title: "Faktury", subtitle: "Vystavené · \(store.invoices.count)     Koncepty · \(store.drafts.count)")
                Spacer()
                Button("Import PDF", systemImage: "square.and.arrow.down") { importing = true }.buttonStyle(DeskSecondaryButton())
                newButton
            }
            VStack(spacing: 0) {
                HStack(spacing: 16) {
                    HStack(spacing: 0) {
                        ForEach(InvoiceFilter.allCases, id: \.self) { value in
                            Button {
                                filter = value
                            } label: {
                                VStack(spacing: 10) {
                                    Text(value.rawValue).font(.system(size: 12, weight: filter == value ? .medium : .regular))
                                        .foregroundStyle(filter == value ? Color.primary : Desk.muted)
                                    Rectangle().fill(filter == value ? Desk.primary : .clear).frame(height: 2)
                                }.padding(.horizontal, 5).padding(.top, 10)
                            }.buttonStyle(.plain).accessibilityAddTraits(filter == value ? .isSelected : [])
                        }
                    }
                    Spacer(minLength: 0)
                    DeskSearchField(placeholder: "Číslo nebo odběratel", text: $search).frame(width: 175).padding(.bottom, 5)
                }
                Divider()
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
                }.background(Desk.surface, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Desk.line))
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
            }.background(Desk.surface, in: RoundedRectangle(cornerRadius: 8))
        }
    }
    private func tableHeader(_ receivables: Bool) -> some View {
        HStack(spacing: 12) {
            Text("Číslo").frame(width: 94, alignment: .leading)
            Text("Odběratel").frame(maxWidth: .infinity, alignment: .leading)
            Text("Splatnost").frame(width: 85, alignment: .trailing)
            Text("Stav").frame(width: 112, alignment: .leading)
            Text(receivables ? "Zbývá" : "Celkem").frame(width: 124, alignment: .trailing)
            Spacer().frame(width: 10)
        }.font(.system(size: 11)).foregroundStyle(Desk.muted).padding(.horizontal, 16).frame(height: 36)
    }
    private func invoiceRows(_ invoices: [IssuedInvoice], _ balances: [UUID: Decimal], receivables: Bool = false) -> some View {
        return ForEach(invoices) { invoice in
            let remaining = balances[invoice.id, default: invoice.total]
            Button {
                selectedInvoice = invoice
            } label: {
                HStack(spacing: 12) {
                    Text(invoice.number).font(.system(size: 13, weight: .medium)).lineLimit(1).help(invoice.number).frame(
                        width: 94, alignment: .leading)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(invoice.customer.name).font(.system(size: 13)).lineLimit(1).help(invoice.customer.name)
                        Text("Vystaveno \(dayText(invoice.issueDate))").font(.system(size: 11)).foregroundStyle(Desk.muted)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Text(dayText(invoice.dueDate)).font(.system(size: 12)).monospacedDigit().foregroundStyle(Desk.muted).frame(
                        width: 85, alignment: .trailing)
                    StatusBadge(
                        label: remaining == 0
                            ? "Uhrazeno"
                            : (overdue(invoice) ? "Po splatnosti" : (remaining < invoice.total ? "Část uhrazena" : "Neuhrazeno")),
                        color: remaining > 0 && overdue(invoice) ? Desk.warning : Desk.muted
                    ).frame(width: 112, alignment: .leading)
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(money(receivables ? remaining : invoice.total)).font(.system(size: 13, weight: .semibold))
                        if remaining > 0 && remaining < invoice.total {
                            Text(receivables ? "Z " + money(invoice.total) : "Zbývá " + money(remaining)).font(.caption)
                                .foregroundStyle(Desk.accent)
                        }
                    }.monospacedDigit().frame(width: 124, alignment: .trailing)
                    Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(Desk.muted).frame(width: 10)
                }.padding(.horizontal, 16).frame(minHeight: 56).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .id(invoice.id)
                .focused($focusedInvoice, equals: RowFocus(id: invoice.id, receivable: receivables))
                .onKeyPress(.return) {
                    selectedInvoice = invoice
                    return .handled
                }
                .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                    guard section == .invoices, let index = invoices.firstIndex(where: { $0.id == invoice.id }) else {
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
    private var emptyInvoices: some View {
        let firstRun = store.invoices.isEmpty && filter == .all && search.isEmpty
        return VStack(spacing: 12) {
            Text(firstRun ? "Vystavte první fakturu" : "Žádné odpovídající faktury").font(.system(size: 16, weight: .medium))
            Text(
                firstRun
                    ? "Vystavte první doklad nebo importujte dosavadní PDF." : "Změňte hledání nebo vyberte jiný stav úhrady."
            )
            .font(.system(size: 12)).foregroundStyle(Desk.muted)
            if !firstRun {
                Button("Zrušit filtry") {
                    search = ""
                    filter = .all
                }.buttonStyle(DeskSecondaryButton())
            }
        }.padding(32).frame(maxWidth: .infinity)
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

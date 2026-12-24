import FakturaCore
import SwiftUI

private struct LineInput: Identifiable, Equatable {
    var id: UUID
    var title: String
    var quantity: String
    var unit: String
    var price: String
    init(_ line: InvoiceLine = InvoiceLine()) {
        id = line.id
        title = line.description
        quantity = decimalText(line.quantity)
        unit = line.unit
        price = decimalText(line.unitPrice)
    }
    func value() throws -> InvoiceLine {
        InvoiceLine(
            id: id, description: title, quantity: try DecimalInput.parse(quantity), unit: unit,
            unitPrice: try DecimalInput.parse(price))
    }
    var total: String { (try? value().total()).map(money) ?? "—" }
}

struct InvoiceEditor: View {
    @ObservedObject var store: AppStore
    let existing: InvoiceDraft?
    var editingInvoiceID: UUID? = nil
    var onIssued: (UUID) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var draftID = UUID()
    @State private var customer = Party()
    @State private var supplier = Party()
    @State private var selectedClient: UUID?
    @State private var lines = [LineInput()]
    @State private var issued = Date()
    @State private var due = Date()
    @State private var customDue = false
    @State private var automatic = true
    @State private var saveCustomer = false
    @State private var showParty = false
    @State private var original: InvoiceDraft?
    @State private var initialCompany: Party?
    @State private var expected: InvoiceDraft?
    @State private var clientSearch = ""
    @FocusState private var invalidLine: UUID?
    @State private var conflict = false
    private var requested: String? { automatic ? nil : number }
    private var matches: [ClientRecord] {
        store.clients.filter {
            !$0.archived
                && (clientSearch.isEmpty
                    || ($0.party.name + " " + $0.party.registrationNumber).localizedStandardContains(clientSearch))
        }
    }
    @State private var note = ""
    @State private var symbol = ""
    @State private var constantSymbol = ""
    @State private var paymentTerms = ""
    @State private var number = ""
    @State private var discount = "0"
    @State private var error: String?
    @State private var confirmIssue = false
    @State private var confirmClose = false
    @State private var previewPDF: Data?
    @State private var initialized = false
    @State private var choosingCatalogItem = false
    @State private var catalogFeedback: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                DeskHeading(
                    title: editingInvoiceID != nil ? "Upravit fakturu" : (existing == nil ? "Nová faktura" : "Upravit koncept"),
                    subtitle: editingInvoiceID != nil
                        ? "Změny uložíme včetně aktualizovaného PDF. Předchozí stav zůstane v bezpečnostní kopii."
                        : "Odběratel, položky a hotovo. Údaje dodavatele se doplní z nastavení.")
                Spacer()
                StatusBadge(label: editingInvoiceID == nil ? "Koncept" : "Úprava dokladu", color: .secondary)
            }.padding(.horizontal, 30).padding(.vertical, 24)
            Divider()
            ScrollView {
                HStack(alignment: .top, spacing: 24) {
                    VStack(spacing: 20) {
                        DeskCard(title: "Odběratel") {
                            if !store.clients.isEmpty {
                                HStack {
                                    DeskSearchField(placeholder: "Hledat jméno nebo IČO", text: $clientSearch)
                                    Menu("Vybrat klienta") {
                                        ForEach(matches) { client in
                                            Button(client.party.name + " · " + client.party.registrationNumber) {
                                                selectedClient = client.id
                                                customer = client.party
                                                showParty = false
                                                saveCustomer = false
                                            }
                                        }
                                        if matches.isEmpty { Text("Žádná shoda") }
                                    }.fixedSize()
                                }
                            }
                            DisclosureGroup(isExpanded: $showParty) {
                                PartyFields(party: $customer).padding(.top, 10)
                                if selectedClient == nil && editingInvoiceID == nil {
                                    Toggle("Při vystavení uložit do klientů", isOn: $saveCustomer)
                                } else if let selectedClient,
                                    store.clients.first(where: { $0.id == selectedClient })?.party != customer
                                {
                                    Text("Tato změna platí pouze pro doklad.").font(.caption)
                                }
                            } label: {
                                Text(customer.name.isEmpty ? "Zadat údaje odběratele" : customer.name)
                            }
                        }
                        DeskCard(title: "Co fakturujete") {
                            HStack {
                                Button("Vybrat z ceníku", systemImage: "list.bullet.rectangle") { choosingCatalogItem = true }
                                    .buttonStyle(DeskSecondaryButton())
                                Spacer()
                                if let catalogFeedback {
                                    Text(catalogFeedback).font(.system(size: 11)).foregroundStyle(Desk.accent)
                                }
                            }
                            HStack(spacing: 8) {
                                Text("POPIS").frame(maxWidth: .infinity, alignment: .leading)
                                Text("MNOŽ.").frame(width: 50)
                                Text("JEDN.").frame(width: 40)
                                Text("CENA / JEDN.").frame(width: 90, alignment: .trailing)
                                Spacer().frame(width: 24)
                            }.font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                            ForEach($lines) { $line in
                                VStack(spacing: 6) {
                                    HStack(alignment: .top, spacing: 8) {
                                        TextField("Popis služby nebo zboží", text: $line.title, axis: .vertical).focused(
                                            $invalidLine, equals: line.id
                                        ).lineLimit(1...4).frame(maxWidth: .infinity).accessibilityLabel("Popis položky")
                                        TextField("1", text: $line.quantity).frame(width: 50).accessibilityLabel("Množství")
                                        TextField("ks", text: $line.unit).frame(width: 40).accessibilityLabel("Jednotka")
                                        TextField("0,00", text: $line.price).multilineTextAlignment(.trailing).frame(width: 90)
                                            .accessibilityLabel("Jednotková cena v CZK")
                                        Button(role: .destructive) {
                                            lines.removeAll { $0.id == line.id }
                                        } label: {
                                            Image(systemName: "minus.circle").foregroundStyle(.secondary)
                                        }.buttonStyle(.plain).frame(width: 24).accessibilityLabel("Odebrat položku")
                                    }.textFieldStyle(.roundedBorder).font(.system(size: 13))
                                    if (try? line.value().total()) == nil && (!line.title.isEmpty || error != nil) {
                                        Text("Zkontrolujte popis, kladné množství a nezápornou cenu.").font(.caption)
                                            .foregroundStyle(.red)
                                    }
                                    HStack {
                                        Button("Uložit do ceníku") { saveToCatalog(line) }.buttonStyle(.link).font(
                                            .system(size: 11)
                                        )
                                        .help("Uloží popis, jednotku a jednotkovou cenu pro příští faktury.")
                                        Spacer()
                                        Text(line.total).font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                                            .padding(.trailing, 32)
                                    }
                                }
                            }
                            Button("Přidat položku", systemImage: "plus") {
                                lines.append(LineInput(InvoiceLine(unit: store.preferences.unit)))
                            }.buttonStyle(.link).font(.system(size: 12))
                        }
                        if editingInvoiceID != nil {
                            DeskCard(title: "Dodavatel") {
                                DisclosureGroup("Upravit údaje na této faktuře") {
                                    PartyFields(party: $supplier, supplier: true).padding(.top, 12)
                                }
                            }
                        }
                        DisclosureGroup("Texty na faktuře") {
                            DeskField(label: "Úvodní text", text: $note, multiline: true)
                            DeskField(label: "Platební podmínky", text: $paymentTerms, multiline: true)
                        }.padding().background(Desk.surface, in: RoundedRectangle(cornerRadius: 8))
                    }.padding(.bottom, 20)
                    VStack(spacing: 18) {
                        DeskCard(title: "Doklad") {
                            DeskField(
                                label: "Číslo faktury",
                                text: Binding(
                                    get: { number },
                                    set: {
                                        number = $0
                                        automatic = false
                                    }), placeholder: store.nextInvoiceNumber)
                            if !automatic && editingInvoiceID == nil {
                                Button("Použít automatické číslo") {
                                    number = store.nextInvoiceNumber
                                    automatic = true
                                }.buttonStyle(.link)
                            }
                            Text("Můžete přepsat. Duplicity ohlídáme.").font(.system(size: 11)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Divider()
                            DatePicker(
                                "Vystavení",
                                selection: Binding(
                                    get: { issued },
                                    set: {
                                        issued = $0
                                        if !customDue { due = store.preferences.dueDate(from: $0) }
                                    }), displayedComponents: .date
                            ).font(.system(size: 12))
                            DatePicker(
                                "Splatnost",
                                selection: Binding(
                                    get: { due },
                                    set: {
                                        due = $0
                                        customDue = true
                                    }), displayedComponents: .date
                            ).font(.system(size: 12))
                            DeskField(label: "Variabilní symbol", text: $symbol, placeholder: number.filter(\.isNumber))
                            DeskField(label: "Konstantní symbol", text: $constantSymbol, placeholder: "Nepovinný")
                        }
                        DeskCard(title: "K úhradě") {
                            DeskField(label: "Sleva v Kč", text: $discount, placeholder: "0,00")
                            Text("Zadejte přesnou částku, kterou odečteme z faktury.").font(.system(size: 11)).foregroundStyle(
                                .secondary
                            ).fixedSize(horizontal: false, vertical: true)
                            Divider()
                            Text(previewTotal).font(.system(size: 27, weight: .semibold)).foregroundStyle(Desk.accent)
                                .monospacedDigit()
                            Text("CZK · Nejste plátce DPH").font(.system(size: 11)).foregroundStyle(.secondary)
                            if let adjustment = existing?.adjustment, adjustment != 0 {
                                Text("\(existing?.adjustmentDescription ?? "Úprava částky"): \(money(adjustment))").font(
                                    .system(size: 11)
                                ).foregroundStyle(.secondary)
                            }
                        }
                        if supplier.name.isEmpty {
                            Label(
                                "Nejprve vyplňte svou firmu v Nastavení. Koncept můžete uložit už teď.",
                                systemImage: "info.circle"
                            ).font(.system(size: 12)).foregroundStyle(.secondary)
                        } else {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("DODAVATEL").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                                Text(supplier.name).font(.system(size: 12, weight: .medium))
                                Text("IČO \(supplier.registrationNumber)").font(.system(size: 11)).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8)
                        }
                    }.frame(width: 270)
                }.padding(.horizontal, 30).padding(.vertical, 24)
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if let error { Label(error, systemImage: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(.red) }
                if conflict {
                    Button("Uložit jako samostatný koncept") {
                        draftID = UUID()
                        expected = nil
                        number = store.nextInvoiceNumber
                        automatic = true
                        save(issue: false)
                    }
                }
                if editingInvoiceID == nil && !supplier.readyToInvoice {
                    Text("Před vystavením doplňte firmu a účet v Nastavení. Koncept můžete uložit.").font(.caption)
                        .foregroundStyle(Desk.warning)
                } else if let warning = qrWarning {
                    Text(warning).font(.caption).foregroundStyle(Desk.warning)
                }
                HStack {
                    Button("Zavřít") {
                        if let current = try? makeDraft(), current == original { dismiss() } else { confirmClose = true }
                    }.buttonStyle(DeskSecondaryButton()).keyboardShortcut(.cancelAction)
                    Spacer()
                    Text(previewTotal).font(.title3.bold().monospacedDigit()).foregroundStyle(Desk.accent)
                    Button("Náhled PDF", systemImage: "doc.text.magnifyingglass", action: showPreview).buttonStyle(
                        DeskSecondaryButton())
                    if editingInvoiceID == nil {
                        Button("Uložit koncept") { save(issue: false) }.buttonStyle(DeskSecondaryButton())
                    }
                    Button(editingInvoiceID == nil ? "Vystavit fakturu" : "Uložit změny") {
                        do {
                            _ = try validatedInvoice()
                            error = nil
                            confirmIssue = true
                        } catch { self.error = error.localizedDescription }
                    }.buttonStyle(DeskPrimaryButton())
                }
            }.padding(.horizontal, 30).padding(.vertical, 18).background(Desk.surface)
        }.frame(
            width: min(1040, (NSScreen.main?.visibleFrame.width ?? 1200) - 48),
            height: min(720, (NSScreen.main?.visibleFrame.height ?? 900) - 100)
        ).background(Desk.canvas)
            .interactiveDismissDisabled()
            .onAppear {
                guard !initialized else { return }
                initialized = true
                do {
                    let input = try existing ?? store.preferences.draft(company: store.company)
                    initialCompany = store.company
                    if store.drafts.contains(where: { $0.id == input.id }) { expected = input }
                    number = input.requestedNumber ?? store.nextInvoiceNumber
                    automatic = input.requestedNumber == nil && editingInvoiceID == nil
                    supplier = editingInvoiceID == nil ? store.company : input.supplier
                    if existing != nil && supplier != input.supplier {
                        error = "Údaje dodavatele se změnily. Zkontrolujte náhled před vystavením."
                    }
                    discount = decimalText(input.discountAmount ?? 0)
                    paymentTerms = input.paymentTerms ?? ""
                    constantSymbol = input.constantSymbol ?? ""
                    draftID = input.id
                    customer = input.customer
                    lines = input.lines.map(LineInput.init)
                    issued = input.issueDate.date()
                    due = input.dueDate.date()
                    note = input.note
                    customDue =
                        existing != nil && !Calendar.current.isDate(due, inSameDayAs: store.preferences.dueDate(from: issued))
                    symbol = input.variableSymbol == number.filter(\.isNumber) ? "" : input.variableSymbol
                    original = try makeDraft()
                } catch { self.error = error.localizedDescription }
            }
            .onChange(of: store.nextInvoiceNumber) { if automatic && !confirmIssue { number = store.nextInvoiceNumber } }
            .sheet(isPresented: Binding(get: { previewPDF != nil }, set: { if !$0 { previewPDF = nil } })) {
                VStack(spacing: 0) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Náhled faktury \(number)").font(.headline)
                            Text("Náhled nic neukládá ani nerezervuje číslo faktury.").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Zavřít náhled") { previewPDF = nil }.buttonStyle(DeskSecondaryButton()).keyboardShortcut(
                            .cancelAction)
                    }.padding(20)
                    Divider()
                    if let previewPDF { PDFPreview(data: previewPDF) }
                }.frame(width: 800, height: min(760, (NSScreen.main?.visibleFrame.height ?? 900) - 100)).background(Desk.canvas)
            }
            .sheet(isPresented: $choosingCatalogItem) {
                CatalogPickerView(store: store, select: insertCatalogItem)
            }
            .confirmationDialog(
                editingInvoiceID == nil ? "Vystavit fakturu \(number)?" : "Uložit změny faktury \(number)?",
                isPresented: $confirmIssue
            ) {
                Button(editingInvoiceID == nil ? "Vystavit fakturu" : "Uložit změny") { save(issue: true) }
            } message: {
                Text("\(customer.name) · \(previewTotal)\nDoklad bude uložený s tímto číslem a údaji.")
            }
            .confirmationDialog("Zavřít editor?", isPresented: $confirmClose) {
                if editingInvoiceID == nil { Button("Uložit koncept a zavřít") { save(issue: false) } }
                Button("Zahodit neuložené změny", role: .destructive) { dismiss() }
            } message: {
                Text("Neuložené změny se při zavření ztratí.")
            }
    }
    private var previewTotal: String { (try? makeDraft().total()).map(money) ?? "—" }
    private func insertCatalogItem(_ item: CatalogItem) {
        let input = LineInput(InvoiceLine(description: item.description, quantity: 1, unit: item.unit, unitPrice: item.unitPrice))
        if let index = lines.firstIndex(where: {
            $0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (try? DecimalInput.parse($0.price)) == 0
                && (try? DecimalInput.parse($0.quantity)) == 1
        }) {
            lines[index] = input
        } else {
            lines.append(input)
        }
        catalogFeedback = "Položka vložena do faktury."
    }
    private func saveToCatalog(_ line: LineInput) {
        do {
            let item = CatalogItem(description: line.title, unit: line.unit, unitPrice: try DecimalInput.parse(line.price))
            try store.saveCatalogItem(item)
            catalogFeedback = "Položka je uložená v ceníku."
            error = nil
        } catch { self.error = error.localizedDescription }
    }
    private var qrWarning: String? {
        guard store.preferences.qr, let draft = try? makeDraft(),
            let invoice = try? IssuedInvoice.issue(draft: draft, number: number), invoice.total > 0
        else { return nil }
        do {
            _ = try QRPayment.payload(invoice: invoice)
            return nil
        } catch { return "PDF bude bez QR. " + error.localizedDescription }
    }
    private func validatedInvoice() throws -> IssuedInvoice {
        if customer.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || customer.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            showParty = true
            throw customer.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? BillingError.missingParty : BillingError.missingPartyAddress
        }
        if let bad = lines.first(where: { (try? $0.value().total()) == nil }) {
            invalidLine = bad.id
            throw BillingError.invalidLine
        }
        return try store.preview(makeDraft(), number: requested, replacingID: editingInvoiceID)
    }
    private func showPreview() {
        do {
            previewPDF = try InvoicePDFRenderer.render(invoice: validatedInvoice(), preferences: store.preferences)
            error = nil
        } catch { self.error = error.localizedDescription }
    }
    private func makeDraft() throws -> InvoiceDraft {
        var draft = try InvoiceDraft(
            id: draftID, supplier: supplier, customer: customer, lines: lines.map { try $0.value() },
            issueDate: CalendarDate(date: issued), dueDate: CalendarDate(date: due), note: note, variableSymbol: symbol)
        draft.paymentTerms = paymentTerms
        draft.constantSymbol = constantSymbol
        let discountValue = try DecimalInput.parse(discount)
        guard discountValue >= 0, BillingMath.rounded(discountValue) == discountValue else { throw EditorError.invalidDiscount }
        let carriedAdjustment = existing?.adjustment ?? 0
        draft.discountAmount = discountValue
        draft.adjustment = carriedAdjustment == 0 ? nil : carriedAdjustment
        draft.adjustmentDescription = carriedAdjustment == 0 ? nil : existing?.adjustmentDescription
        draft.requestedNumber = requested
        return draft
    }
    private func save(issue: Bool) {
        do {
            let draft = try makeDraft()
            if issue {
                let invoice: IssuedInvoice
                if let id = editingInvoiceID {
                    invoice = try store.updateInvoice(id: id, draft: draft, number: number, expectedDraft: existing)
                } else {
                    guard initialCompany == store.company, !automatic || number == store.nextInvoiceNumber else {
                        throw StoreError.staleDraft
                    }
                    invoice = try store.issue(draft: draft, number: requested, expected: expected, saveCustomer: saveCustomer)
                }
                onIssued(invoice.id)
                dismiss()
            } else {
                try store.saveDraft(draft, expected: expected)
                dismiss()
            }
        } catch {
            self.error = error.localizedDescription
            conflict = editingInvoiceID == nil && (error as? StoreError == .staleDraft || error as? StoreError == .issuedDraft)
        }
    }
}

enum EditorError: LocalizedError {
    case invalidDiscount
    var errorDescription: String? { "Slevu zadejte jako kladnou částku v Kč s nejvýše dvěma desetinnými místy." }
}

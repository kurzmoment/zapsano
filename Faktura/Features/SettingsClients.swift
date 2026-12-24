import FakturaCore
import SwiftUI
import UniformTypeIdentifiers

struct PartyFields: View {
    @Binding var party: Party
    var supplier = false
    var includeBank = true
    @State private var loading = false
    @State private var lookupError: String?
    @State private var proposed: Party?
    @State private var lookupTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .bottom, spacing: 12) {
                DeskField(label: "IČO", text: $party.registrationNumber, placeholder: "8 číslic")
                Button {
                    lookup()
                } label: {
                    HStack(spacing: 7) {
                        if loading { ProgressView().controlSize(.small) }
                        Text(loading ? "Hledám…" : "Doplnit z ARES")
                    }
                }.buttonStyle(DeskSecondaryButton()).disabled(loading || !party.hasValidICO)
            }
            if let lookupError { Text(lookupError).font(.system(size: 12)).foregroundStyle(.red) }
            DeskField(label: "Název firmy / jméno", text: $party.name, placeholder: "Např. Jan Novák")
            DeskField(label: "Fakturační adresa", text: $party.address, placeholder: "Ulice a číslo, PSČ, město", multiline: true)
            HStack(alignment: .top, spacing: 14) {
                DeskField(label: "DIČ · nepovinné", text: $party.taxNumber, placeholder: "CZ…")
                DeskField(label: "E-mail · nepovinný", text: $party.email, placeholder: "email@firma.cz")
            }
            if supplier {
                HStack(alignment: .top, spacing: 14) {
                    DeskField(label: "Telefon · nepovinný", text: optionalText(\.phone), placeholder: "+420…")
                    DeskField(label: "Web · nepovinný", text: optionalText(\.website), placeholder: "www.example.cz")
                }
                if includeBank { BankFields(party: $party) }
            }
        }
        .sheet(item: $proposed) { result in
            VStack(alignment: .leading, spacing: 18) {
                DeskHeading(title: "Údaje z ARES", subtitle: "Zkontrolujte údaje před doplněním do formuláře.")
                DeskCard(title: result.name) {
                    Text("IČO \(result.registrationNumber)")
                    Text(result.address)
                    if !result.taxNumber.isEmpty { Text("DIČ \(result.taxNumber)") }
                }
                if result.taxNumber.isEmpty && !party.taxNumber.isEmpty {
                    Text("ARES neuvádí DIČ. Stávající DIČ zůstane zachované.")
                }
                Text("Nahradíme název a uvedené údaje sídla a DIČ. Kontakt a účet se nezmění.").font(.caption).foregroundStyle(
                    .secondary)
                HStack {
                    Button("Zrušit") { proposed = nil }.buttonStyle(DeskSecondaryButton())
                    Spacer()
                    Button("Použít údaje") {
                        var merged = result
                        merged.email = party.email
                        merged.bankAccount = party.bankAccount
                        merged.iban = party.iban
                        merged.phone = party.phone
                        merged.website = party.website
                        merged.bic = party.bic
                        if merged.taxNumber.isEmpty { merged.taxNumber = party.taxNumber }
                        if merged.address.isEmpty { merged.address = party.address }
                        party = merged
                        proposed = nil
                    }.buttonStyle(DeskPrimaryButton())
                }
            }.padding(28).frame(width: 500)
        }
        .onChange(of: party.registrationNumber) {
            lookupTask?.cancel()
            loading = false
            lookupError = nil
            proposed = nil
        }
        .onDisappear {
            lookupTask?.cancel()
            loading = false
        }
    }
    private func optionalText(_ keyPath: WritableKeyPath<Party, String?>) -> Binding<String> {
        Binding(get: { party[keyPath: keyPath] ?? "" }, set: { party[keyPath: keyPath] = $0.isEmpty ? nil : $0 })
    }
    private func lookup() {
        lookupTask?.cancel()
        loading = true
        lookupError = nil
        let requested = party.registrationNumber
        lookupTask = Task { @MainActor in
            do {
                let result = try await ARESClient().lookup(ico: requested)
                guard !Task.isCancelled, requested == party.registrationNumber else { return }
                proposed = result
            } catch is CancellationError { return } catch { if !Task.isCancelled { lookupError = error.localizedDescription } }
            if !Task.isCancelled { loading = false }
        }
    }
}

// The registry identity is stable while a proposal sheet is visible.
extension Party: @retroactive Identifiable {
    public var id: String { registrationNumber + name }
}

struct BankFields: View {
    @Binding var party: Party
    var body: some View {
        DeskField(label: "Český bankovní účet", text: $party.bankAccount, placeholder: "Číslo účtu / kód banky")
        DeskField(label: "IBAN", text: Binding(get: { party.iban ?? "" }, set: { party.iban = $0 }), placeholder: "CZ…")
        DeskField(label: "BIC / SWIFT · nepovinný", text: Binding(get: { party.bic ?? "" }, set: { party.bic = $0 }))
        if let iban = try? BankAccountDetails.paymentTarget(party) {
            Label(iban, systemImage: "checkmark.circle").monospacedDigit().textSelection(.enabled)
        } else {
            Text("Vyplňte účet nebo IBAN. Pokud zadáte obojí, musí označovat stejný účet.").foregroundStyle(Desk.warning)
        }
    }
}

enum SettingsTab: String, CaseIterable {
    case company = "Firma"
    case payments = "Platby"
    case invoices = "Faktury"
    case pdf = "Vzhled PDF"
    case app = "Aplikace"
    case data = "Data a zálohy"
}
struct SettingsView: View {
    @ObservedObject var store: AppStore
    let backup: () -> Void
    let restore: () -> Void
    @Binding var destination: WorkspaceSection?
    @Binding var section: WorkspaceSection
    @State private var tab = SettingsTab.company
    @State private var party = Party()
    @State private var prefs = InvoicePreferences()
    @State private var year = ""
    @State private var next = ""
    @State private var feedback = ""
    @State private var failure = ""
    @State private var selectedTab: SettingsTab?
    @State private var asking = false
    @State private var baseline: Fields?
    @AppStorage("appearance") private var appearance = "system"
    struct Fields: Equatable {
        let party: Party
        let prefs: InvoicePreferences
        let year: String
        let next: String
    }
    private var fields: Fields { Fields(party: party, prefs: prefs, year: year, next: next) }
    private var dirty: Bool { baseline != nil && baseline != fields }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                DeskHeading(title: "Nastavení", subtitle: "Jedna firma · CZK · Neplátce DPH")
                Spacer()
                if tab != .data && tab != .app {
                    Button("Uložit změny") { save() }.buttonStyle(DeskPrimaryButton()).disabled(!dirty).keyboardShortcut("s")
                }
            }
            Picker(
                "Oblast",
                selection: Binding(
                    get: { tab },
                    set: {
                        selectedTab = $0
                        requestChange()
                    })
            ) {
                ForEach(SettingsTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().accessibilityLabel("Oblast nastavení")
            if !failure.isEmpty {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            } else if !feedback.isEmpty {
                Label(feedback, systemImage: "checkmark.circle").foregroundStyle(Desk.accent)
            }
            if store.needsSequenceConfirmation && tab != .invoices {
                Button("Po obnově je nutné potvrdit číslování →") {
                    selectedTab = .invoices
                    requestChange()
                }.buttonStyle(.link)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch tab {
                    case .company:
                        DeskCard(
                            title: "Dodavatel", subtitle: "Údaje použijeme na nových fakturách. Již vydané doklady se nezmění."
                        ) {
                            PartyFields(party: $party, supplier: true, includeBank: false)
                            if !store.company.name.isEmpty && !store.company.readyToInvoice {
                                Button("Pokračovat k platbám") {
                                    selectedTab = .payments
                                    requestChange()
                                }.buttonStyle(.link)
                            }
                        }
                    case .payments:
                        DeskCard(
                            title: "Bankovní převod",
                            subtitle: "Částky nad nulou vyžadují platný účet. Ověřujeme formát a shodu údajů, nikoli vlastníka."
                        ) {
                            BankFields(party: $party)
                            Toggle("Přidat QR platbu, pokud ji lze vytvořit", isOn: $prefs.qr)
                        }
                    case .invoices:
                        DeskCard(
                            title: "Číselná řada",
                            subtitle: "Porovnejte s posledním vydaným dokladem včetně faktur z jiných aplikací."
                        ) {
                            if store.needsSequenceConfirmation {
                                Label("Po obnově potvrďte následující číslo.", systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(Desk.warning)
                                if let old = store.previousNext {
                                    Text("Před obnovou následovalo \(AppStore.number(year:store.sequenceYear,ordinal:old)).")
                                }
                            }
                            HStack {
                                DeskField(label: "Rok", text: $year)
                                DeskField(label: "Další pořadí", text: $next)
                                if let n = Int(next), let y = Int(year), n > 0 {
                                    Text(AppStore.number(year: y, ordinal: n)).font(.title2.monospacedDigit())
                                }
                            }
                            Button("Potvrdit číselnou řadu") { confirm() }.buttonStyle(DeskSecondaryButton())
                        }
                        DeskCard(
                            title: "Nová faktura",
                            subtitle: "Variabilní symbol odvodíme z čísla faktury. Můžete jej změnit v editoru."
                        ) {
                            Stepper("Splatnost ve dnech · \(prefs.days)", value: $prefs.days, in: 0...365)
                            HStack {
                                DeskField(label: "Výchozí jednotka", text: $prefs.unit)
                                DeskField(label: "Konstantní symbol", text: $prefs.symbol)
                            }
                            DeskField(label: "Úvodní text", text: $prefs.intro, multiline: true)
                            DeskField(label: "Platební podmínky", text: $prefs.terms, multiline: true)
                            Toggle("Automaticky přidávat položky vydaných faktur do ceníku", isOn: $prefs.rememberItems)
                        }
                    case .pdf:
                        HStack(alignment: .top, spacing: 16) {
                            DeskCard(title: "Šablona", subtitle: "Náhled používá vzorového odběratele a částku.") {
                                if let logo = prefs.appearance.logo, let image = NSImage(data: logo) {
                                    Image(nsImage: image).resizable().scaledToFit().frame(height: 48).padding(10).background(
                                        .white)
                                    Button("Odebrat logo") { prefs.appearance.logo = nil }
                                }
                                Button("Vybrat logo…") { pickLogo() }.buttonStyle(DeskSecondaryButton())
                                Text("PNG nebo JPEG · do 2 MB").font(.caption)
                                Picker("Barva", selection: $prefs.appearance.ink) {
                                    ForEach(DocumentAppearance.Ink.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                                }
                                Toggle("Zapsáno v patičce", isOn: $prefs.appearance.footer)
                            }.frame(width: 250)
                            if let pdf = try? sample() {
                                PDFPreview(data: pdf).frame(height: 600)
                            } else {
                                Text("Náhled nelze vytvořit. Zkontrolujte údaje firmy.")
                            }
                        }
                    case .app:
                        DeskCard(title: "Vzhled aplikace", subtitle: "Změna se projeví ihned.") {
                            Picker("Režim", selection: $appearance) {
                                Text("Podle systému").tag("system")
                                Text("Světlý").tag("light")
                                Text("Tmavý").tag("dark")
                            }.pickerStyle(.segmented)
                        }
                    case .data:
                        DeskCard(
                            title: "Vaše data",
                            subtitle: "Zálohy obsahují osobní údaje i PDF a nejsou šifrované. Ukládejte je na bezpečné místo."
                        ) {
                            Button("Exportovat zálohu…", action: backup).buttonStyle(DeskSecondaryButton())
                            Button("Zkontrolovat a obnovit zálohu…", action: restore).buttonStyle(DeskSecondaryButton())
                        }
                        DeskCard(
                            title: "Bezpečnostní kopie",
                            subtitle:
                                "Aplikace uchovává až 20 posledních automatických kopií. Starší kopie z předchozí verze zůstávají zachované."
                        ) {
                            Button("Otevřít složku s daty") { NSWorkspace.shared.open(store.dataFolder) }.buttonStyle(.link)
                            if let copies = try? store.safetyCopies() {
                                ForEach(copies, id: \.self) { url in
                                    let info = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                                    HStack {
                                        if let date = info?.contentModificationDate { Text(date.formatted()) }
                                        Text(reason(url.lastPathComponent))
                                        Spacer()
                                        Text(
                                            ByteCountFormatter.string(
                                                fromByteCount: Int64(info?.fileSize ?? 0), countStyle: .file))
                                        Button("Ukázat") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                                    }
                                }
                            } else {
                                Text("Kopie se nepodařilo načíst.").foregroundStyle(.red)
                            }
                        }
                    }
                }.padding(2)
            }
        }.padding(24).background(Desk.canvas)
            .onAppear { reset() }
            .onChange(of: store.restoration) { reset() }
            .onChange(of: destination) { if destination != nil { requestChange() } }
            .onChange(of: fields) {
                if dirty {
                    feedback = ""
                    failure = ""
                }
            }
            .confirmationDialog("Uložit změny před odchodem?", isPresented: $asking) {
                Button("Uložit") { if save() { change() } }
                Button("Zahodit změny", role: .destructive) { change() }
                Button("Zůstat", role: .cancel) {
                    destination = nil
                    selectedTab = nil
                }
            }
    }
    private func reason(_ name: String) -> String {
        if name.contains("BeforeRestore") { return "Před obnovou" }
        if name.contains("BeforeEdit") { return "Před úpravou" }
        if name.contains("BeforeArchive") { return "Před archivací" }
        return "Před odstraněním"
    }
    private func load() {
        party = store.company
        prefs = store.preferences
        year = String(store.sequenceYear)
        next = String(store.nextNumber)
        baseline = fields
        feedback = ""
        failure = ""
    }
    private func reset() {
        load()
        tab = store.needsSequenceConfirmation ? .invoices : .company
    }
    private func requestChange() { if dirty { asking = true } else { change() } }
    private func change() {
        if let selectedTab { tab = selectedTab }
        if let destination { section = destination }
        destination = nil
        selectedTab = nil
        load()
    }
    private func confirm() {
        do {
            guard let n = Int(next), let y = Int(year) else { throw StoreError.invalidSequence }
            try store.confirmSequence(nextNumber: n, year: y)
            baseline = baseline.map { Fields(party: $0.party, prefs: $0.prefs, year: year, next: next) }
            feedback = "Řada potvrzena."
            failure = ""
        } catch { failure = error.localizedDescription }
    }
    @discardableResult private func save() -> Bool {
        do {
            guard year == baseline?.year, next == baseline?.next else {
                failure = "Nejprve potvrďte změnu číselné řady."
                destination = nil
                selectedTab = nil
                return false
            }
            guard baseline?.party == store.company, baseline?.prefs == store.preferences else { throw StoreError.staleDraft }
            switch tab {
            case .company: try store.saveCompany(party)
            case .payments: try store.savePayments(party, qr: prefs.qr)
            case .pdf, .invoices: try store.savePreferences(prefs)
            default: break
            }
            load()
            feedback = "Změny jsou uložené."
            return true
        } catch {
            failure = error.localizedDescription
            destination = nil
            selectedTab = nil
            return false
        }
    }
    private func pickLogo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max <= 2_000_000 else {
                throw StoreError.invalidLogo
            }
            let data = try Data(contentsOf: url)
            let image = try DocumentAppearance.image(data)
            guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw StoreError.invalidLogo
            }
            prefs.appearance.logo = png
            failure = ""
        } catch { failure = error.localizedDescription }
    }
    private func sample() throws -> Data {
        var draft = try prefs.draft(
            company: party.hasValidICO ? party : Party(name: "Vzorové studio", registrationNumber: "12345678", address: "Praha"))
        draft.customer = Party(name: "Ukázková firma", address: "Brno")
        draft.lines = [InvoiceLine(description: "Konzultace", quantity: 2, unit: prefs.unit, unitPrice: 1200)]
        return try InvoicePDFRenderer.render(
            invoice: IssuedInvoice.issue(draft: draft, number: store.nextInvoiceNumber), preferences: prefs)
    }
}

struct ClientsView: View {
    @ObservedObject var store: AppStore
    @State private var search = ""
    @State private var editingID: UUID?
    @State private var party = Party()
    @State private var showingForm = false
    @State private var error: String?
    @State private var includeArchived = false
    private var clients: [ClientRecord] {
        store.clients.filter {
            (includeArchived || !$0.archived)
                && (search.isEmpty || "\($0.party.name) \($0.party.registrationNumber)".localizedStandardContains(search))
        }.sorted { $0.party.name.localizedStandardCompare($1.party.name) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                DeskHeading(title: "Klienti", subtitle: "Aktivní kontakty · \(store.clients.filter { !$0.archived }.count)")
                Spacer()
                Button("Nový klient", systemImage: "plus") {
                    editingID = nil
                    party = Party()
                    error = nil
                    showingForm = true
                }.buttonStyle(DeskPrimaryButton())
            }
            HStack {
                DeskSearchField(placeholder: "Jméno nebo IČO", text: $search).frame(width: 280)
                Spacer()
                Toggle("Včetně archivovaných", isOn: $includeArchived).toggleStyle(.checkbox).font(.system(size: 12))
            }
            VStack(spacing: 0) {
                HStack(spacing: 16) {
                    Text("Klient").frame(maxWidth: .infinity, alignment: .leading)
                    Text("IČO").frame(width: 85, alignment: .leading)
                    Text("Kontakt").frame(width: 170, alignment: .leading)
                    Spacer().frame(width: 98)
                }.font(.system(size: 11)).foregroundStyle(Desk.muted).padding(.horizontal, 16).frame(height: 36)
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(clients) { client in
                            HStack(spacing: 16) {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 8) {
                                        Text(client.party.name).font(.system(size: 13, weight: .medium)).lineLimit(1).help(
                                            client.party.name)
                                        if client.archived { StatusBadge(label: "Archiv", color: Desk.muted) }
                                    }
                                    Text(client.party.address.replacingOccurrences(of: "\n", with: ", "))
                                        .font(.system(size: 11)).foregroundStyle(Desk.muted).lineLimit(1).help(
                                            client.party.address)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                Text(client.party.registrationNumber.isEmpty ? "—" : client.party.registrationNumber)
                                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(Desk.muted).frame(
                                        width: 85, alignment: .leading)
                                Text(client.party.email.isEmpty ? "—" : client.party.email)
                                    .font(.system(size: 12)).foregroundStyle(Desk.muted).lineLimit(1).help(client.party.email)
                                    .frame(width: 170, alignment: .leading)
                                Button("Upravit") {
                                    editingID = client.id
                                    party = client.party
                                    error = nil
                                    showingForm = true
                                }
                                .buttonStyle(.plain).font(.system(size: 12)).frame(width: 60)
                                Menu {
                                    Button("Upravit údaje") {
                                        editingID = client.id
                                        party = client.party
                                        error = nil
                                        showingForm = true
                                    }
                                    if client.archived {
                                        Button("Obnovit kontakt") {
                                            do { try store.archiveClient(id: client.id, archived: false) } catch {
                                                self.error = error.localizedDescription
                                            }
                                        }
                                    } else {
                                        Button("Archivovat") {
                                            do { try store.archiveClient(id: client.id) } catch {
                                                self.error = error.localizedDescription
                                            }
                                        }
                                    }
                                } label: {
                                    Image(systemName: "ellipsis")
                                }.menuStyle(.borderlessButton).frame(width: 22).accessibilityLabel(
                                    "Další akce klienta \(client.party.name)")
                            }.padding(.horizontal, 16).frame(minHeight: 60)
                            Divider()
                        }
                    }
                }.overlay {
                    if clients.isEmpty {
                        ContentUnavailableView(
                            search.isEmpty ? "Zatím žádní klienti" : "Žádný odpovídající klient", systemImage: "person.2",
                            description: Text(
                                search.isEmpty ? "Přidejte kontakt ručně nebo podle IČO z ARES." : "Zkuste jiné jméno nebo IČO."))
                    }
                }
                Divider()
                HStack {
                    Text("Kontakty · \(clients.count)").font(.system(size: 11)).foregroundStyle(Desk.muted)
                    Spacer()
                }.padding(.horizontal, 16).frame(height: 40)
            }.background(Desk.surface, in: RoundedRectangle(cornerRadius: 8)).overlay(
                RoundedRectangle(cornerRadius: 8).stroke(Desk.line))
        }.padding(24).background(Desk.canvas)
            .sheet(isPresented: $showingForm) {
                VStack(alignment: .leading, spacing: 24) {
                    DeskHeading(
                        title: editingID == nil ? "Nový klient" : "Upravit klienta",
                        subtitle: "Zadejte IČO a načtěte fakturační údaje z ARES.")
                    PartyFields(party: $party)
                    if let error { Text(error).font(.caption).foregroundStyle(.red) }
                    HStack {
                        Button("Zrušit") { showingForm = false }.buttonStyle(DeskSecondaryButton()).keyboardShortcut(
                            .cancelAction)
                        Spacer()
                        Button("Uložit klienta") {
                            do {
                                try store.saveClient(party: party, id: editingID)
                                showingForm = false
                            } catch { self.error = error.localizedDescription }
                        }.buttonStyle(DeskPrimaryButton()).disabled(
                            party.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }.padding(24).frame(width: 540).background(Desk.surface)
            }
            .alert(
                "Operaci se nepodařilo dokončit",
                isPresented: Binding(get: { error != nil && !showingForm }, set: { if !$0 { error = nil } })
            ) {
                Button("OK") { error = nil }
            } message: {
                Text(error ?? "")
            }
    }
}

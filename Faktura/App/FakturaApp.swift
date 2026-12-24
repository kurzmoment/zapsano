import FakturaCore
import SwiftUI
import UniformTypeIdentifiers

extension AppStore {
    func populateDemo() throws {
        guard invoices.isEmpty, archivedInvoices.isEmpty, company.name.isEmpty, drafts.isEmpty else { return }
        let studio = Party(
            name: "Ukázkové studio", registrationNumber: "12345678", address: "Ukázková 12, Praha", email: "studio@example.test",
            bankAccount: "19-2000145399/0000")
        try saveCompany(studio)
        try savePayments(studio, qr: false)
        try savePreferences(InvoicePreferences(unit: "hod", intro: "Ukázkový doklad · Neplaťte", qr: false))
        let names = ["Studio Sever", "Ateliér Lípa", "Dílna Forma", "Kavárna U parku", "Papírna", "Studio Pole", "Galerie Linie"]
        let rates = [8, 12, 16, 20, 6, 9, 15]
        for (index, name) in names.enumerated() {
            let now = Date()
            let date = Calendar.current.date(byAdding: .day, value: (index - 6) * 4, to: now) ?? now
            var draft = try preferences.draft(company: studio, now: date)
            draft.customer = Party(name: name, address: "Vzorová 8, Brno")
            draft.lines = [
                InvoiceLine(
                    description: "Návrh vizuální identity", quantity: Decimal(rates[index]), unit: "hod", unitPrice: 1500),
                InvoiceLine(description: "Konzultace", quantity: 2, unit: "hod", unitPrice: 1000),
            ]
            let number = Self.number(year: draft.issueDate.year, ordinal: index + 1)
            let invoice = try issue(draft: draft, number: number, saveCustomer: true)
            if [0, 2, 3, 5].contains(index) {
                try addPayment(Payment(invoiceID: invoice.id, date: invoice.issueDate, amount: index == 5 ? 5000 : invoice.total))
            }
        }
    }
}

private struct RecoveryView: View {
    let error: Error
    @State private var recovered: AppStore?
    @State private var message = ""
    var body: some View {
        if let recovered {
            VStack {
                Text("Obnovená kopie · původní data zůstala zachována. Exportujte zálohu před ukončením.").foregroundStyle(
                    Desk.warning)
                Button("Otevřít složku obnovené kopie") { NSWorkspace.shared.open(recovered.dataFolder) }
                RootView(store: recovered)
            }
        } else {
            ContentUnavailableView {
                Label("Data se nepodařilo otevřít", systemImage: "externaldrive.badge.exclamationmark")
            } description: {
                Text(error.localizedDescription)
                Text(message)
            } actions: {
                if error as? StoreError != .busy {
                    Button("Obnovit do samostatné složky…") {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.json, UTType(filenameExtension: "fakturabackup") ?? .data]
                        guard panel.runModal() == .OK, let url = panel.url else { return }
                        do {
                            let data = try Data(contentsOf: url)
                            _ = try AppStore.describeBackup(data)
                            let dir = URL.applicationSupportDirectory.appending(path: "Zapsano-Recovery-" + UUID().uuidString)
                            let copy = try AppStore(directory: dir)
                            try copy.restoreBackup(data: data)
                            recovered = copy
                        } catch { message = error.localizedDescription }
                    }
                }
            }.frame(minWidth: 600, minHeight: 400)
        }
    }
}

@main
struct FakturaApp: App {
    private let result: Result<AppStore, Error>

    init() {
        result = Result {
            if AppStore.profile == "Faktura"
                && NSRunningApplication.runningApplications(withBundleIdentifier: "cz.faktura.app").contains(where: {
                    $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
                })
            {
                throw StoreError.busy
            }
            let store = try AppStore()
            if AppStore.profile == "Zapsano-Demo" { try store.populateDemo() }
            return store
        }
    }

    var body: some Scene {
        WindowGroup(AppStore.profile == "Faktura" ? Brand.name : Brand.name + " · " + AppStore.profile) {
            switch result {
            case .success(let store): RootView(store: store)
            case .failure(let error):
                RecoveryView(error: error)
            }
        }
        .defaultSize(width: 1320, height: 840)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}

import Combine
import CryptoKit
import Darwin
import FakturaCore
import Foundation
import OSLog
import PDFKit
import SwiftData

private final class StoreLock {
    private let fd: Int32
    init(_ directory: URL) throws {
        let fd = open(directory.appending(path: ".writer.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw StoreError.busy
        }
        self.fd = fd
    }
    deinit { close(fd) }
}

struct InvoiceRevision: Codable, Identifiable {
    let id: UUID
    let invoice: IssuedInvoice
    let date: Date
}

struct ClientRecord: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var party: Party
    var archived = false
}

private struct StoredState: Codable {
    var version = 1
    var company = Party()
    var clients: [ClientRecord] = []
    var drafts: [InvoiceDraft] = []
    var invoices: [IssuedInvoice] = []
    var payments: [Payment] = []
    var sequenceYear = Calendar.current.component(.year, from: Date())
    var nextNumber = 1
    var preferences: InvoicePreferences?
    var reconstructed: Set<UUID>?
    var archived: Set<UUID>?
    var imported: Set<UUID>?
    var revisions: [InvoiceRevision]?
    var previousNext: Int?
    var reservedNumbers: Set<String>?
    var needsSequenceConfirmation = false
    var editableInvoiceIDs: [UUID]?
    var catalogItems: [CatalogItem]? = []
}

@Model final class AppStateRecord {
    @Attribute(.unique) var key: String
    var payload: Data
    init(payload: Data) {
        key = "main"
        self.payload = payload
    }
}

@Model final class PDFRecord {
    @Attribute(.unique) var invoiceID: UUID
    @Attribute(.externalStorage) var data: Data
    var checksum: String
    init(invoiceID: UUID, data: Data, checksum: String) {
        self.invoiceID = invoiceID
        self.data = data
        self.checksum = checksum
    }
}

private struct BackupDocument: Codable {
    let invoiceID: UUID
    let data: Data
    let checksum: String
}
private struct BackupArchive: Codable {
    let version: Int
    let state: StoredState
    let documents: [BackupDocument]
}

enum StoreError: LocalizedError {
    case activePayment, busy, invalidLogo, invalidSettings, differentCompany, duplicateClient, missingOriginal, staleDraft
    case invalidSequence, confirmSequence, wrongYear, missingRecord, lockedInvoice, staleInvoice
    case invalidBackup, unsupportedVersion, issuedDraft, invalidPDF, invalidInvoiceNumber, duplicateInvoiceNumber,
        duplicateDocument, duplicateCatalogItem
    var errorDescription: String? {
        switch self {
        case .activePayment: "Před archivací importu stornujte aktivní úhrady."
        case .busy: "Evidence je otevřena v jiné instanci Zapsáno. Zavřete ji a zkuste to znovu."
        case .invalidLogo: "Zvolte PNG nebo JPEG do 2 MB, nejvýše 4096 × 4096 pixelů."
        case .invalidSettings: "Zkontrolujte splatnost a konstantní symbol (nejvýše 10 číslic)."
        case .differentCompany: "IČO dodavatele neodpovídá evidenci. Zkontrolujte firmu v Nastavení."
        case .duplicateClient: "Kontakt už existuje. Zkontrolujte také archivované klienty."
        case .missingOriginal: "Chybí původní PDF. Vyhledejte originál ve starší záloze."
        case .staleDraft: "Koncept nebo dodavatel se mezitím změnil. Uložte práci jako nový koncept."
        case .invalidSequence: "Číselná řada musí mít platný rok a nepoužité kladné pořadové číslo."
        case .confirmSequence: "Po obnově zálohy potvrďte v Nastavení další číslo podle poslední skutečně vystavené faktury."
        case .wrongYear: "Rok vystavení neodpovídá číselné řadě. Nastavte příslušný rok a další číslo v Nastavení."
        case .missingRecord: "Požadovaný záznam nebyl nalezen."
        case .lockedInvoice:
            "Upravovat lze pouze faktury vytvořené v této aplikaci. Importované a starší doklady zůstávají zachované."
        case .staleInvoice: "Faktura se mezitím změnila v jiném okně. Zavřete editor a otevřete aktuální verzi."
        case .invalidBackup: "Záloha obsahuje neplatná nebo nekonzistentní data."
        case .unsupportedVersion: "Tato verze dat není podporována."
        case .issuedDraft: "Vystavenou fakturu nelze změnit na koncept."
        case .invalidPDF: "Dokument není platné PDF."
        case .invalidInvoiceNumber: "Číslo faktury musí mít 1 až 40 znaků: písmena, číslice, mezery nebo - _ . /."
        case .duplicateInvoiceNumber: "Faktura s tímto číslem už existuje. Zvolte jiné číslo."
        case .duplicateDocument: "Tento PDF dokument už je v evidenci uložený."
        case .duplicateCatalogItem: "Položka se stejným popisem, jednotkou a cenou už v ceníku existuje."
        }
    }
}

/// All mutations use a single non-suspending writer and publish only after a successful save.
/// Metadata currently uses one envelope; PDFs are separate and fetched on demand.
@MainActor final class AppStore: ObservableObject {
    @Published private(set) var company: Party
    @Published private(set) var clients: [ClientRecord]
    @Published private(set) var drafts: [InvoiceDraft]
    @Published private(set) var invoices: [IssuedInvoice]
    @Published private(set) var payments: [Payment]
    @Published private(set) var catalogItems: [CatalogItem]
    @Published private(set) var sequenceYear: Int
    @Published private(set) var nextNumber: Int
    @Published private(set) var needsSequenceConfirmation: Bool
    @Published private(set) var preferences: InvoicePreferences
    @Published private(set) var restoration = UUID()
    private let lock: StoreLock
    var archivedInvoices: [IssuedInvoice] {
        guard let archived = state.archived, !archived.isEmpty else { return [] }
        return state.invoices.filter { archived.contains($0.id) }
    }
    var previousNext: Int? { state.previousNext }
    var dataFolder: URL { directory }
    func revisions(for id: UUID) -> [InvoiceRevision] { (state.revisions ?? []).filter { $0.invoice.id == id } }
    func isImported(_ id: UUID) -> Bool { state.imported?.contains(id) == true }
    private var state: StoredState
    private let context: ModelContext
    private let saveContext: (ModelContext) throws -> Void
    private let directory: URL
    private let logger = Logger(subsystem: "cz.faktura.app", category: "Persistence")

    static var profile: String {
        if CommandLine.arguments.contains("--demo") { return "Zapsano-Demo" }
        #if DEBUG
            return "Zapsano-Development"
        #else
            return Bundle.main.bundleIdentifier == "cz.faktura.app" ? "Faktura" : "Zapsano-Development"
        #endif
    }
    init(directory: URL? = nil, saveContext: @escaping (ModelContext) throws -> Void = { try $0.save() }) throws {
        let location =
            try directory
            ?? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: Self.profile, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
        lock = try StoreLock(location)
        self.directory = location
        self.saveContext = saveContext
        let schema = Schema([AppStateRecord.self, PDFRecord.self])
        let configuration = ModelConfiguration(schema: schema, url: location.appending(path: "Faktura.store"))
        let container = try ModelContainer(for: schema, configurations: [configuration])
        context = ModelContext(container)
        context.autosaveEnabled = false
        let records = try context.fetch(FetchDescriptor<AppStateRecord>())
        guard records.count <= 1 else { throw StoreError.invalidBackup }
        var loaded = try records.first.map { try JSONDecoder().decode(StoredState.self, from: $0.payload) } ?? StoredState()
        try Self.validate(loaded)
        let needsCatalogSeed = loaded.catalogItems == nil
        if needsCatalogSeed { try Self.seedLegacyCatalog(in: &loaded) }
        preferences = loaded.preferences ?? InvoicePreferences()
        state = loaded
        company = loaded.company
        clients = loaded.clients
        drafts = loaded.drafts
        invoices = loaded.invoices.filter { loaded.archived?.contains($0.id) != true }
        payments = loaded.payments
        catalogItems = loaded.catalogItems ?? []
        sequenceYear = loaded.sequenceYear
        nextNumber = loaded.nextNumber
        needsSequenceConfirmation = loaded.needsSequenceConfirmation
        if needsCatalogSeed { try commit(loaded) }
    }

    private func commit(
        _ updated: StoredState, documents: [BackupDocument]? = nil, addingDocuments: [BackupDocument] = [],
        replacingDocument: BackupDocument? = nil
    ) throws {
        do {
            var persisted = updated
            persisted.version = 2
            let payload = try JSONEncoder().encode(persisted)
            if let record = try context.fetch(FetchDescriptor<AppStateRecord>()).first {
                record.payload = payload
            } else {
                context.insert(AppStateRecord(payload: payload))
            }
            if let documents {
                for old in try context.fetch(FetchDescriptor<PDFRecord>()) { context.delete(old) }
                for document in documents {
                    context.insert(PDFRecord(invoiceID: document.invoiceID, data: document.data, checksum: document.checksum))
                }
            }
            for document in addingDocuments {
                context.insert(PDFRecord(invoiceID: document.invoiceID, data: document.data, checksum: document.checksum))
            }
            if let replacement = replacingDocument {
                if let existing = try document(invoiceID: replacement.invoiceID) {
                    existing.data = replacement.data
                    existing.checksum = replacement.checksum
                } else {
                    context.insert(
                        PDFRecord(invoiceID: replacement.invoiceID, data: replacement.data, checksum: replacement.checksum))
                }
            }
            try saveContext(context)
        } catch {
            context.rollback()
            throw error
        }
        preferences = updated.preferences ?? InvoicePreferences()
        state = updated
        state.version = 2
        company = updated.company
        clients = updated.clients
        drafts = updated.drafts
        invoices = updated.invoices.filter { updated.archived?.contains($0.id) != true }
        payments = updated.payments
        catalogItems = updated.catalogItems ?? []
        sequenceYear = updated.sequenceYear
        nextNumber = updated.nextNumber
        needsSequenceConfirmation = updated.needsSequenceConfirmation
    }

    func saveCompany(_ company: Party) throws {
        var updated = state
        var company = company
        company.registrationNumber = company.registrationNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        guard company.hasValidICO else { throw BillingError.invalidICO }
        guard !company.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BillingError.missingParty }
        guard !company.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BillingError.missingPartyAddress
        }
        guard
            company.registrationNumber == state.company.registrationNumber
                || state.invoices.allSatisfy({ $0.supplier.registrationNumber == company.registrationNumber })
        else { throw StoreError.differentCompany }
        updated.company.name = company.name
        updated.company.address = company.address
        updated.company.registrationNumber = company.registrationNumber
        updated.company.taxNumber = company.taxNumber
        updated.company.email = company.email
        updated.company.phone = company.phone
        updated.company.website = company.website
        try commit(updated)
    }

    func savePayments(_ party: Party, qr: Bool) throws {
        var updated = state
        updated.company.bankAccount = party.bankAccount.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.company.iban = try BankAccountDetails.normalizedIBAN(party.iban ?? "")
        updated.company.bic = party.bic
        if !updated.company.bankAccount.isEmpty || updated.company.iban != nil {
            _ = try BankAccountDetails.paymentTarget(updated.company)
        }
        var prefs = preferences
        prefs.qr = qr
        updated.preferences = prefs
        try commit(updated)
    }

    func savePreferences(_ prefs: InvoicePreferences) throws {
        try Self.validatePreferences(prefs)
        var updated = state
        updated.preferences = prefs
        try commit(updated)
    }
    nonisolated private static func validatePreferences(_ prefs: InvoicePreferences) throws {
        guard (0...365).contains(prefs.days), prefs.symbol.utf8.count <= 10,
            prefs.symbol.utf8.allSatisfy({ (48...57).contains($0) })
        else { throw StoreError.invalidSettings }
        if let data = prefs.appearance.logo { _ = try DocumentAppearance.image(data) }
    }
    func confirmSequence(nextNumber: Int, year: Int) throws {
        var updated = state
        updated.nextNumber = nextNumber
        updated.sequenceYear = year
        guard (2000...9999).contains(year), year != state.sequenceYear || nextNumber >= (state.previousNext ?? 1),
            Self.validSequence(updated)
        else { throw StoreError.invalidSequence }
        updated.needsSequenceConfirmation = false
        updated.previousNext = nil
        try commit(updated)
        logger.info("Confirmed invoice sequence for year \(year)")
    }

    @discardableResult func saveCatalogItem(_ item: CatalogItem) throws -> CatalogItem {
        let item = try item.validated()
        var updated = state
        var items = updated.catalogItems ?? []
        if let duplicate = items.first(where: { $0.id != item.id && CatalogKey($0) == CatalogKey(item) }) {
            guard !items.contains(where: { $0.id == item.id }) else { throw StoreError.duplicateCatalogItem }
            return duplicate
        }
        if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item } else { items.append(item) }
        updated.catalogItems = items
        try commit(updated)
        logger.info("Saved catalog item \(item.id.uuidString, privacy: .public)")
        return item
    }

    func deleteCatalogItem(id: UUID) throws {
        guard state.catalogItems?.contains(where: { $0.id == id }) == true else { throw StoreError.missingRecord }
        var updated = state
        updated.catalogItems?.removeAll { $0.id == id }
        try commit(updated)
        logger.info("Deleted catalog item \(id.uuidString, privacy: .public)")
    }

    func saveClient(party: Party, id: UUID? = nil) throws {
        var updated = state
        guard !updated.clients.contains(where: { $0.id != id && Self.sameClient($0.party, party) }) else {
            throw StoreError.duplicateClient
        }
        let clientID = id ?? UUID()
        if let id {
            guard let index = updated.clients.firstIndex(where: { $0.id == id }) else { throw StoreError.missingRecord }
            updated.clients[index].party = party
        } else {
            updated.clients.append(ClientRecord(id: clientID, party: party))
        }
        try commit(updated)
        logger.info("Saved client \(clientID.uuidString, privacy: .public)")
    }

    func archiveClient(id: UUID, archived: Bool = true) throws {
        var updated = state
        guard let index = updated.clients.firstIndex(where: { $0.id == id }) else { throw StoreError.missingRecord }
        updated.clients[index].archived = archived
        try commit(updated)
        logger.info("Archived client \(id.uuidString, privacy: .public)")
    }

    func saveDraft(_ draft: InvoiceDraft, expected: InvoiceDraft? = nil) throws {
        guard state.drafts.first(where: { $0.id == draft.id }) == expected else { throw StoreError.staleDraft }
        guard !state.invoices.contains(where: { $0.id == draft.id }) else { throw StoreError.issuedDraft }
        var updated = state
        if let index = updated.drafts.firstIndex(where: { $0.id == draft.id }) {
            updated.drafts[index] = draft
        } else {
            updated.drafts.append(draft)
        }
        try commit(updated)
        logger.info("Saved draft \(draft.id.uuidString, privacy: .public)")
    }

    func deleteDraft(id: UUID) throws {
        guard state.drafts.contains(where: { $0.id == id }) else { throw StoreError.missingRecord }
        var updated = state
        updated.drafts.removeAll { $0.id == id }
        try saveSafetyBackup(reason: "BeforeDeleteDraft")
        try commit(updated)
        logger.info("Deleted draft \(id.uuidString, privacy: .public)")
    }

    var nextInvoiceNumber: String { Self.number(year: state.sequenceYear, ordinal: state.nextNumber) }

    private func checkedInvoice(_ draft: InvoiceDraft, number: String?, replacingID: UUID? = nil) throws -> (
        IssuedInvoice, StoredState
    ) {
        let result = try prepareIssuance(draft: draft, number: number, replacingID: replacingID)
        let invoice = result.0
        guard invoice.supplier.hasValidICO else { throw BillingError.invalidICO }
        if !company.registrationNumber.isEmpty && invoice.supplier.registrationNumber != company.registrationNumber {
            throw StoreError.differentCompany
        }
        if invoice.total > 0 { _ = try BankAccountDetails.paymentTarget(invoice.supplier) }
        return result
    }
    func preview(_ draft: InvoiceDraft, number: String?, replacingID: UUID?) throws -> IssuedInvoice {
        try checkedInvoice(draft, number: number, replacingID: replacingID).0
    }

    private func documentFor(_ invoice: IssuedInvoice, render: ((IssuedInvoice) throws -> Data)?) throws -> BackupDocument {
        let data = try render?(invoice) ?? InvoicePDFRenderer.render(invoice: invoice, preferences: preferences)
        guard Self.readablePDF(data) else { throw StoreError.invalidPDF }
        return BackupDocument(invoiceID: invoice.id, data: data, checksum: Self.digest(data))
    }
    nonisolated private static func readablePDF(_ data: Data) -> Bool {
        guard data.starts(with: Data("%PDF-".utf8)), let pdf = PDFDocument(data: data), !pdf.isLocked, pdf.pageCount > 0 else {
            return false
        }
        return pdf.page(at: 0) != nil
    }
    @discardableResult func issue(
        draft: InvoiceDraft, number requestedNumber: String? = nil, expected: InvoiceDraft? = nil, saveCustomer: Bool = false,
        render: ((IssuedInvoice) throws -> Data)? = nil
    ) throws -> IssuedInvoice {
        if let existing = state.invoices.first(where: { $0.id == draft.id }) {
            guard try IssuedInvoice.issue(draft: draft, number: requestedNumber ?? existing.number) == existing else {
                throw StoreError.staleDraft
            }
            return existing
        }
        guard state.drafts.first(where: { $0.id == draft.id }) == expected else { throw StoreError.staleDraft }
        let (invoice, prepared) = try checkedInvoice(draft, number: requestedNumber)
        var updated = prepared
        updated.editableInvoiceIDs = (updated.editableInvoiceIDs ?? []) + [invoice.id]
        if preferences.rememberItems { try Self.remember(invoice.lines, in: &updated) }
        if saveCustomer {
            guard !clients.contains(where: { Self.sameClient($0.party, invoice.customer) }) else {
                throw StoreError.duplicateClient
            }
            updated.clients.append(ClientRecord(party: invoice.customer))
        }
        try commit(updated, addingDocuments: [documentFor(invoice, render: render)])
        logger.info("Issued invoice \(invoice.id.uuidString, privacy: .public)")
        return invoice
    }

    func canEditInvoice(id: UUID) -> Bool {
        invoices.contains(where: { $0.id == id }) && (state.editableInvoiceIDs?.contains(id) ?? false)
    }

    @discardableResult func updateInvoice(
        id: UUID, draft: InvoiceDraft, number: String, expectedDraft: InvoiceDraft? = nil,
        render: ((IssuedInvoice) throws -> Data)? = nil
    ) throws -> IssuedInvoice {
        guard canEditInvoice(id: id) else { throw StoreError.lockedInvoice }
        if let expectedDraft {
            guard state.invoices.first(where: { $0.id == id })?.editableDraft() == expectedDraft else {
                throw StoreError.staleInvoice
            }
        }
        var replacement = draft
        replacement.id = id
        let (invoice, prepared) = try checkedInvoice(replacement, number: number, replacingID: id)
        var updated = prepared
        if preferences.rememberItems { try Self.remember(invoice.lines, in: &updated) }
        guard try invoice.outstanding(payments: updated.payments) >= 0 else { throw BillingError.overpayment }
        let replacementPDF = try documentFor(invoice, render: render)
        guard let old = invoices.first(where: { $0.id == id }), let original = try pdfData(invoiceID: id) else {
            throw StoreError.missingOriginal
        }
        updated.reconstructed?.remove(id)
        let revision = InvoiceRevision(id: UUID(), invoice: old, date: Date())
        updated.revisions = (updated.revisions ?? []) + [revision]
        if Self.numberIdentity(old.number) != Self.numberIdentity(invoice.number) {
            updated.reservedNumbers = (updated.reservedNumbers ?? []).union([old.number])
        }
        try saveSafetyBackup(reason: "BeforeEdit")
        let archivedPDF = BackupDocument(invoiceID: revision.id, data: original, checksum: Self.digest(original))
        try commit(updated, addingDocuments: [archivedPDF], replacingDocument: replacementPDF)
        logger.info("Updated native invoice \(id.uuidString, privacy: .public)")
        return invoice
    }

    func setArchived(_ id: UUID, archived: Bool) throws {
        guard state.invoices.contains(where: { $0.id == id }) else { throw StoreError.missingRecord }
        var updated = state
        if archived {
            if isImported(id) && payments.contains(where: { $0.invoiceID == id && $0.reversedAt == nil }) {
                throw StoreError.activePayment
            }
            try saveSafetyBackup(reason: "BeforeArchive")
            updated.archived = (updated.archived ?? []).union([id])
        } else {
            updated.archived?.remove(id)
        }
        try commit(updated)
    }

    func numberAfterImport(number: String) -> String? {
        guard let series = Self.standardSeries(number), series.year == sequenceYear,
            let n = Int(series.ordinal), n >= nextNumber, n < Int.max
        else { return nil }
        return Self.number(year: sequenceYear, ordinal: n + 1)
    }

    struct ImportRequest {
        let draft: InvoiceDraft
        let number: String
        let originalPDF: Data
        let paidOn: CalendarDate?
        let paidWithoutDate: Bool
    }

    func importBatch(_ requests: [ImportRequest]) throws -> [Result<IssuedInvoice, Error>] {
        var pending = state
        var documents: [BackupDocument] = []
        let results = requests.map { request in
            Result<IssuedInvoice, Error> {
                let (invoice, updated, document) = try prepareImport(request, in: pending)
                guard !documents.contains(where: { $0.checksum == document.checksum }) else { throw StoreError.duplicateDocument }
                pending = updated
                documents.append(document)
                return invoice
            }
        }
        if !documents.isEmpty {
            try commit(pending, addingDocuments: documents)
            for doc in documents { logger.info("Imported invoice \(doc.invoiceID.uuidString,privacy:.public)") }
        }
        return results
    }

    /// Full payment requires an explicit date or explicit confirmation that its date is unknown.
    @discardableResult func importInvoice(
        draft: InvoiceDraft, number: String, originalPDF: Data, paidOn: CalendarDate?, paidWithoutDate: Bool = false
    ) throws -> IssuedInvoice {
        let request = ImportRequest(
            draft: draft, number: number, originalPDF: originalPDF, paidOn: paidOn, paidWithoutDate: paidWithoutDate)
        return try importBatch([request])[0].get()
    }
    private func prepareImport(_ request: ImportRequest, in state: StoredState) throws -> (
        IssuedInvoice, StoredState, BackupDocument
    ) {
        let company = state.company
        let draft = request.draft
        let originalPDF = request.originalPDF
        let paidOn = request.paidOn
        guard !state.invoices.contains(where: { $0.id == draft.id }) else { throw StoreError.duplicateInvoiceNumber }
        guard draft.supplier.hasValidICO,
            company.registrationNumber.isEmpty
                ? state.invoices.allSatisfy({ $0.supplier.registrationNumber == draft.supplier.registrationNumber })
                : company.registrationNumber == draft.supplier.registrationNumber
        else { throw StoreError.differentCompany }
        guard Self.readablePDF(originalPDF) else { throw StoreError.invalidPDF }
        let checksum = Self.digest(originalPDF)
        var duplicates = FetchDescriptor<PDFRecord>(predicate: #Predicate { $0.checksum == checksum })
        duplicates.fetchLimit = 1
        guard try context.fetch(duplicates).isEmpty else { throw StoreError.duplicateDocument }
        let (invoice, prepared) = try prepareIssuance(draft: draft, number: request.number, pending: state)
        var updated = prepared
        updated.imported = (updated.imported ?? []).union([invoice.id])
        if company.registrationNumber.isEmpty {
            updated.company = draft.supplier
            // A historical account is not proof of the current payment destination.
            updated.company.bankAccount = ""
            updated.company.iban = nil
            updated.company.bic = nil
        }
        if paidOn != nil || request.paidWithoutDate, invoice.total > 0 {
            let payment = Payment(
                invoiceID: invoice.id, date: paidOn, amount: invoice.total, note: "Úhrada potvrzená při importu")
            try invoice.validatePayment(payment, existing: updated.payments)
            updated.payments.append(payment)
        }
        if !updated.clients.contains(where: { Self.sameClient($0.party, invoice.customer) }) {
            updated.clients.append(ClientRecord(party: invoice.customer))
        }
        let document = BackupDocument(invoiceID: invoice.id, data: originalPDF, checksum: checksum)
        return (invoice, updated, document)
    }

    private func prepareIssuance(
        draft: InvoiceDraft, number requestedNumber: String?, replacingID: UUID? = nil, pending: StoredState? = nil
    ) throws -> (IssuedInvoice, StoredState) {
        let state = pending ?? self.state
        guard !state.needsSequenceConfirmation else { throw StoreError.confirmSequence }
        if requestedNumber == nil {
            guard draft.issueDate.year == state.sequenceYear else { throw StoreError.wrongYear }
        }
        guard Self.validSequence(state) else { throw StoreError.invalidSequence }
        let number = try Self.normalizedInvoiceNumber(requestedNumber ?? nextInvoiceNumber)
        let key = Self.numberIdentity(number)
        guard !(state.reservedNumbers ?? []).contains(where: { Self.numberIdentity($0) == key }),
            !state.invoices.contains(where: { $0.id != replacingID && Self.numberIdentity($0.number) == key })
        else {
            throw StoreError.duplicateInvoiceNumber
        }
        var updated = state
        if let series = Self.standardSeries(number), series.year == state.sequenceYear {
            guard let ordinal = Int(series.ordinal), ordinal > 0, ordinal < Int.max else { throw StoreError.invalidSequence }
            updated.nextNumber = max(updated.nextNumber, ordinal + 1)
        }
        let invoice = try IssuedInvoice.issue(draft: draft, number: number)
        if let replacingID, let index = updated.invoices.firstIndex(where: { $0.id == replacingID }) {
            updated.invoices[index] = invoice
        } else {
            updated.invoices.append(invoice)
        }
        updated.drafts.removeAll { $0.id == draft.id }
        return (invoice, updated)
    }

    nonisolated private static func sameClient(_ lhs: Party, _ rhs: Party) -> Bool {
        func normalized(_ value: String) -> String {
            value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        }
        let leftID = normalized(lhs.registrationNumber)
        let rightID = normalized(rhs.registrationNumber)
        if !leftID.isEmpty || !rightID.isEmpty { return !leftID.isEmpty && leftID == rightID }
        return normalized(lhs.name) == normalized(rhs.name) && normalized(lhs.address) == normalized(rhs.address)
    }

    func addPayment(_ payment: Payment) throws {
        guard let invoice = invoices.first(where: { $0.id == payment.invoiceID }) else { throw StoreError.missingRecord }
        try invoice.validatePayment(payment, existing: state.payments)
        var updated = state
        updated.payments.append(payment)
        try commit(updated)
        logger.info(
            "Added payment \(payment.id.uuidString, privacy: .public) for invoice \(payment.invoiceID.uuidString, privacy: .public)"
        )
    }

    func reversePayment(id: UUID) throws {
        var updated = state
        guard let index = updated.payments.firstIndex(where: { $0.id == id }) else { throw StoreError.missingRecord }
        guard !(updated.archived ?? []).contains(updated.payments[index].invoiceID) else { throw StoreError.lockedInvoice }
        updated.payments[index].reverse()
        try commit(updated)
        logger.info("Reversed payment \(id.uuidString, privacy: .public)")
    }

    private func document(invoiceID: UUID) throws -> PDFRecord? {
        let id = invoiceID
        var descriptor = FetchDescriptor<PDFRecord>(predicate: #Predicate { $0.invoiceID == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    func reconstructed(_ id: UUID) -> Bool { state.reconstructed?.contains(id) == true }

    func reconstructMissingPDF(id: UUID) throws {
        guard canEditInvoice(id: id), let invoice = invoices.first(where: { $0.id == id }), try document(invoiceID: id) == nil
        else { throw StoreError.lockedInvoice }
        var updated = state
        updated.reconstructed = (updated.reconstructed ?? []).union([id])
        let copy = try documentFor(invoice, render: { try InvoicePDFRenderer.render(invoice: $0, reconstructed: true) })
        try commit(updated, addingDocuments: [copy])
    }

    func pdfData(invoiceID: UUID) throws -> Data? {
        guard let record = try document(invoiceID: invoiceID) else { return nil }
        guard record.checksum == Self.digest(record.data) else { throw StoreError.invalidPDF }
        return record.data
    }

    nonisolated private static func checkDocuments(_ archive: BackupArchive) throws {
        let state = archive.state
        let ids = Set(state.invoices.map(\.id))
        let revisions = (state.revisions ?? []).map(\.id)
        let documents = Set(archive.documents.map(\.invoiceID))
        guard documents.count == archive.documents.count,
            documents == ids.union(revisions), documents.count == ids.count + revisions.count,
            archive.documents.allSatisfy({ $0.checksum == digest($0.data) && readablePDF($0.data) })
        else { throw StoreError.invalidBackup }
    }

    nonisolated private static func decodeBackup(_ data: Data) throws -> BackupArchive {
        let archive = try JSONDecoder().decode(BackupArchive.self, from: data)
        guard (1...2).contains(archive.version) else { throw StoreError.unsupportedVersion }
        try validate(archive.state)
        try checkDocuments(archive)
        return archive
    }

    nonisolated static func describeBackup(_ data: Data) throws -> String {
        let backup = try decodeBackup(data)
        let s = backup.state
        return
            "\(s.company.name) · IČO \(s.company.registrationNumber)\nFaktury včetně archivu: \(s.invoices.count) · PDF: \(backup.documents.count) · Úhrady: \(s.payments.count)\nDalší číslo v záloze: \(number(year:s.sequenceYear,ordinal:s.nextNumber))"
    }
    private func snapshot() throws -> BackupArchive {
        let documents = try context.fetch(FetchDescriptor<PDFRecord>()).map {
            return BackupDocument(invoiceID: $0.invoiceID, data: $0.data, checksum: $0.checksum)
        }
        return BackupArchive(version: 2, state: state, documents: documents)
    }
    nonisolated private static func encodeBackup(_ archive: BackupArchive) throws -> Data {
        try checkDocuments(archive)
        try validate(archive.state)
        return try JSONEncoder().encode(archive)
    }
    func exportBackup() throws -> Data { try Self.encodeBackup(snapshot()) }
    func writeBackup(to url: URL) async throws {
        let archive = try snapshot()
        try await Task.detached {
            try Self.encodeBackup(archive).write(to: url, options: .atomic)
        }.value
    }

    func restoreBackup(data: Data) throws {
        let archive = try Self.decodeBackup(data)
        try saveSafetyBackup(reason: "BeforeRestore")
        var restored = archive.state
        try Self.seedLegacyCatalog(in: &restored)
        if state.company.registrationNumber == restored.company.registrationNumber {
            if state.sequenceYear == restored.sequenceYear {
                restored.previousNext = max(state.nextNumber, state.previousNext ?? 1, restored.previousNext ?? 1)
            }
            let existing = Set(restored.invoices.map { Self.numberIdentity($0.number) })
            let past = (state.reservedNumbers ?? []).union(state.invoices.map(\.number))
            restored.reservedNumbers = (restored.reservedNumbers ?? []).union(
                past.filter { !existing.contains(Self.numberIdentity($0)) })
        }
        restored.needsSequenceConfirmation = true
        try Self.validate(restored)
        try commit(restored, documents: archive.documents)
        restoration = UUID()
        logger.info("Restored backup; sequence confirmation required")
    }

    private func saveSafetyBackup(reason: String) throws {
        let url = directory.appending(path: "Auto-\(reason)-\(UUID().uuidString).fakturabackup")
        try exportBackup().write(to: url, options: .atomic)
        // Rotate only automatic copies generated by this version.
        do {
            let automatic = try safetyCopies().filter {
                let name = $0.deletingPathExtension().lastPathComponent
                return name.hasPrefix("Auto-Before") && UUID(uuidString: String(name.suffix(36))) != nil
            }
            for old in automatic.dropFirst(20) {
                try FileManager.default.removeItem(at: old)
            }
        } catch { logger.error("Backup rotation failed: \(error.localizedDescription)") }
    }
    func safetyCopies() throws -> [URL] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        return try urls.filter { $0.pathExtension == "fakturabackup" }.map {
            ($0, try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast)
        }.sorted { $0.1 > $1.1 }.map { $0.0 }
    }

    private struct CatalogKey: Hashable {
        let description: String
        let unit: String
        let price: Decimal
        init(_ item: CatalogItem) {
            func normalized(_ text: String) -> String {
                text.split(whereSeparator: \.isWhitespace).joined(separator: " ").precomposedStringWithCanonicalMapping
                    .lowercased()
            }
            description = normalized(item.description)
            unit = normalized(item.unit)
            price = item.unitPrice
        }
    }

    nonisolated private static func remember(_ lines: [InvoiceLine], in state: inout StoredState) throws {
        var items = state.catalogItems ?? []
        var known = Set(items.map(CatalogKey.init))
        for line in lines {
            let item = try CatalogItem(description: line.description, unit: line.unit, unitPrice: line.unitPrice).validated()
            if known.insert(CatalogKey(item)).inserted { items.append(item) }
        }
        state.catalogItems = items
    }

    nonisolated private static func seedLegacyCatalog(in state: inout StoredState) throws {
        guard state.catalogItems == nil else { return }
        try remember(state.invoices.flatMap(\.lines), in: &state)
    }

    nonisolated private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func number(year: Int, ordinal: Int) -> String {
        "\(year)-" + String(repeating: "0", count: max(0, 2 - String(ordinal).count)) + String(ordinal)
    }

    nonisolated private static func normalizedInvoiceNumber(_ input: String) throws -> String {
        let number = input.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        let allowed = CharacterSet.letters.union(.decimalDigits).union(CharacterSet(charactersIn: " -_./"))
        guard (1...40).contains(number.count), number.unicodeScalars.allSatisfy({ allowed.contains($0) }),
            number.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) })
        else {
            throw StoreError.invalidInvoiceNumber
        }
        return number
    }

    nonisolated private static func standardSeries(_ number: String) -> (year: Int, ordinal: String)? {
        guard number.range(of: #"^[0-9]{1,4}-[0-9]+$"#, options: .regularExpression) != nil else { return nil }
        let parts = number.split(separator: "-")
        guard let year = Int(parts[0]) else { return nil }
        let ordinal = String(parts[1].drop(while: { $0 == "0" }))
        return (year, ordinal.isEmpty ? "0" : ordinal)
    }

    nonisolated private static func numberIdentity(_ number: String) -> String {
        guard let series = standardSeries(number) else { return number }
        return "\(series.year)-\(series.ordinal)"
    }

    nonisolated private static func validSequence(_ state: StoredState) -> Bool {
        guard (1...9999).contains(state.sequenceYear), state.nextNumber > 0 else { return false }
        let highest =
            (state.invoices.map(\.number) + Array(state.reservedNumbers ?? [])).compactMap { number -> Int? in
                guard let series = standardSeries(number), series.year == state.sequenceYear else { return nil }
                return Int(series.ordinal)
            }.max() ?? 0
        return state.nextNumber > highest
    }

    nonisolated private static func validate(_ state: StoredState) throws {
        guard (1...2).contains(state.version) else { throw StoreError.unsupportedVersion }
        if let prefs = state.preferences { try validatePreferences(prefs) }
        let ids = Set(state.invoices.map(\.id))
        for revision in state.revisions ?? [] {
            let previous = revision.invoice
            guard try IssuedInvoice.issue(draft: previous.editableDraft(), number: previous.number) == previous else {
                throw StoreError.invalidBackup
            }
        }
        let currentNumbers = Set(state.invoices.map { numberIdentity($0.number) })
        for reserved in state.reservedNumbers ?? [] {
            guard try normalizedInvoiceNumber(reserved) == reserved, !currentNumbers.contains(numberIdentity(reserved)) else {
                throw StoreError.invalidBackup
            }
        }
        guard (state.reconstructed ?? []).isSubset(of: Set(state.editableInvoiceIDs ?? [])),
            (state.archived ?? []).isSubset(of: ids), (state.imported ?? []).isSubset(of: ids),
            (state.imported ?? []).isDisjoint(with: state.editableInvoiceIDs ?? []),
            (state.revisions ?? []).allSatisfy({ ids.contains($0.invoice.id) && !ids.contains($0.id) })
        else { throw StoreError.invalidBackup }
        let catalog = state.catalogItems ?? []
        guard Set(catalog.map(\.id)).count == catalog.count,
            Set(catalog.map(CatalogKey.init)).count == catalog.count
        else { throw StoreError.invalidBackup }
        for item in catalog { _ = try item.validated() }
        let editableIDs = state.editableInvoiceIDs ?? []
        guard Set(editableIDs).count == editableIDs.count,
            Set(editableIDs).isSubset(of: Set(state.invoices.map(\.id)))
        else { throw StoreError.invalidBackup }
        guard state.needsSequenceConfirmation || validSequence(state), state.nextNumber > 0,
            (1...9999).contains(state.sequenceYear),
            Set(state.clients.map(\.id)).count == state.clients.count,
            Set(state.drafts.map(\.id)).count == state.drafts.count,
            Set(state.invoices.map(\.id)).count == state.invoices.count,
            Set(state.invoices.map { numberIdentity($0.number) }).count == state.invoices.count,
            Set(state.payments.map(\.id)).count == state.payments.count,
            Set(state.drafts.map(\.id)).isDisjoint(with: state.invoices.map(\.id))
        else { throw StoreError.invalidBackup }
        let grouped = Dictionary(grouping: state.payments.filter { $0.reversedAt == nil }, by: \.invoiceID)
        for invoice in state.invoices {
            guard try normalizedInvoiceNumber(invoice.number) == invoice.number else { throw StoreError.invalidBackup }
            let draft = invoice.editableDraft()
            guard try IssuedInvoice.issue(draft: draft, number: invoice.number) == invoice else { throw StoreError.invalidBackup }
            let active = grouped[invoice.id] ?? []
            var checked: [Payment] = []
            for payment in active {
                try invoice.validatePayment(payment, existing: checked)
                checked.append(payment)
            }
        }
        let invoiceIDs = Set(state.invoices.map(\.id))
        for payment in state.payments {
            guard invoiceIDs.contains(payment.invoiceID), !payment.amount.isNaN, payment.amount > 0,
                BillingMath.rounded(payment.amount) == payment.amount
            else { throw StoreError.invalidBackup }
        }
    }
}

import Foundation
import Observation

/// A published copy of committed data. SwiftData objects stay on the database executor.
struct LedgerSnapshot: LedgerReadModel, Sendable {
    let categories: [CategoryValue]
    let archivedCategoryIDs: Set<UUID>
    let budgets: [YearBudgetValue]
    let expenses: [ExpenseValue]
    let pendingChanges: [PendingChangeValue]
    let issues: [SyncIssue]
    let annualPlans: [AnnualBudgetPlan]
    let sharedExpenses: [SharedExpenseValue]
    let invitations: [SharingInvitation]
    let repayments: [RepaymentValue]
    let revisions: [String: Int64]
    let saveCount: Int

    init(_ store: LedgerStore) {
        categories = store.categories
        archivedCategoryIDs = store.archivedCategoryIDs
        budgets = store.budgets
        expenses = store.expenses
        pendingChanges = store.pendingChanges
        issues = store.issues
        annualPlans = store.annualPlans
        sharedExpenses = store.sharedExpenses
        invitations = store.invitations
        repayments = store.repayments
        revisions = store.revisions
        saveCount = store.saveCount
    }

    func draft(for issue: SyncIssue) -> (String, JSONValue)? {
        guard let pending = pendingChanges.last(where: { $0.entity == issue.entity && $0.entityID == issue.entityID }),
              let payload = try? JSONDecoder().decode(JSONValue.self, from: pending.payload) else { return nil }
        return (pending.action, payload)
    }
}

actor LedgerDatabase {
    // Serialize writes across profile transitions and windows, including store creation.
    private static let queue = DispatchSerialQueue(label: "Spendie.Database", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { Self.queue.asUnownedSerialExecutor() }
    private var store: LedgerStore?
    private var version = 0

    func open(root: URL?, namespace: StoreNamespace, today: Date?) throws -> LedgerSnapshot {
        try Task.checkCancellation()
        let container = try LedgerPersistence.container(root: root, namespace: namespace)
        let store = try LedgerStore(container: container, today: today)
        self.store = store
        return LedgerSnapshot(store)
    }

    fileprivate func perform<Result: Sendable>(_ work: @Sendable (LedgerStore) throws -> Result) throws -> Result {
        try Task.checkCancellation()
        guard let store else { throw ConnectionError.invalidData }
        return try work(store)
    }

    fileprivate func update<Result: Sendable>(_ work: @Sendable (LedgerStore) throws -> Result) throws -> (Result, LedgerSnapshot, Int) {
        try Task.checkCancellation()
        guard let store else { throw ConnectionError.invalidData }
        let result = try work(store)
        version += 1
        // Once a write commits, the UI still needs its snapshot if the caller was cancelled.
        return (result, LedgerSnapshot(store), version)
    }
}

@MainActor @Observable
final class LedgerSession {
    private let database: LedgerDatabase
    private var version = 0
    private(set) var snapshot: LedgerSnapshot
    private let fixedToday: Date?

    private init(database: LedgerDatabase, snapshot: LedgerSnapshot, today: Date?) {
        self.database = database
        self.snapshot = snapshot
        fixedToday = today
    }

    static func open(root: URL?, namespace: StoreNamespace, today: Date?) async throws -> LedgerSession {
        let database = LedgerDatabase()
        let snapshot = try await database.open(root: root, namespace: namespace, today: today)
        try Task.checkCancellation()
        return LedgerSession(database: database, snapshot: snapshot, today: today)
    }

    var today: Date { fixedToday ?? .now }

    func recordRevision(_ entity: String, _ id: UUID) -> Int64 {
        snapshot.revisions[RemoteRecord.key(entity, id)] ?? 0
    }

    @discardableResult
    func saveCategory(id: UUID? = nil, name: String, year: Int, annualAmount: Int64?, planSnapshot: AnnualBudgetPlan? = nil, expectedPlanRevision: Int64? = nil) async throws -> UUID {
        try await update { try $0.saveCategory(id: id, name: name, year: year, annualAmount: annualAmount, planSnapshot: planSnapshot, expectedPlanRevision: expectedPlanRevision) }
    }

    @discardableResult
    func saveExpense(id: UUID? = nil, amount: Int64, description: String, categoryID: UUID?, day: ExpenseDay, expectedRevision: Int64? = nil, conversion: CurrencyConversion? = nil, sharing: NewExpenseSharing? = nil, kind: BookingKind? = nil) async throws -> UUID {
        try await update { try $0.saveExpense(id: id, amount: amount, description: description, categoryID: categoryID, day: day, expectedRevision: expectedRevision, conversion: conversion, sharing: sharing, kind: kind) }
    }

    func deleteExpense(_ id: UUID) async throws {
        try await update { try $0.deleteExpense(id) }
    }

    func shareExpense(_ id: UUID, viewerID: UUID, username: String, email: String,
                      connection: SharingConnection?, paidByUser: Bool, split: PersonalSplit) async throws {
        try await update { try $0.shareExpense(id, viewerID: viewerID, username: username, email: email, connection: connection, paidByUser: paidByUser, split: split) }
    }

    func acceptInvitation(_ invitation: SharingInvitation) async throws {
        try await update { try $0.acceptInvitation(invitation) }
    }

    func editSharedExpense(_ original: SharedExpenseValue, amount: Int64, description: String, categoryID: UUID,
                           day: ExpenseDay, paidByUser: Bool, ownSplit: PersonalSplit, conversion: CurrencyConversion? = nil) async throws {
        try await update { try $0.editSharedExpense(original, amount: amount, description: description, categoryID: categoryID, day: day, paidByUser: paidByUser, ownSplit: ownSplit, conversion: conversion) }
    }

    func saveAnnualPlan(year: Int, total: Int64, allocations: [CategoryAllocation], expectedRevision: Int64? = nil, confirmedPlan: AnnualBudgetPlan? = nil) async throws {
        try await update { try $0.saveAnnualPlan(year: year, total: total, allocations: allocations, expectedRevision: expectedRevision, confirmedPlan: confirmedPlan) }
    }

    func resolve(_ issue: SyncIssue, keepLocal: Bool) async throws {
        try await update { try $0.resolve(issue, keepLocal: keepLocal) }
    }

    func acknowledge(_ id: UUID, record: RemoteRecord) async throws {
        try await update { try $0.acknowledge(id, record: record) }
    }

    func recordIssue(_ id: UUID, message: String, current: RemoteRecord?) async throws {
        try await update { try $0.recordIssue(id, message: message, current: current) }
    }

    func recordRepayment(connection: SharingConnection, viewerID: UUID, username: String,
                         amount: Int64, day: ExpenseDay, confirmedBalance: Int64) async throws {
        try await update {
            try $0.recordRepayment(connection: connection, viewerID: viewerID, username: username,
                                   amount: amount, day: day, confirmedBalance: confirmedBalance)
        }
    }

    func importLocal(root: URL?, namespace: StoreNamespace, today: Date?) async throws {
        try await update { store in
            let container = try LedgerPersistence.container(root: root, namespace: namespace)
            let source = try LedgerStore(container: container, today: today)
            try store.importLocal(source)
        }
    }

    func prepareNextOperation() async throws -> (UUID, Data)? {
        try await perform { try $0.prepareNextOperation() }
    }

    func pullCursor() async throws -> String? {
        try await perform { try $0.cursor }
    }

    func restartPull() async throws {
        try await perform { try $0.restartPull() }
    }

    // Operations such as freezing an outbox request do not change the published ledger.
    private func perform<Result: Sendable>(_ work: @Sendable (LedgerStore) throws -> Result) async throws -> Result {
        try await database.perform(work)
    }

    @discardableResult
    private func update<Result: Sendable>(_ work: @Sendable (LedgerStore) throws -> Result) async throws -> Result {
        let (result, next, revision) = try await database.update(work)
        if revision > version {
            version = revision
            snapshot = next
        }
        return result
    }

    func receive(_ page: ChangePage) async throws {
        if page.changes.isEmpty {
            try await perform { try $0.receive(page) }
        } else {
            try await update { try $0.receive(page) }
        }
    }
}

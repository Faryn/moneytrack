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

    func perform<Result: Sendable>(_ work: @Sendable (LedgerStore) throws -> Result) throws -> Result {
        try Task.checkCancellation()
        guard let store else { throw ConnectionError.invalidData }
        return try work(store)
    }

    func update<Result: Sendable>(_ work: @Sendable (LedgerStore) throws -> Result) throws -> (Result, LedgerSnapshot, Int) {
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

    // Operations such as freezing an outbox request do not change the published ledger.
    func perform<Result: Sendable>(_ work: @Sendable (LedgerStore) throws -> Result) async throws -> Result {
        try await database.perform(work)
    }

    @discardableResult
    func update<Result: Sendable>(_ work: @Sendable (LedgerStore) throws -> Result) async throws -> Result {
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

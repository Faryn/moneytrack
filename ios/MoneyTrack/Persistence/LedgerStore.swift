import Foundation
import SwiftData

// The session's database actor owns this store and its ModelContext.
final class LedgerStore: LedgerReadModel {
    private let context: ModelContext
    private let syncStorage: LedgerSyncStorage
    private(set) var categories: [CategoryValue] = []
    private(set) var archivedCategoryIDs: Set<UUID> = []
    private(set) var budgets: [YearBudgetValue] = []
    private(set) var expenses: [ExpenseValue] = []
    private(set) var pendingChanges: [PendingChangeValue] = []
    private(set) var issues: [SyncIssue] = []
    private(set) var annualPlans: [AnnualBudgetPlan] = []
    private(set) var sharedExpenses: [SharedExpenseValue] = []
    private(set) var invitations: [SharingInvitation] = []
    private(set) var repayments: [RepaymentValue] = []
    private(set) var saveCount = 0
    private(set) var revisions: [String: Int64] = [:]
    private var receivedRevisions: [String: Int64] = [:]
    private let fixedToday: Date?
    var today: Date { fixedToday ?? .now }

    init(container: ModelContainer, today: Date? = nil) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        self.context = context
        syncStorage = LedgerSyncStorage(context: context)
        fixedToday = today
        try reloadAll()
        revisions = try syncStorage.formRevisions()
    }

    @discardableResult
    func saveCategory(id: UUID? = nil, name: String, year: Int, annualAmount: Int64?, planSnapshot: AnnualBudgetPlan? = nil, expectedPlanRevision: Int64? = nil) throws -> UUID {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw LedgerError.emptyCategory }
        guard name.count <= 100 else { throw LedgerError.categoryTooLong }
        guard (1900...9999).contains(year),
              annualAmount == nil || (0...Money.maximum).contains(annualAmount!) else { throw LedgerError.invalidAmount }
        let id = id ?? UUID()
        guard !activeCategories.contains(where: { $0.id != id && $0.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame })
        else { throw LedgerError.duplicateCategory }
        let category = CategoryValue(id: id, name: name)
        let existingPlan = planSnapshot ?? annualPlan(year: year)
        if let planSnapshot, let current = annualPlan(year: year), current.id != planSnapshot.id {
            throw ConnectionError.rejected(String(localized: "This year's plan changed. Reopen it before assigning money."))
        }
        let allocationBase = try effectivePlanRevision(snapshot: planSnapshot, expected: expectedPlanRevision)
        var updatedPlan = existingPlan
        if let amount = annualAmount, var plan = updatedPlan {
            guard id != plan.freeCategoryID else { throw ConnectionError.rejected(String(localized: "The default category is reserved for uncategorized entries.")) }
            plan.allocations.removeAll { $0.categoryID == id }
            if amount > 0 { plan.allocations.append(CategoryAllocation(categoryID: id, amount: amount)) }
            plan.allocations.sort { $0.categoryID.uuidString < $1.categoryID.uuidString }
            try plan.validate(); updatedPlan = plan
        }
        let annual = (existingPlan == nil ? annualAmount : nil).map { YearBudgetValue(id: budget(for: id, year: year)?.id ?? UUID(), categoryID: id, year: year, amount: $0) }
        var changes: [PendingChangeValue] = []
        try commit {
            if let record = try context.fetch(FetchDescriptor<CategoryRecord>()).first(where: { $0.id == id }) {
                record.name = name
            } else { context.insert(CategoryRecord(category)) }
            changes.append(try enqueue(entity: "category", id: id, action: "upsert", payload: category, offset: changes.count))
            if let updatedPlan, updatedPlan != existingPlan {
                try putAnnualPlan(updatedPlan)
                let prior = pendingChanges.contains { $0.entity == "budget_plan" && $0.entityID == updatedPlan.id }
                let change = try enqueue(entity: "budget_plan", id: updatedPlan.id, action: "upsert", payload: updatedPlan, offset: changes.count)
                if let allocationBase, !prior { try syncStorage.operationState(change.id)?.baseRevision = allocationBase }
                changes.append(change)
            }
            if let annual {
                if let record = try context.fetch(FetchDescriptor<YearBudgetRecord>()).first(where: { $0.id == annual.id }) {
                    record.amount = annual.amount
                } else { context.insert(YearBudgetRecord(annual)) }
                changes.append(try enqueue(entity: "year_budget", id: annual.id, action: "upsert", payload: annual, offset: changes.count))
            }
        }
        categories.removeAll { $0.id == id }; categories.append(category)
        categories.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if let annual { budgets.removeAll { $0.id == annual.id }; budgets.append(annual) }
        pendingChanges.append(contentsOf: changes)
        if updatedPlan != existingPlan { try reloadAll() }
        return id
    }

    @discardableResult
    func saveExpense(id: UUID? = nil, amount: Int64, description: String, categoryID: UUID?, day: ExpenseDay, expectedRevision: Int64? = nil, conversion: CurrencyConversion? = nil, sharing: NewExpenseSharing? = nil, kind: BookingKind? = nil) throws -> UUID {
        if kind == .income && sharing != nil { throw ConnectionError.rejected(String(localized: "Income cannot be shared.")) }
        if let sharing {
            guard id == nil, sharingConnections.contains(sharing.connection), sharing.userID != sharing.connection.otherID else { throw ConnectionError.rejected(String(localized: "Choose an accepted sharing connection.")) }
        }
        if let id, let shared = sharedExpenses.first(where: { $0.id == id }) {
            guard kind != .income else { throw LedgerError.sharedEditingUnavailable }
            guard let categoryID else { throw LedgerError.missingCategory }
            if expectedRevision != nil { throw LedgerError.sharedEditingUnavailable }
            try editSharedExpense(shared, amount: amount, description: description, categoryID: categoryID,
                                  day: day, paidByUser: shared.paidByUser, ownSplit: shared.ownSplit)
            return id
        }
        guard (1...Money.maximum).contains(amount), conversion == nil || (try? conversion!.euroCents()) == amount else { throw LedgerError.invalidAmount }
        guard description.count <= 500 else { throw LedgerError.descriptionTooLong }
        let fallback = categoryID == nil ? defaultSpendingCategory(year: day.year) : nil
        let categoryID = categoryID ?? fallback!.id
        guard activeCategories.contains(where: { $0.id == categoryID }) || fallback != nil else { throw LedgerError.missingCategory }
        let existing = id.flatMap { identifier in expenses.first { $0.id == identifier } }
        if id != nil && existing == nil { throw LedgerError.missingExpense }
        guard existing == nil || existing!.personalShare == existing!.amount else { throw LedgerError.sharedEditingUnavailable }
        let value = ExpenseValue(id: id ?? UUID(), categoryID: categoryID, amount: amount, personalShare: amount,
                                 description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                                 day: day, createdAt: existing?.createdAt ?? .now, conversion: conversion, kind: kind ?? existing?.kind)
        var pending: PendingChangeValue!
        let priorPending = pendingChanges.contains { $0.entity == "expense" && $0.entityID == value.id }
        try commit {
            var offset = 0
            if let fallback, !categories.contains(where: { $0.id == fallback.id }) {
                context.insert(CategoryRecord(fallback))
                _ = try enqueue(entity: "category", id: fallback.id, action: "upsert", payload: fallback)
                offset = 1
            }
            if let record = try expenseRecord(value.id) {
                guard record.deletedAt == nil else { throw LedgerError.missingExpense }
                record.amount = amount; record.personalShare = amount; record.categoryID = categoryID
                record.descriptionText = value.description; record.calendarDay = day.iso
            } else { context.insert(ExpenseRecord(value)) }
            try putConversion(value.id, value.conversion)
            try putIncome(value.id, value.isIncome)
            pending = try enqueue(entity: "expense", id: value.id, action: "upsert", payload: value, offset: offset)
            if let expectedRevision, !priorPending { try syncStorage.operationState(pending.id)?.baseRevision = expectedRevision }
            if let sharing { try queueEntryShare(value, sharing: sharing, sourceOperationID: pending.id, offset: offset + 1) }
        }
        expenses.removeAll { $0.id == value.id }; expenses.append(value)
        expenses.sort { $0.day == $1.day ? $0.createdAt > $1.createdAt : $0.day > $1.day }
        if fallback != nil || sharing != nil { try reloadAll() } else { pendingChanges.append(pending) }
        return value.id
    }

    func deleteExpense(_ id: UUID) throws {
        if sharedExpenses.contains(where: { $0.id == id }) { try deleteSharedExpense(id); return }
        guard let value = expenses.first(where: { $0.id == id }) else { throw LedgerError.missingExpense }
        guard value.personalShare == value.amount else { throw LedgerError.sharedEditingUnavailable }
        struct Deletion: Codable { let id: UUID; let deletedAt: Date }
        var pending: PendingChangeValue!
        try commit {
            guard let record = try expenseRecord(id), record.deletedAt == nil
            else { throw LedgerError.missingExpense }
            let now = Date.now
            record.deletedAt = now
            pending = try enqueue(entity: "expense", id: id, action: "delete", payload: Deletion(id: id, deletedAt: now))
        }
        expenses.removeAll { $0.id == id }
        pendingChanges.append(pending)
    }

    private func commit(_ changes: () throws -> Void) throws {
        try syncCommit(changes)
        saveCount += 1
    }

    private func enqueue<T: Encodable>(
        entity: String, id: UUID, action: String, payload: T, offset: Int = 0
    ) throws -> PendingChangeValue {
        let sequence = (pendingChanges.last?.sequence ?? 0) + Int64(offset) + 1
        return try syncStorage.enqueue(entity: entity, id: id, action: action, payload: payload, sequence: sequence)
    }
}

// Synchronization never creates a second local domain mutation or running balance.
extension LedgerStore {
    func recordRevision(_ entity: String, _ id: UUID) throws -> Int64 { try syncStorage.remoteState(entity, id)?.revision ?? 0 }
    var cursor: String? { get throws { try syncStorage.metadata().cursor } }
    var hasImportedLocal: Bool { get throws { try syncStorage.metadata().importedLocal } }

    func prepareNextOperation() throws -> (UUID, Data)? {
        guard let first = pendingChanges.first else { return nil }
        let pending: PendingChangeValue
        if issues.contains(where: { $0.id == first.id }) {
            guard let independent = try nextIndependentBooking() else { return nil }
            pending = independent
        } else {
            pending = first
        }
        let state = try syncStorage.operationState(pending.id)
        if state?.issueData != nil { return nil }
        if let data = state?.wireData { return (pending.id, data) }
        let data = try syncStorage.encodeOperation(pending, baseRevision: state == nil ? 0 : state?.baseRevision)
        try syncCommit { try syncStorage.freeze(data, for: pending.id) }
        return (pending.id, data)
    }

    private func nextIndependentBooking() throws -> PendingChangeValue? {
        let rejected = Set(issues.map(\.id))
        var sharedIDs = Set(sharedExpenses.map(\.id))
        sharedIDs.formUnion(pendingChanges.lazy.filter {
            $0.entity == "shared_expense" || $0.entity == "shared_assignment"
        }.map(\.entityID))
        var earlierCategories = Set<UUID>()
        var earlierBookings = Set<UUID>()
        let decoder = JSONDecoder()

        for pending in pendingChanges {
            if pending.entity == "category" { earlierCategories.insert(pending.entityID) }
            guard pending.entity == "expense", earlierBookings.insert(pending.entityID).inserted,
                  !rejected.contains(pending.id), !sharedIDs.contains(pending.entityID) else { continue }

            let categoryID: UUID?
            if pending.action == "delete" {
                categoryID = try expenseRecord(pending.entityID)?.categoryID
            } else if pending.action == "upsert",
                      case .object(let fields) = try? decoder.decode(JSONValue.self, from: pending.payload),
                      case .string(let identifier) = fields["categoryID"] {
                categoryID = UUID(uuidString: identifier)
            } else {
                continue
            }
            guard let categoryID, !earlierCategories.contains(categoryID), !archivedCategoryIDs.contains(categoryID),
                  try recordRevision("category", categoryID) > 0 else { continue }
            return pending
        }
        return nil
    }

    func acknowledge(_ id: UUID, record: RemoteRecord) throws {
        guard let pending = pendingChanges.first(where: { $0.id == id }),
              pending.entity == record.entity, pending.entityID == record.entityID else { throw ConnectionError.invalidData }
        let refreshOneExpense = pending.entity == "expense" && !sharedExpenses.contains { $0.id == pending.entityID }
        var applied = false
        var updatedExpense: ExpenseValue?
        try syncCommit {
            if pending.entity == "expense" {
                try putShared("source_ack", pending.entityID, payload: .object(["operationID": .string(id.uuidString), "revision": .integer(record.revision)]), deleted: false)
            }
            try syncStorage.removeOperation(id)
            let latest = try remember(record)
            if try !syncStorage.advanceDependentBase(after: pending, revision: record.revision) {
                try applyRemote(latest)
                applied = true
                if refreshOneExpense, !latest.deleted {
                    guard let saved = try expenseRecord(latest.entityID) else { throw ConnectionError.invalidData }
                    updatedExpense = try expenseValue(saved)
                }
            }
        }
        if refreshOneExpense {
            pendingChanges.removeAll { $0.id == id }
            if issues.contains(where: { $0.id == id }) { issues.removeAll { $0.id == id } }
            if applied {
                expenses.removeAll { $0.id == pending.entityID }
                if let updatedExpense {
                    let index = expenses.firstIndex {
                        updatedExpense.day > $0.day || (updatedExpense.day == $0.day && updatedExpense.createdAt > $0.createdAt)
                    } ?? expenses.endIndex
                    expenses.insert(updatedExpense, at: index)
                }
            }
        } else {
            try reloadAll()
        }
    }

    func restartPull() throws { try syncCommit { try syncStorage.metadata().cursor = nil } }

    func receive(_ page: ChangePage) throws {
        if page.changes.isEmpty {
            if try cursor != page.cursor { try syncCommit { try syncStorage.metadata().cursor = page.cursor } }
            return
        }
        let expenseOnly = page.changes.allSatisfy { $0.entity == "expense" }
        let sharedIDs = expenseOnly ? Set(sharedExpenses.map(\.id)) : []
        var replacements: [UUID: ExpenseValue] = [:]
        var changedIDs: Set<UUID> = []
        var refreshedIssues: [SyncIssue]?
        try syncCommit {
            let pendingRecords = try syncStorage.pendingRecords()
            let pendingKeys = Set(pendingRecords.map { RemoteRecord.key($0.entityKind, $0.entityID) })
            for record in page.changes {
                let latest = try remember(record)
                if record.entity == "budget_plan" {
                    let value = try latest.payload.decoded(AnnualBudgetPlan.self)
                    if let old = annualPlans.first(where: { $0.year == value.year && $0.id != value.id }),
                       let pending = pendingChanges.first(where: { $0.entity == "budget_plan" && $0.entityID == old.id }) {
                        try syncStorage.recordIssue(SyncIssue(id: pending.id, entity: "budget_plan", entityID: old.id,
                            message: "Another device created this year's budget. Review both plans.", current: latest))
                        continue
                    }
                }
                if record.entity == "year_budget" {
                    let remote = try latest.payload.decoded(YearBudgetValue.self)
                    let budgetRecords = try context.fetch(FetchDescriptor<YearBudgetRecord>())
                    if let pending = pendingRecords.first(where: { pending in
                        pending.entityKind == "year_budget" && pending.entityID != record.entityID && budgetRecords.contains {
                            $0.id == pending.entityID && $0.categoryID == remote.categoryID && $0.year == remote.year
                        }
                    }) {
                        let issue = SyncIssue(id: pending.id, entity: "year_budget", entityID: pending.entityID,
                            message: "Another device created a budget for this category and year. Choose which amount to keep.", current: latest)
                        try syncStorage.recordIssue(issue)
                        continue
                    }
                }
                if !pendingKeys.contains(record.key) {
                    try applyRemote(latest)
                    if expenseOnly && !sharedIDs.contains(latest.entityID) {
                        changedIDs.insert(latest.entityID)
                        if latest.deleted {
                            replacements.removeValue(forKey: latest.entityID)
                        } else {
                            guard let saved = try expenseRecord(latest.entityID) else { throw ConnectionError.invalidData }
                            replacements[latest.entityID] = try expenseValue(saved)
                        }
                    }
                }
            }
            if expenseOnly && !issues.isEmpty { refreshedIssues = try syncStorage.issues() }
            try syncStorage.metadata().cursor = page.cursor
        }
        if expenseOnly {
            if !changedIDs.isEmpty {
                var next = expenses.filter { !changedIDs.contains($0.id) }
                if !replacements.isEmpty {
                    next.append(contentsOf: replacements.values)
                    next.sort { $0.day == $1.day ? $0.createdAt > $1.createdAt : $0.day > $1.day }
                }
                expenses = next
            }
            if let refreshedIssues { issues = refreshedIssues }
        } else {
            try reloadAll()
        }
    }

    func recordIssue(_ id: UUID, message: String, current: RemoteRecord?) throws {
        guard let pending = pendingChanges.first(where: { $0.id == id }) else { throw ConnectionError.invalidData }
        let issue = SyncIssue(id: id, entity: pending.entity, entityID: pending.entityID, message: message, current: current)
        try syncCommit {
            if let current { try remember(current) }
            try syncStorage.recordIssue(issue)
        }
        try reloadAll()
    }

    func resolve(_ issue: SyncIssue, keepLocal: Bool) throws {
        guard issues.contains(issue) else {
            throw ConnectionError.rejected(String(localized: "This conflict changed. Review the current versions before choosing again."))
        }
        if issue.entity == "budget_plan" { try resolvePlan(issue, keepLocal: keepLocal); return }
        if !keepLocal, issue.current == nil, ["category", "expense"].contains(issue.entity) {
            try discardRejectedPersonalChange(issue)
            return
        }
        if issue.entity == "year_budget", issue.current == nil, !keepLocal {
            try syncCommit {
                for pending in pendingChanges.filter({ $0.entity == issue.entity && $0.entityID == issue.entityID }) { try syncStorage.removeOperation(pending.id) }
                if let cached = try syncStorage.remoteState(issue.entity, issue.entityID) { try applyRemote(JSONDecoder().decode(RemoteRecord.self, from: cached.data)) }
                else if let row = try context.fetch(FetchDescriptor<YearBudgetRecord>()).first(where: { $0.id == issue.entityID }) { context.delete(row) }
            }
            try reloadAll(); saveCount += 1; return
        }
        if ["shared_expense", "shared_assignment", "repayment"].contains(issue.entity) {
            try resolveShared(issue, keepLocal: keepLocal); return
        }
        guard let first = pendingChanges.first(where: { $0.id == issue.id }) else { throw ConnectionError.invalidData }
        let selected = pendingChanges.filter { $0.entity == issue.entity && $0.entityID == issue.entityID }
        let originalBase = try syncStorage.operationState(first.id)?.baseRevision ?? 0
        try syncCommit {
            let latest = try localPayload(entity: issue.entity, id: issue.entityID)
            for pending in selected { try syncStorage.removeOperation(pending.id) }
            if !keepLocal {
                guard let current = issue.current else { throw ConnectionError.invalidData }
                let cached = try syncStorage.remoteState(current.entity, current.entityID)
                    .flatMap { try JSONDecoder().decode(RemoteRecord.self, from: $0.data) }
                if current.entityID != issue.entityID && issue.entity == "year_budget" {
                    if let old = try context.fetch(FetchDescriptor<YearBudgetRecord>()).first(where: { $0.id == issue.entityID }) { context.delete(old) }
                }
                try applyRemote(cached ?? current)
            } else if let current = issue.current, current.entityID != issue.entityID && issue.entity == "year_budget" {
                let old = try latest.1.decoded(YearBudgetValue.self)
                let value = YearBudgetValue(id: current.entityID, categoryID: old.categoryID, year: old.year, amount: old.amount)
                if let oldRecord = try context.fetch(FetchDescriptor<YearBudgetRecord>()).first(where: { $0.id == old.id }) { context.delete(oldRecord) }
                if let saved = try context.fetch(FetchDescriptor<YearBudgetRecord>()).first(where: { $0.id == value.id }) { saved.amount = value.amount }
                else { context.insert(YearBudgetRecord(value)) }
                let pending = try enqueue(entity: "year_budget", id: value.id, action: "upsert", payload: value)
                try syncStorage.replaceSequence(pending.id, with: first.sequence, base: current.revision)
            } else if issue.current?.deleted == true && issue.entity == "expense" && latest.0 == "upsert" {
                let old = try latest.1.decoded(ExpenseValue.self)
                let value = ExpenseValue(id: UUID(), categoryID: old.categoryID, amount: old.amount,
                    personalShare: old.personalShare, description: old.description, day: old.day, createdAt: old.createdAt, conversion: old.conversion, kind: old.kind)
                if let current = issue.current { try applyRemote(current) }
                context.insert(ExpenseRecord(value))
                try putConversion(value.id, value.conversion)
                try putIncome(value.id, value.isIncome)
                let pending = try enqueue(entity: "expense", id: value.id, action: "upsert", payload: value)
                try syncStorage.replaceSequence(pending.id, with: first.sequence, base: 0)
            } else if issue.current?.deleted == true && latest.0 == "delete" {
                if let current = issue.current { try applyRemote(current) }
            } else {
                let pending = try enqueue(entity: issue.entity, id: issue.entityID, action: latest.0, payload: latest.1)
                let base = issue.current?.revision ?? originalBase
                try syncStorage.replaceSequence(pending.id, with: first.sequence, base: base)
            }
        }
        try reloadAll()
        saveCount += 1
    }

    private func discardRejectedPersonalChange(_ issue: SyncIssue) throws {
        guard let first = pendingChanges.first(where: { $0.id == issue.id }) else {
            throw ConnectionError.invalidData
        }
        let id = issue.entityID
        if issue.entity == "expense", sharedExpenses.contains(where: { $0.id == id }) || pendingChanges.contains(where: {
            $0.entityID == id && ["shared_expense", "shared_assignment"].contains($0.entity)
        }) {
            throw ConnectionError.rejected(String(localized: "This expense is linked to sharing changes. Its draft was kept."))
        }

        try syncCommit {
            if let cached = try syncStorage.remoteState(issue.entity, id) {
                try applyRemote(JSONDecoder().decode(RemoteRecord.self, from: cached.data))
            } else {
                guard (try syncStorage.operationState(first.id)?.baseRevision ?? 0) == 0 else {
                    throw ConnectionError.invalidData
                }
                if issue.entity == "category" {
                    guard try !categoryHasReferences(id) else {
                        throw ConnectionError.rejected(String(localized: "This category is used by other entries or pending changes. Rename it and try again."))
                    }
                    let descriptor = FetchDescriptor<CategoryRecord>(predicate: #Predicate { $0.id == id })
                    if let row = try context.fetch(descriptor).first { context.delete(row) }
                } else {
                    if let row = try expenseRecord(id) { context.delete(row) }
                    try putConversion(id, nil)
                    try putIncome(id, false)
                }
            }
            for pending in pendingChanges where pending.entity == issue.entity && pending.entityID == id {
                try syncStorage.removeOperation(pending.id)
            }
        }
        try reloadAll()
        saveCount += 1
    }

    private func categoryHasReferences(_ id: UUID) throws -> Bool {
        if expenses.contains(where: { $0.categoryID == id }) || sharedExpenses.contains(where: { $0.categoryID == id }) ||
            budgets.contains(where: { $0.categoryID == id }) ||
            annualPlans.contains(where: { $0.freeCategoryID == id || $0.allocations.contains { $0.categoryID == id } }) {
            return true
        }
        func matches(_ field: JSONValue?) -> Bool {
            guard case .string(let value) = field else { return false }
            return UUID(uuidString: value) == id
        }
        let decoder = JSONDecoder()
        return try pendingChanges.contains { pending in
            guard case .object(let fields) = try decoder.decode(JSONValue.self, from: pending.payload) else { return false }
            if matches(fields["categoryID"]) || matches(fields["freeCategoryID"]) { return true }
            guard case .array(let items) = fields["allocations"] else { return false }
            return items.contains { item in
                guard case .object(let allocation) = item else { return false }
                return matches(allocation["categoryID"])
            }
        }
    }

    // A deliberate, one-time copy into an empty account. The original store stays intact.
    func importLocal(_ source: LedgerStore) throws {
        if try syncStorage.metadata().importedLocal { return }
        guard categories.isEmpty, budgets.isEmpty, annualPlans.isEmpty, expenses.isEmpty, pendingChanges.isEmpty else { throw ConnectionError.notEmpty }
        var categoryIDs: [UUID: UUID] = [:]
        try syncCommit {
            var offset = 0
            for original in source.categories {
                let value = CategoryValue(id: UUID(), name: original.name)
                categoryIDs[original.id] = value.id
                context.insert(CategoryRecord(value))
                _ = try enqueue(entity: "category", id: value.id, action: "upsert", payload: value, offset: offset)
                offset += 1
            }
            for original in source.budgets {
                guard let category = categoryIDs[original.categoryID] else { throw ConnectionError.invalidData }
                let value = YearBudgetValue(id: UUID(), categoryID: category, year: original.year, amount: original.amount)
                context.insert(YearBudgetRecord(value))
                _ = try enqueue(entity: "year_budget", id: value.id, action: "upsert", payload: value, offset: offset)
                offset += 1
            }
            for original in source.annualPlans {
                guard let free = categoryIDs[original.freeCategoryID] else { throw ConnectionError.invalidData }
                let value = AnnualBudgetPlan(id: UUID(), year: original.year, total: original.total, freeCategoryID: free,
                    allocations: try original.allocations.map { item in
                        guard let category = categoryIDs[item.categoryID] else { throw ConnectionError.invalidData }
                        return CategoryAllocation(categoryID: category, amount: item.amount)
                    })
                try putAnnualPlan(value)
                _ = try enqueue(entity: "budget_plan", id: value.id, action: "upsert", payload: value, offset: offset)
                offset += 1
            }
            for original in source.expenses {
                try Task.checkCancellation()
                guard let category = categoryIDs[original.categoryID] else { throw ConnectionError.invalidData }
                let value = ExpenseValue(id: UUID(), categoryID: category, amount: original.amount, personalShare: original.personalShare,
                    description: original.description, day: original.day, createdAt: original.createdAt, conversion: original.conversion, kind: original.kind)
                context.insert(ExpenseRecord(value))
                try putConversion(value.id, value.conversion)
                try putIncome(value.id, value.isIncome)
                _ = try enqueue(entity: "expense", id: value.id, action: "upsert", payload: value, offset: offset)
                offset += 1
            }
            try Task.checkCancellation()
            try syncStorage.metadata().importedLocal = true
        }
        try reloadAll()
    }

    func localPayload(entity: String, id: UUID) throws -> (String, JSONValue) {
        switch entity {
        case "category":
            guard let value = categories.first(where: { $0.id == id }) else { throw ConnectionError.invalidData }
            return ("upsert", try .value(value))
        case "year_budget":
            guard let value = budgets.first(where: { $0.id == id }) else { throw ConnectionError.invalidData }
            return ("upsert", try .value(value))
        case "budget_plan":
            guard let value = annualPlans.first(where: { $0.id == id }) else { throw ConnectionError.invalidData }
            return ("upsert", try .value(value))
        case "expense":
            guard let value = try expenseRecord(id) else { throw ConnectionError.invalidData }
            if let deleted = value.deletedAt {
                return ("delete", .object(["id": .string(id.uuidString), "deletedAt": .string(deleted.ISO8601Format())]))
            }
            return ("upsert", try .value(expenseValue(value)))
        default:
            if let pending = pendingChanges.last(where: { $0.entity == entity && $0.entityID == id }) {
                return (pending.action, try JSONDecoder().decode(JSONValue.self, from: pending.payload))
            }
            throw ConnectionError.invalidData
        }
    }

    private func applyRemote(_ record: RemoteRecord) throws {
        switch record.entity {
        case "category":
            let value = try record.payload.decoded(CategoryValue.self)
            guard value.id == record.entityID, !record.deleted, !value.name.isEmpty else { throw ConnectionError.invalidData }
            if let saved = try context.fetch(FetchDescriptor<CategoryRecord>()).first(where: { $0.id == value.id }) { saved.name = value.name }
            else { context.insert(CategoryRecord(value)) }
        case "year_budget":
            let value = try record.payload.decoded(YearBudgetValue.self)
            guard value.id == record.entityID, !record.deleted, (0...Money.maximum).contains(value.amount),
                  (1900...9999).contains(value.year) else { throw ConnectionError.invalidData }
            if let saved = try context.fetch(FetchDescriptor<YearBudgetRecord>()).first(where: { $0.id == value.id }) { saved.amount = value.amount }
            else { context.insert(YearBudgetRecord(value)) }
        case "budget_plan":
            let value = try record.payload.decoded(AnnualBudgetPlan.self)
            try value.validate()
            guard value.id == record.entityID, !record.deleted else { throw ConnectionError.invalidData }
            try putAnnualPlan(value)
        case "expense":
            let value = try record.payload.decoded(ExpenseValue.self)
            guard value.id == record.entityID, (1...Money.maximum).contains(value.amount), value.personalShare == value.amount else { throw ConnectionError.invalidData }
            guard (1900...9999).contains(value.day.year) else { throw ConnectionError.invalidData }
            if let conversion = value.conversion {
                guard try conversion.euroCents() == value.amount else { throw ConnectionError.invalidData }
            }
            _ = try ExpenseDay(iso: value.day.iso)
            let saved = try expenseRecord(value.id) ?? ExpenseRecord(value)
            if saved.modelContext == nil { context.insert(saved) }
            saved.categoryID = value.categoryID; saved.amount = value.amount; saved.personalShare = value.personalShare
            saved.descriptionText = value.description; saved.calendarDay = value.day.iso; saved.createdAt = value.createdAt
            saved.deletedAt = record.deleted ? .now : nil
            try putConversion(value.id, value.conversion)
            try putIncome(value.id, value.isIncome)
        case "shared_expense", "shared_assignment", "sharing_invitation", "repayment":
            try applySharingRecord(record)
        default: throw ConnectionError.invalidData
        }
    }
    private func expenseRecord(_ id: UUID) throws -> ExpenseRecord? {
        try context.fetch(FetchDescriptor<ExpenseRecord>(predicate: #Predicate { $0.id == id })).first
    }
    private func conversionRecord(_ id: UUID) throws -> LedgerSchemaV5.ConversionRecord? {
        try context.fetch(FetchDescriptor<LedgerSchemaV5.ConversionRecord>(predicate: #Predicate { $0.id == id })).first
    }
    private func incomeRecord(_ id: UUID) throws -> LedgerSchemaV6.IncomeRecord? {
        try context.fetch(FetchDescriptor<LedgerSchemaV6.IncomeRecord>(predicate: #Predicate { $0.id == id })).first
    }
    private func putConversion(_ id: UUID, _ conversion: CurrencyConversion?) throws {
        let saved = try conversionRecord(id)
        if let conversion {
            let data = try JSONEncoder().encode(conversion)
            if let saved { saved.data = data } else { context.insert(LedgerSchemaV5.ConversionRecord(id: id, data: data)) }
        } else if let saved { context.delete(saved) }
    }
    private func putIncome(_ id: UUID, _ isIncome: Bool) throws {
        let saved = try incomeRecord(id)
        if isIncome {
            if saved == nil { context.insert(LedgerSchemaV6.IncomeRecord(id: id)) }
        } else if let saved { context.delete(saved) }
    }
    private func expenseValue(_ record: ExpenseRecord) throws -> ExpenseValue {
        var value = try record.value()
        if try incomeRecord(record.id) != nil { value.kind = .income }
        if let saved = try conversionRecord(record.id) {
            value.conversion = try JSONDecoder().decode(CurrencyConversion.self, from: saved.data)
            guard try value.conversion!.euroCents() == value.amount else { throw ConnectionError.invalidData }
        }
        return value
    }
    @discardableResult
    private func remember(_ record: RemoteRecord) throws -> RemoteRecord {
        let latest = try syncStorage.remember(record)
        if latest.entity == "expense" || latest.entity == "budget_plan" {
            receivedRevisions[latest.key] = latest.revision
        }
        return latest
    }

    private func syncCommit(_ changes: () throws -> Void) throws {
        defer { receivedRevisions.removeAll(keepingCapacity: true) }
        do {
            try changes()
            // One explicit save commits domain data and sync metadata together.
            try context.save()
            revisions.merge(receivedRevisions) { _, new in new }
        } catch {
            context.rollback()
            throw error
        }
    }
    private func reloadAll() throws {
        categories = try context.fetch(FetchDescriptor<CategoryRecord>()).map(\.value)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let categoryKeys = categories.map { RemoteRecord.key("category", $0.id) }
        let categoryStates = try context.fetch(FetchDescriptor<LedgerSchemaV2.RemoteState>(
            predicate: #Predicate { categoryKeys.contains($0.key) }
        ))
        archivedCategoryIDs = Set(try categoryStates.compactMap { state in
            let record = try JSONDecoder().decode(RemoteRecord.self, from: state.data)
            guard case .object(let fields) = record.payload, fields["archived"] == .bool(true) else { return nil }
            return record.entityID
        })
        annualPlans = try context.fetch(FetchDescriptor<LedgerSchemaV4.AnnualPlanRecord>()).map { try $0.value() }
        budgets = try context.fetch(FetchDescriptor<YearBudgetRecord>()).map(\.value)
        let incomeIDs = Set(try context.fetch(FetchDescriptor<LedgerSchemaV6.IncomeRecord>()).map(\.id))
        let conversions = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<LedgerSchemaV5.ConversionRecord>()).map { ($0.id, $0.data) })
        expenses = try context.fetch(FetchDescriptor<ExpenseRecord>(predicate: #Predicate { $0.deletedAt == nil })).map { record in
            var value = try record.value()
            if incomeIDs.contains(record.id) { value.kind = .income }
            if let data = conversions[record.id] {
                value.conversion = try JSONDecoder().decode(CurrencyConversion.self, from: data)
                guard try value.conversion!.euroCents() == value.amount else { throw ConnectionError.invalidData }
            }
            return value
        }
            .sorted { $0.day == $1.day ? $0.createdAt > $1.createdAt : $0.day > $1.day }
        try reloadSharing()
        let sharedIDs = Set(sharedExpenses.map(\.id))
        expenses.removeAll { sharedIDs.contains($0.id) }
        expenses += try sharedExpenses.filter { !$0.deleted }.map { try $0.expense }
        expenses.sort { $0.day == $1.day ? $0.createdAt > $1.createdAt : $0.day > $1.day }
        pendingChanges = try syncStorage.pendingChanges()
        issues = try syncStorage.issues()
    }
}

extension LedgerStore {
    private func queueEntryShare(_ source: ExpenseValue, sharing: NewExpenseSharing, sourceOperationID: UUID, offset: Int) throws {
        let connection = sharing.connection
        let value = SharedExpenseValue(id: source.id, viewerID: sharing.userID, creatorID: sharing.userID,
            recipientID: connection.otherID, creatorName: sharing.username, recipientName: connection.otherName,
            recipientEmail: nil, status: "accepted", amount: source.amount, description: source.description,
            day: source.day, createdAt: source.createdAt, paidByCreator: sharing.paidByUser, creatorSplit: sharing.split,
            categoryID: source.categoryID, assignmentRevision: 1, revision: 0, connection: connection,
            bootstrapRecords: [], history: [], deleted: false, conversion: source.conversion)
        try putShared("shared_expense", source.id, payload: .value(value), deleted: false)
        let fields: JSONValue = .object(["id": .string(source.id.uuidString), "command": .string("share"),
            "recipientID": .string(connection.otherID.uuidString), "sourceOperationID": .string(sourceOperationID.uuidString),
            "paidByCreator": .bool(sharing.paidByUser), "creatorSplit": .string(sharing.split.rawValue)])
        _ = try enqueue(entity: "shared_expense", id: source.id, action: "upsert", payload: fields, offset: offset)
    }
    func shareExpense(_ id: UUID, viewerID: UUID, username: String, email: String,
                      connection: SharingConnection?, paidByUser: Bool, split: PersonalSplit) throws {
        guard let source = expenses.first(where: { $0.id == id }), !sharedExpenses.contains(where: { $0.id == id }) else { throw LedgerError.missingExpense }
        guard !source.isIncome else { throw ConnectionError.rejected(String(localized: "Income cannot be shared.")) }
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard connection != nil || (email.contains("@") && email.count <= 254) else { throw ConnectionError.rejected(String(localized: "Enter the other person's email address.")) }
        let value = SharedExpenseValue(id: id, viewerID: viewerID, creatorID: viewerID,
            recipientID: connection?.otherID, creatorName: username, recipientName: connection?.otherName,
            recipientEmail: connection == nil ? email : nil, status: connection == nil ? "pending" : "accepted",
            amount: source.amount, description: source.description, day: source.day, createdAt: source.createdAt,
            paidByCreator: paidByUser, creatorSplit: split, categoryID: source.categoryID, assignmentRevision: 1, revision: 0,
            connection: connection, bootstrapRecords: [], history: [], deleted: false, conversion: source.conversion)
        var fields: [String: JSONValue] = ["id": .string(id.uuidString), "command": .string("share"),
            "paidByCreator": .bool(paidByUser), "creatorSplit": .string(split.rawValue)]
        if let dependency = pendingChanges.last(where: { $0.entity == "expense" && $0.entityID == id }) {
            fields["sourceOperationID"] = .string(dependency.id.uuidString)
        } else {
            guard let revision = try syncStorage.remoteState("expense", id)?.revision else { throw ConnectionError.rejected(String(localized: "Sync this expense before sharing.")) }
            fields["sourceRevision"] = .integer(revision)
        }
        if let connection { fields["recipientID"] = .string(connection.otherID.uuidString) }
        else { fields["recipientEmail"] = .string(email) }
        try commit {
            try putShared("shared_expense", id, payload: .value(value), deleted: false)
            _ = try enqueue(entity: "shared_expense", id: id, action: "upsert", payload: JSONValue.object(fields))
        }
        try reloadAll()
    }
    func acceptInvitation(_ invitation: SharingInvitation) throws {
        let revision = try syncStorage.remoteState("sharing_invitation", invitation.id)?.revision ?? 1
        try commit {
            let pending = try enqueue(entity: "shared_expense", id: invitation.id, action: "upsert",
                payload: JSONValue.object(["id": .string(invitation.id.uuidString), "command": .string("accept")]))
            try syncStorage.operationState(pending.id)?.baseRevision = revision
        }
        try reloadAll()
    }
    func editSharedExpense(_ original: SharedExpenseValue, amount: Int64, description: String, categoryID: UUID,
                           day: ExpenseDay, paidByUser: Bool, ownSplit: PersonalSplit, conversion: CurrencyConversion? = nil) throws {
        guard !original.deleted, sharedExpenses.first(where: { $0.id == original.id })?.deleted == false,
              (1...Money.maximum).contains(amount), description.count <= 500 else { throw LedgerError.invalidAmount }
        guard activeCategories.contains(where: { $0.id == categoryID }) else { throw LedgerError.missingCategory }
        let selectedConversion = conversion ?? (amount == original.amount ? original.conversion : nil)
        if let selectedConversion { guard try selectedConversion.euroCents() == amount else { throw LedgerError.invalidAmount } }
        let commonChanged = selectedConversion != original.conversion || amount != original.amount || description.trimmingCharacters(in: .whitespacesAndNewlines) != original.description ||
            day != original.day || paidByUser != original.paidByUser || ownSplit != original.ownSplit
        var value = commonChanged ? original : sharedExpenses.first(where: { $0.id == original.id }) ?? original
        value.conversion = selectedConversion
        value.amount = commonChanged ? amount : value.amount; value.description = description.trimmingCharacters(in: .whitespacesAndNewlines); value.day = day
        value.paidByCreator = original.isCreator == paidByUser
        value.creatorSplit = original.isCreator ? ownSplit : ownSplit.reversed
        if !commonChanged, let current = sharedExpenses.first(where: { $0.id == original.id }) { value = current }
        value.categoryID = categoryID
        let priorCommon = pendingChanges.contains { $0.entity == "shared_expense" && $0.entityID == value.id }
        let priorAssignment = pendingChanges.contains { $0.entity == "shared_assignment" && $0.entityID == value.id }
        try commit {
            try putShared("shared_expense", value.id, payload: .value(value), deleted: false)
            if commonChanged {
                let pending = try enqueue(entity: "shared_expense", id: value.id, action: "upsert", payload: commonCommand(value))
                if !priorCommon { try syncStorage.operationState(pending.id)?.baseRevision = original.revision }
            }
            if categoryID != original.categoryID {
                let payload = SharedAssignment(id: value.id, categoryID: categoryID)
                try putShared("shared_assignment", value.id, payload: .value(payload), deleted: false)
                let pending = try enqueue(entity: "shared_assignment", id: value.id, action: "upsert", payload: payload, offset: 1)
                if !priorAssignment { try syncStorage.operationState(pending.id)?.baseRevision = original.assignmentRevision }
            }
        }
        try reloadAll()
    }
    func deleteSharedExpense(_ id: UUID) throws {
        guard var value = sharedExpenses.first(where: { $0.id == id && !$0.deleted }) else { throw LedgerError.missingExpense }
        value.deleted = true
        try commit {
            try putShared("shared_expense", id, payload: .value(value), deleted: true)
            _ = try enqueue(entity: "shared_expense", id: id, action: "delete", payload: JSONValue.object(["id": .string(id.uuidString)]))
        }
        try reloadAll()
    }
    func recordRepayment(connection: SharingConnection, viewerID: UUID, username: String, amount: Int64, day: ExpenseDay) throws {
        let balance = try sharedBalance(connection.id)
        guard balance != 0, (1...Money.maximum).contains(amount), amount <= abs(balance) else { throw LedgerError.invalidAmount }
        let value = RepaymentValue(id: UUID(), viewerID: viewerID, connectionID: connection.id,
            payerID: balance < 0 ? viewerID : connection.otherID, recipientID: balance < 0 ? connection.otherID : viewerID,
            amount: amount, day: day, createdAt: .now, actorName: username, connection: connection)
        guard case .object(var fields) = try JSONValue.value(value) else { throw ConnectionError.invalidData }
        fields["balanceAtConfirmation"] = .integer(balance)
        try commit {
            try putShared("repayment", value.id, payload: .value(value), deleted: false)
            _ = try enqueue(entity: "repayment", id: value.id, action: "upsert", payload: JSONValue.object(fields))
        }
        try reloadAll()
    }

    private func commonCommand(_ value: SharedExpenseValue) throws -> JSONValue {
        .object(["id": .string(value.id.uuidString), "amount": .integer(value.amount), "description": .string(value.description),
            "day": try .value(value.day), "paidByCreator": .bool(value.paidByCreator), "creatorSplit": .string(value.creatorSplit.rawValue), "conversion": try .value(value.conversion)])
    }
    private func putShared(_ kind: String, _ id: UUID, payload: JSONValue, deleted: Bool) throws {
        let data = try JSONEncoder().encode(payload), key = RemoteRecord.key(kind, id)
        if let saved = try context.fetch(FetchDescriptor<LedgerSchemaV3.SharedRecord>(predicate: #Predicate { $0.key == key })).first {
            saved.data = data; saved.deleted = deleted
        } else { context.insert(LedgerSchemaV3.SharedRecord(entity: kind, id: id, data: data, deleted: deleted)) }
    }
    private func applySharingRecord(_ record: RemoteRecord) throws {
        if record.entity == "shared_expense" {
            var value = try record.payload.decoded(SharedExpenseValue.self)
            guard value.id == record.entityID, value.viewerID == value.creatorID || value.viewerID == value.recipientID else { throw ConnectionError.invalidData }
            _ = try value.amounts
            if let conversion = value.conversion { guard try conversion.euroCents() == value.amount else { throw ConnectionError.invalidData } }
            _ = try ExpenseDay(iso: value.day.iso)
            for bootstrap in value.bootstrapRecords {
                let pending = try syncStorage.hasPendingChange(bootstrap.entity, bootstrap.entityID)
                let latest = try remember(bootstrap)
                if !pending { try applyRemote(latest) }
            }
            let assignmentPending = try syncStorage.hasPendingChange("shared_assignment", value.id)
            let assignmentKey = RemoteRecord.key("shared_assignment", value.id)
            let cached = try context.fetch(FetchDescriptor<LedgerSchemaV3.SharedRecord>(predicate: #Predicate { $0.key == assignmentKey })).first
            let knownRevision = try syncStorage.remoteState("shared_assignment", value.id)?.revision ?? 0
            let serverAssignment = SharedAssignment(id: value.id, categoryID: value.categoryID)
            try remember(RemoteRecord(entity: "shared_assignment", entityID: value.id, revision: value.assignmentRevision,
                deleted: false, payload: try .value(serverAssignment)))
            if let cached, assignmentPending || knownRevision > value.assignmentRevision {
                value.categoryID = try JSONDecoder().decode(JSONValue.self, from: cached.data).decoded(SharedAssignment.self).categoryID
            } else {
                let a = SharedAssignment(id: value.id, categoryID: value.categoryID)
                let envelope = RemoteRecord(entity: "shared_assignment", entityID: value.id, revision: value.assignmentRevision, deleted: false, payload: try .value(a))
                try remember(envelope)
                try putShared("shared_assignment", value.id, payload: envelope.payload, deleted: false)
            }
            value.deleted = record.deleted
            value.revision = record.revision
            try putShared(record.entity, record.entityID, payload: .value(value), deleted: record.deleted)
        } else {
            try putShared(record.entity, record.entityID, payload: record.payload, deleted: record.deleted)
        }
    }
    private func reloadSharing() throws {
        let rows = try context.fetch(FetchDescriptor<LedgerSchemaV3.SharedRecord>(predicate: #Predicate { $0.entityKind != "source_ack" }))
        func values<T: Decodable>(_ kind: String, _ type: T.Type) throws -> [T] {
            try rows.filter { $0.entityKind == kind && (kind == "shared_expense" || !$0.deleted) }
                .map { try JSONDecoder().decode(JSONValue.self, from: $0.data).decoded(type) }
        }
        sharedExpenses = try values("shared_expense", SharedExpenseValue.self)
        let assignments = try values("shared_assignment", SharedAssignment.self)
        for index in sharedExpenses.indices {
            if let a = assignments.first(where: { $0.id == sharedExpenses[index].id }) { sharedExpenses[index].categoryID = a.categoryID }
        }
        let accepted = Set(sharedExpenses.filter { $0.status == "accepted" || $0.deleted }.map(\.id))
        invitations = try values("sharing_invitation", SharingInvitation.self).filter { !accepted.contains($0.id) }
        repayments = try values("repayment", RepaymentValue.self).sorted { $0.day > $1.day }
    }
    private func resolveShared(_ issue: SyncIssue, keepLocal: Bool) throws {
        let selected = pendingChanges.filter { $0.entity == issue.entity && $0.entityID == issue.entityID }
        guard let first = selected.first else { throw ConnectionError.invalidData }
        if keepLocal, case .object(let fields) = try JSONDecoder().decode(JSONValue.self, from: first.payload),
           fields["command"] == .string("share") {
            throw ConnectionError.rejected(String(localized: "This expense already has a sharing record. Use the server version and review its participants."))
        }
        try syncCommit {
            var latest = try localPayload(entity: issue.entity, id: issue.entityID)
            if issue.entity == "shared_expense", let value = sharedExpenses.first(where: { $0.id == issue.entityID }), !value.deleted {
                latest = ("upsert", try commonCommand(value))
            }
            for pending in selected { try syncStorage.removeOperation(pending.id) }
            if keepLocal {
                guard issue.current?.deleted != true else { throw ConnectionError.rejected(String(localized: "This shared expense was deleted. Keep its history and create a new expense if needed.")) }
                let pending = try enqueue(entity: issue.entity, id: issue.entityID, action: latest.0, payload: latest.1)
                try syncStorage.replaceSequence(pending.id, with: first.sequence, base: issue.current?.revision ?? 0)
            } else if let cached = try syncStorage.remoteState(issue.entity, issue.entityID) {
                try applyRemote(JSONDecoder().decode(RemoteRecord.self, from: cached.data))
            } else {
                let key = RemoteRecord.key(issue.entity, issue.entityID)
                if let row = try context.fetch(FetchDescriptor<LedgerSchemaV3.SharedRecord>()).first(where: { $0.key == key }) { context.delete(row) }
            }
        }
        try reloadAll(); saveCount += 1
    }
}

extension LedgerStore {
    func defaultSpendingCategory(year: Int) -> CategoryValue {
        if let id = annualPlan(year: year)?.freeCategoryID, let category = categories.first(where: { $0.id == id }) { return category }
        return activeCategories.first { $0.name.compare("Uncategorized", options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame } ?? CategoryValue(id: UUID(), name: "Uncategorized")
    }
    func saveAnnualPlan(year: Int, total: Int64, allocations: [CategoryAllocation], expectedRevision: Int64? = nil, confirmedPlan: AnnualBudgetPlan? = nil) throws {
        let existing = annualPlan(year: year)
        let confirmedBase = try effectivePlanRevision(snapshot: confirmedPlan, expected: expectedRevision)
        let ids = Set(allocations.map(\.categoryID))
        var free = existing.flatMap { p in categories.first { $0.id == p.freeCategoryID } } ?? defaultSpendingCategory(year: year)
        if ids.contains(free.id) {
            guard existing == nil else { throw ConnectionError.rejected(String(localized: "The default category is reserved for uncategorized entries.")) }
            var suffix = 2
            var name = "Uncategorized \(suffix)"
            while activeCategories.contains(where: { $0.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }) {
                suffix += 1
                name = "Uncategorized \(suffix)"
            }
            free = CategoryValue(id: UUID(), name: name)
        }
        let value = AnnualBudgetPlan(id: existing?.id ?? UUID(), year: year, total: total, freeCategoryID: free.id,
            allocations: allocations.sorted { $0.categoryID.uuidString < $1.categoryID.uuidString })
        try value.validate()
        guard allocations.allSatisfy({ a in activeCategories.contains { $0.id == a.categoryID } }) else { throw LedgerError.missingCategory }
        let prior = pendingChanges.contains { $0.entity == "budget_plan" && $0.entityID == value.id }
        try commit {
            var offset = 0
            if !categories.contains(where: { $0.id == free.id }) {
                context.insert(CategoryRecord(free))
                _ = try enqueue(entity: "category", id: free.id, action: "upsert", payload: free)
                offset = 1
            }
            try putAnnualPlan(value)
            let pending = try enqueue(entity: "budget_plan", id: value.id, action: "upsert", payload: value, offset: offset)
            if let confirmedBase, !prior { try syncStorage.operationState(pending.id)?.baseRevision = confirmedBase }
        }
        try reloadAll()
    }
    private func effectivePlanRevision(snapshot: AnnualBudgetPlan?, expected: Int64?) throws -> Int64? {
        guard let snapshot, let cached = try syncStorage.remoteState("budget_plan", snapshot.id),
              try JSONDecoder().decode(RemoteRecord.self, from: cached.data).payload.decoded(AnnualBudgetPlan.self) == snapshot else { return expected }
        return cached.revision
    }
    private func putAnnualPlan(_ original: AnnualBudgetPlan) throws {
        var value = original
        value.allocations.sort { $0.categoryID.uuidString < $1.categoryID.uuidString }
        if let saved = try context.fetch(FetchDescriptor<LedgerSchemaV4.AnnualPlanRecord>()).first(where: { $0.id == value.id }) {
            saved.data = try JSONEncoder().encode(value)
        } else { context.insert(try LedgerSchemaV4.AnnualPlanRecord(value)) }
    }
}

extension LedgerStore {
    private func resolvePlan(_ issue: SyncIssue, keepLocal: Bool) throws {
        let selected = pendingChanges.filter { $0.entity == "budget_plan" && $0.entityID == issue.entityID }
        guard let first = selected.first, let local = annualPlans.first(where: { $0.id == issue.entityID }) else { throw ConnectionError.invalidData }
        try syncCommit {
            for change in selected { try syncStorage.removeOperation(change.id) }
            if keepLocal {
                let canonical = issue.current?.entityID ?? local.id
                let value = AnnualBudgetPlan(id: canonical, year: local.year, total: local.total, freeCategoryID: local.freeCategoryID, allocations: local.allocations)
                if canonical != local.id, let row = try context.fetch(FetchDescriptor<LedgerSchemaV4.AnnualPlanRecord>()).first(where: { $0.id == local.id }) { context.delete(row) }
                try putAnnualPlan(value)
                let pending = try enqueue(entity: "budget_plan", id: canonical, action: "upsert", payload: value)
                try syncStorage.replaceSequence(pending.id, with: first.sequence, base: issue.current?.revision ?? 0)
            } else {
                if let row = try context.fetch(FetchDescriptor<LedgerSchemaV4.AnnualPlanRecord>()).first(where: { $0.id == local.id }) { context.delete(row) }
                if let current = issue.current {
                    let latest = try syncStorage.remoteState(current.entity, current.entityID).flatMap { try JSONDecoder().decode(RemoteRecord.self, from: $0.data) }
                    try applyRemote(latest ?? current)
                } else if let cached = try syncStorage.remoteState("budget_plan", local.id) {
                    try applyRemote(JSONDecoder().decode(RemoteRecord.self, from: cached.data))
                }
            }
        }
        try reloadAll(); saveCount += 1
    }
}

protocol LedgerReadModel {
    var categories: [CategoryValue] { get }
    var archivedCategoryIDs: Set<UUID> { get }
    var budgets: [YearBudgetValue] { get }
    var expenses: [ExpenseValue] { get }
    var annualPlans: [AnnualBudgetPlan] { get }
    var sharedExpenses: [SharedExpenseValue] { get }
    var repayments: [RepaymentValue] { get }
}

extension LedgerReadModel {
    var activeCategories: [CategoryValue] { categories.filter { !archivedCategoryIDs.contains($0.id) } }

    func budget(for categoryID: UUID, year: Int) -> YearBudgetValue? {
        if let plan = annualPlan(year: year) {
            return plan.allocations.first { $0.categoryID == categoryID }.map { YearBudgetValue(id: categoryID, categoryID: categoryID, year: year, amount: $0.amount) }
        }
        return budgets.first { $0.categoryID == categoryID && $0.year == year }
    }

    func overview(month: BudgetMonth) -> [CategoryBudget] {
        if let plan = annualPlan(year: month.year) { return (try? AnnualBudgetCalculator.overview(plan, month: month, categories: activeCategories, expenses: expenses).categories) ?? [] }
        return activeCategories.map {
            BudgetCalculator.category($0, month: month, annual: budget(for: $0.id, year: month.year)?.amount, expenses: expenses)
        }
    }

    func suggestedCategory(description: String) -> UUID? {
        let normalized = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        return expenses.first { $0.description.compare(normalized, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }?.categoryID
    }

    var sharingConnections: [SharingConnection] {
        let all = sharedExpenses.compactMap(\.connection) + repayments.map(\.connection)
        return Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }).values.sorted { $0.otherName < $1.otherName }
    }
    func sharedBalance(_ connection: UUID, excludingRepayment: UUID? = nil) throws -> Int64 {
        try SharedMath.summarize(expenses: sharedExpenses.filter { !$0.deleted && $0.status == "accepted" && $0.connection?.id == connection }.map { try $0.amounts },
            repayments: repayments.filter { $0.connectionID == connection && $0.id != excludingRepayment }
                .map { RepaymentAmounts(amount: $0.amount, paidByUser: $0.paidByUser) }).balance
    }

    func annualPlan(year: Int) -> AnnualBudgetPlan? { annualPlans.first { $0.year == year } }
    func wholeBudget(month: BudgetMonth) throws -> AnnualBudgetOverview? {
        try annualPlan(year: month.year).map { try AnnualBudgetCalculator.overview($0, month: month, categories: activeCategories, expenses: expenses) }
    }
    func legacyAllocations(year: Int) -> [CategoryAllocation] {
        budgets.filter { $0.year == year && $0.amount > 0 }.map { CategoryAllocation(categoryID: $0.categoryID, amount: $0.amount) }
    }
    func displayName(for category: CategoryValue, year: Int) -> String {
        if let plan = annualPlan(year: year) {
            return category.id == plan.freeCategoryID ? String(localized: "Uncategorized") : category.name
        }
        // Before a plan exists, the default bucket uses the canonical stored name.
        let hasLegacyBudget = budgets.contains { $0.categoryID == category.id && $0.year == year && $0.amount > 0 }
        return category.name == "Uncategorized" && !hasLegacyBudget ? String(localized: "Uncategorized") : category.name
    }
}

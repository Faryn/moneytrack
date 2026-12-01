import Foundation
import SwiftData

/// Resolves one reviewed conflict inside LedgerStore's single save/rollback boundary.
struct LedgerConflictResolver {
    let context: ModelContext
    let syncStorage: LedgerSyncStorage
    let records: LedgerRecords
    let snapshot: LedgerSnapshot

    private func enqueue<T: Encodable>(entity: String, id: UUID, action: String, payload: T) throws
        -> PendingChangeValue
    {
        try syncStorage.enqueue(
            entity: entity, id: id, action: action, payload: payload,
            sequence: (snapshot.pendingChanges.last?.sequence ?? 0) + 1)
    }

    func resolve(_ issue: SyncIssue, keepLocal: Bool) throws {
        guard snapshot.issues.contains(issue) else {
            throw ConnectionError.rejected(
                String(
                    localized: "This conflict changed. Review the current versions before choosing again."))
        }
        if issue.entity == "budget_plan" {
            try resolvePlan(issue, keepLocal: keepLocal)
            return
        }
        if !keepLocal, issue.current == nil, ["category", "expense"].contains(issue.entity) {
            try discardRejectedPersonalChange(issue)
            return
        }
        if issue.entity == "year_budget", issue.current == nil, !keepLocal {
            for pending in snapshot.pendingChanges.filter({
                $0.entity == issue.entity && $0.entityID == issue.entityID
            }) { try syncStorage.removeOperation(pending.id) }
            if let cached = try syncStorage.remoteState(issue.entity, issue.entityID) {
                try records.applyRemote(JSONDecoder().decode(RemoteRecord.self, from: cached.data))
            } else if let row = try context.fetch(FetchDescriptor<YearBudgetRecord>()).first(where: {
                $0.id == issue.entityID
            }) {
                context.delete(row)
            }
            return
        }
        if ["shared_expense", "shared_assignment", "repayment"].contains(issue.entity) {
            try resolveShared(issue, keepLocal: keepLocal)
            return
        }
        guard let first = snapshot.pendingChanges.first(where: { $0.id == issue.id }) else {
            throw ConnectionError.invalidData
        }
        let selected = snapshot.pendingChanges.filter {
            $0.entity == issue.entity && $0.entityID == issue.entityID
        }
        let originalBase = try syncStorage.operationState(first.id)?.baseRevision ?? 0
        let latest = try localPayload(entity: issue.entity, id: issue.entityID)
        for pending in selected { try syncStorage.removeOperation(pending.id) }
        if !keepLocal {
            guard let current = issue.current else { throw ConnectionError.invalidData }
            let cached = try syncStorage.remoteState(current.entity, current.entityID)
                .flatMap { try JSONDecoder().decode(RemoteRecord.self, from: $0.data) }
            if current.entityID != issue.entityID && issue.entity == "year_budget" {
                if let old = try context.fetch(FetchDescriptor<YearBudgetRecord>()).first(where: {
                    $0.id == issue.entityID
                }) {
                    context.delete(old)
                }
            }
            try records.applyRemote(cached ?? current)
        } else if let current = issue.current,
            current.entityID != issue.entityID && issue.entity == "year_budget"
        {
            let old = try latest.1.decoded(YearBudgetValue.self)
            let value = YearBudgetValue(
                id: current.entityID, categoryID: old.categoryID, year: old.year, amount: old.amount)
            if let oldRecord = try context.fetch(FetchDescriptor<YearBudgetRecord>()).first(where: {
                $0.id == old.id
            }) {
                context.delete(oldRecord)
            }
            if let saved = try context.fetch(FetchDescriptor<YearBudgetRecord>()).first(where: {
                $0.id == value.id
            }) {
                saved.amount = value.amount
            } else {
                context.insert(YearBudgetRecord(value))
            }
            let pending = try enqueue(
                entity: "year_budget", id: value.id, action: "upsert", payload: value)
            try syncStorage.replaceSequence(pending.id, with: first.sequence, base: current.revision)
        } else if issue.current?.deleted == true && issue.entity == "expense" && latest.0 == "upsert" {
            let old = try latest.1.decoded(ExpenseValue.self)
            let value = ExpenseValue(
                id: UUID(), categoryID: old.categoryID, amount: old.amount,
                personalShare: old.personalShare, description: old.description, day: old.day,
                createdAt: old.createdAt, conversion: old.conversion, kind: old.kind)
            if let current = issue.current { try records.applyRemote(current) }
            context.insert(ExpenseRecord(value))
            try records.putConversion(value.id, value.conversion)
            try records.putIncome(value.id, value.isIncome)
            let pending = try enqueue(entity: "expense", id: value.id, action: "upsert", payload: value)
            try syncStorage.replaceSequence(pending.id, with: first.sequence, base: 0)
        } else if issue.current?.deleted == true && latest.0 == "delete" {
            if let current = issue.current { try records.applyRemote(current) }
        } else {
            let pending = try enqueue(
                entity: issue.entity, id: issue.entityID, action: latest.0, payload: latest.1)
            let base = issue.current?.revision ?? originalBase
            try syncStorage.replaceSequence(pending.id, with: first.sequence, base: base)
        }
    }

    private func discardRejectedPersonalChange(_ issue: SyncIssue) throws {
        guard let first = snapshot.pendingChanges.first(where: { $0.id == issue.id }) else {
            throw ConnectionError.invalidData
        }
        let id = issue.entityID
        if issue.entity == "expense",
            snapshot.sharedExpenses.contains(where: { $0.id == id })
                || snapshot.pendingChanges.contains(where: {
                    $0.entityID == id && ["shared_expense", "shared_assignment"].contains($0.entity)
                })
        {
            throw ConnectionError.rejected(
                String(localized: "This expense is linked to sharing changes. Its draft was kept."))
        }

        if let cached = try syncStorage.remoteState(issue.entity, id) {
            try records.applyRemote(JSONDecoder().decode(RemoteRecord.self, from: cached.data))
        } else {
            guard (try syncStorage.operationState(first.id)?.baseRevision ?? 0) == 0 else {
                throw ConnectionError.invalidData
            }
            if issue.entity == "category" {
                guard try !categoryHasReferences(id) else {
                    throw ConnectionError.rejected(
                        String(
                            localized:
                                "This category is used by other entries or pending changes. Rename it and try again."
                        ))
                }
                let descriptor = FetchDescriptor<CategoryRecord>(predicate: #Predicate { $0.id == id })
                if let row = try context.fetch(descriptor).first { context.delete(row) }
            } else {
                if let row = try records.expenseRecord(id) { context.delete(row) }
                try records.putConversion(id, nil)
                try records.putIncome(id, false)
            }
        }
        for pending in snapshot.pendingChanges
        where pending.entity == issue.entity && pending.entityID == id {
            try syncStorage.removeOperation(pending.id)
        }
    }

    private func categoryHasReferences(_ id: UUID) throws -> Bool {
        if snapshot.expenses.contains(where: { $0.categoryID == id })
            || snapshot.sharedExpenses.contains(where: { $0.categoryID == id })
            || snapshot.budgets.contains(where: { $0.categoryID == id })
            || snapshot.annualPlans.contains(where: {
                $0.freeCategoryID == id || $0.allocations.contains { $0.categoryID == id }
            })
        {
            return true
        }
        func matches(_ field: JSONValue?) -> Bool {
            guard case .string(let value) = field else { return false }
            return UUID(uuidString: value) == id
        }
        let decoder = JSONDecoder()
        return try snapshot.pendingChanges.contains { pending in
            guard case .object(let fields) = try decoder.decode(JSONValue.self, from: pending.payload)
            else { return false }
            if matches(fields["categoryID"]) || matches(fields["freeCategoryID"]) { return true }
            guard case .array(let items) = fields["allocations"] else { return false }
            return items.contains { item in
                guard case .object(let allocation) = item else { return false }
                return matches(allocation["categoryID"])
            }
        }
    }

    private func resolveShared(_ issue: SyncIssue, keepLocal: Bool) throws {
        let selected = snapshot.pendingChanges.filter {
            $0.entity == issue.entity && $0.entityID == issue.entityID
        }
        guard let first = selected.first else { throw ConnectionError.invalidData }
        if keepLocal,
            case .object(let fields) = try JSONDecoder().decode(JSONValue.self, from: first.payload),
            fields["command"] == .string("share")
        {
            throw ConnectionError.rejected(
                String(
                    localized:
                        "This expense already has a sharing record. Use the server version and review its participants."
                ))
        }
        var latest = try localPayload(entity: issue.entity, id: issue.entityID)
        if issue.entity == "shared_expense",
            let value = snapshot.sharedExpenses.first(where: { $0.id == issue.entityID }), !value.deleted
        {
            latest = ("upsert", try records.commonCommand(value))
        }
        for pending in selected { try syncStorage.removeOperation(pending.id) }
        if keepLocal {
            guard issue.current?.deleted != true else {
                throw ConnectionError.rejected(
                    String(
                        localized:
                            "This shared expense was deleted. Keep its history and create a new expense if needed."
                    ))
            }
            let pending = try enqueue(
                entity: issue.entity, id: issue.entityID, action: latest.0, payload: latest.1)
            try syncStorage.replaceSequence(
                pending.id, with: first.sequence, base: issue.current?.revision ?? 0)
        } else if let cached = try syncStorage.remoteState(issue.entity, issue.entityID) {
            try records.applyRemote(JSONDecoder().decode(RemoteRecord.self, from: cached.data))
        } else {
            let key = RemoteRecord.key(issue.entity, issue.entityID)
            if let row = try context.fetch(FetchDescriptor<LedgerSchemaV3.SharedRecord>()).first(where: {
                $0.key == key
            }) {
                context.delete(row)
            }
        }

    }

    private func resolvePlan(_ issue: SyncIssue, keepLocal: Bool) throws {
        let selected = snapshot.pendingChanges.filter {
            $0.entity == "budget_plan" && $0.entityID == issue.entityID
        }
        guard let first = selected.first,
            let local = snapshot.annualPlans.first(where: { $0.id == issue.entityID })
        else { throw ConnectionError.invalidData }
        for change in selected { try syncStorage.removeOperation(change.id) }
        if keepLocal {
            let canonical = issue.current?.entityID ?? local.id
            let value = AnnualBudgetPlan(
                id: canonical, year: local.year, total: local.total, freeCategoryID: local.freeCategoryID,
                allocations: local.allocations)
            if canonical != local.id,
                let row = try context.fetch(FetchDescriptor<LedgerSchemaV4.AnnualPlanRecord>()).first(
                    where: { $0.id == local.id })
            {
                context.delete(row)
            }
            try records.putAnnualPlan(value)
            let pending = try enqueue(
                entity: "budget_plan", id: canonical, action: "upsert", payload: value)
            try syncStorage.replaceSequence(
                pending.id, with: first.sequence, base: issue.current?.revision ?? 0)
        } else {
            if let row = try context.fetch(FetchDescriptor<LedgerSchemaV4.AnnualPlanRecord>()).first(
                where: { $0.id == local.id })
            {
                context.delete(row)
            }
            if let current = issue.current {
                let latest = try syncStorage.remoteState(current.entity, current.entityID).flatMap {
                    try JSONDecoder().decode(RemoteRecord.self, from: $0.data)
                }
                try records.applyRemote(latest ?? current)
            } else if let cached = try syncStorage.remoteState("budget_plan", local.id) {
                try records.applyRemote(JSONDecoder().decode(RemoteRecord.self, from: cached.data))
            }
        }

    }

    func localPayload(entity: String, id: UUID) throws -> (String, JSONValue) {
        switch entity {
        case "category":
            guard let value = snapshot.categories.first(where: { $0.id == id }) else {
                throw ConnectionError.invalidData
            }
            return ("upsert", try .value(value))
        case "year_budget":
            guard let value = snapshot.budgets.first(where: { $0.id == id }) else {
                throw ConnectionError.invalidData
            }
            return ("upsert", try .value(value))
        case "budget_plan":
            guard let value = snapshot.annualPlans.first(where: { $0.id == id }) else {
                throw ConnectionError.invalidData
            }
            return ("upsert", try .value(value))
        case "expense":
            guard let value = try records.expenseRecord(id) else { throw ConnectionError.invalidData }
            if let deleted = value.deletedAt {
                return (
                    "delete",
                    .object(["id": .string(id.uuidString), "deletedAt": .string(deleted.ISO8601Format())])
                )
            }
            return ("upsert", try .value(records.expenseValue(value)))
        default:
            if let pending = snapshot.pendingChanges.last(where: {
                $0.entity == entity && $0.entityID == id
            }) {
                return (pending.action, try JSONDecoder().decode(JSONValue.self, from: pending.payload))
            }
            throw ConnectionError.invalidData
        }
    }
}

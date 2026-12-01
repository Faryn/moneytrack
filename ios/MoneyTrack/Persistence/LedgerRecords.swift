import Foundation
import SwiftData

/// Applies and reads records in the owning ledger's context. Never saves or publishes.
final class LedgerRecords {
    private let context: ModelContext
    private let syncStorage: LedgerSyncStorage
    private(set) var receivedRevisions: [String: Int64] = [:]

    init(context: ModelContext, syncStorage: LedgerSyncStorage) {
        self.context = context
        self.syncStorage = syncStorage
    }

    func clearReceivedRevisions() { receivedRevisions.removeAll(keepingCapacity: true) }

    func applyRemote(_ record: RemoteRecord) throws {
        switch record.entity {
        case "category":
            let value = try record.payload.decoded(CategoryValue.self)
            guard value.id == record.entityID, !record.deleted, !value.name.isEmpty else {
                throw ConnectionError.invalidData
            }
            if let saved = try context.fetch(FetchDescriptor<CategoryRecord>()).first(where: {
                $0.id == value.id
            }) {
                saved.name = value.name
            } else {
                context.insert(CategoryRecord(value))
            }
        case "year_budget":
            let value = try record.payload.decoded(YearBudgetValue.self)
            guard value.id == record.entityID, !record.deleted,
                (0...Money.maximum).contains(value.amount),
                (1900...9999).contains(value.year)
            else { throw ConnectionError.invalidData }
            if let saved = try context.fetch(FetchDescriptor<YearBudgetRecord>()).first(where: {
                $0.id == value.id
            }) {
                saved.amount = value.amount
            } else {
                context.insert(YearBudgetRecord(value))
            }
        case "budget_plan":
            let value = try record.payload.decoded(AnnualBudgetPlan.self)
            try value.validate()
            guard value.id == record.entityID, !record.deleted else { throw ConnectionError.invalidData }
            try putAnnualPlan(value)
        case "expense":
            let value = try record.payload.decoded(ExpenseValue.self)
            guard value.id == record.entityID, (1...Money.maximum).contains(value.amount),
                value.personalShare == value.amount
            else { throw ConnectionError.invalidData }
            guard (1900...9999).contains(value.day.year) else { throw ConnectionError.invalidData }
            if let conversion = value.conversion {
                guard try conversion.euroCents() == value.amount else { throw ConnectionError.invalidData }
            }
            _ = try ExpenseDay(iso: value.day.iso)
            let saved = try expenseRecord(value.id) ?? ExpenseRecord(value)
            if saved.modelContext == nil { context.insert(saved) }
            saved.categoryID = value.categoryID
            saved.amount = value.amount
            saved.personalShare = value.personalShare
            saved.descriptionText = value.description
            saved.calendarDay = value.day.iso
            saved.createdAt = value.createdAt
            saved.deletedAt = record.deleted ? .now : nil
            try putConversion(value.id, value.conversion)
            try putIncome(value.id, value.isIncome)
        case "shared_expense", "shared_assignment", "sharing_invitation", "repayment":
            try applySharingRecord(record)
        default: throw ConnectionError.invalidData
        }
    }

    func expenseRecord(_ id: UUID) throws -> ExpenseRecord? {
        try context.fetch(FetchDescriptor<ExpenseRecord>(predicate: #Predicate { $0.id == id })).first
    }

    private func conversionRecord(_ id: UUID) throws -> LedgerSchemaV5.ConversionRecord? {
        try context.fetch(
            FetchDescriptor<LedgerSchemaV5.ConversionRecord>(predicate: #Predicate { $0.id == id })
        ).first
    }

    private func incomeRecord(_ id: UUID) throws -> LedgerSchemaV6.IncomeRecord? {
        try context.fetch(
            FetchDescriptor<LedgerSchemaV6.IncomeRecord>(predicate: #Predicate { $0.id == id })
        ).first
    }

    func putConversion(_ id: UUID, _ conversion: CurrencyConversion?) throws {
        let saved = try conversionRecord(id)
        if let conversion {
            let data = try JSONEncoder().encode(conversion)
            if let saved {
                saved.data = data
            } else {
                context.insert(LedgerSchemaV5.ConversionRecord(id: id, data: data))
            }
        } else if let saved {
            context.delete(saved)
        }
    }

    func putIncome(_ id: UUID, _ isIncome: Bool) throws {
        let saved = try incomeRecord(id)
        if isIncome {
            if saved == nil { context.insert(LedgerSchemaV6.IncomeRecord(id: id)) }
        } else if let saved {
            context.delete(saved)
        }
    }

    func expenseValue(_ record: ExpenseRecord) throws -> ExpenseValue {
        var value = try record.value()
        if try incomeRecord(record.id) != nil { value.kind = .income }
        if let saved = try conversionRecord(record.id) {
            value.conversion = try JSONDecoder().decode(CurrencyConversion.self, from: saved.data)
            guard try value.conversion!.euroCents() == value.amount else {
                throw ConnectionError.invalidData
            }
        }
        return value
    }

    @discardableResult
    func remember(_ record: RemoteRecord) throws -> RemoteRecord {
        let latest = try syncStorage.remember(record)
        if latest.entity == "expense" || latest.entity == "budget_plan" {
            receivedRevisions[latest.key] = latest.revision
        }
        return latest
    }

    func putShared(_ kind: String, _ id: UUID, payload: JSONValue, deleted: Bool) throws {
        let data = try JSONEncoder().encode(payload)
        let key = RemoteRecord.key(kind, id)
        if let saved = try context.fetch(
            FetchDescriptor<LedgerSchemaV3.SharedRecord>(predicate: #Predicate { $0.key == key })
        ).first {
            saved.data = data
            saved.deleted = deleted
        } else {
            context.insert(
                LedgerSchemaV3.SharedRecord(entity: kind, id: id, data: data, deleted: deleted))
        }
    }

    private func applySharingRecord(_ record: RemoteRecord) throws {
        if record.entity == "shared_expense" {
            var value = try record.payload.decoded(SharedExpenseValue.self)
            guard value.id == record.entityID,
                value.viewerID == value.creatorID || value.viewerID == value.recipientID
            else { throw ConnectionError.invalidData }
            _ = try value.amounts
            if let conversion = value.conversion {
                guard try conversion.euroCents() == value.amount else { throw ConnectionError.invalidData }
            }
            _ = try ExpenseDay(iso: value.day.iso)
            for bootstrap in value.bootstrapRecords {
                let pending = try syncStorage.hasPendingChange(bootstrap.entity, bootstrap.entityID)
                let latest = try remember(bootstrap)
                if !pending { try applyRemote(latest) }
            }
            let assignmentPending = try syncStorage.hasPendingChange("shared_assignment", value.id)
            let assignmentKey = RemoteRecord.key("shared_assignment", value.id)
            let cached = try context.fetch(
                FetchDescriptor<LedgerSchemaV3.SharedRecord>(
                    predicate: #Predicate { $0.key == assignmentKey })
            ).first
            let knownRevision = try syncStorage.remoteState("shared_assignment", value.id)?.revision ?? 0
            let serverAssignment = SharedAssignment(id: value.id, categoryID: value.categoryID)
            try remember(
                RemoteRecord(
                    entity: "shared_assignment", entityID: value.id, revision: value.assignmentRevision,
                    deleted: false, payload: try .value(serverAssignment)))
            if let cached, assignmentPending || knownRevision > value.assignmentRevision {
                value.categoryID = try JSONDecoder().decode(JSONValue.self, from: cached.data).decoded(
                    SharedAssignment.self
                ).categoryID
            } else {
                let a = SharedAssignment(id: value.id, categoryID: value.categoryID)
                let envelope = RemoteRecord(
                    entity: "shared_assignment", entityID: value.id, revision: value.assignmentRevision,
                    deleted: false, payload: try .value(a))
                try remember(envelope)
                try putShared("shared_assignment", value.id, payload: envelope.payload, deleted: false)
            }
            value.deleted = record.deleted
            value.revision = record.revision
            try putShared(record.entity, record.entityID, payload: .value(value), deleted: record.deleted)
        } else {
            try putShared(
                record.entity, record.entityID, payload: record.payload, deleted: record.deleted)
        }
    }

    func putAnnualPlan(_ original: AnnualBudgetPlan) throws {
        var value = original
        value.allocations.sort { $0.categoryID.uuidString < $1.categoryID.uuidString }
        if let saved = try context.fetch(FetchDescriptor<LedgerSchemaV4.AnnualPlanRecord>()).first(
            where: { $0.id == value.id })
        {
            saved.data = try JSONEncoder().encode(value)
        } else {
            context.insert(try LedgerSchemaV4.AnnualPlanRecord(value))
        }
    }

    func commonCommand(_ value: SharedExpenseValue) throws -> JSONValue {
        .object([
            "id": .string(value.id.uuidString), "amount": .integer(value.amount),
            "description": .string(value.description),
            "day": try .value(value.day), "paidByCreator": .bool(value.paidByCreator),
            "creatorSplit": .string(value.creatorSplit.rawValue),
            "conversion": try .value(value.conversion),
        ])
    }
}

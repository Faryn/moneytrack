import Foundation
import SwiftData

/// Persistence for the outbox, sync cursor, and server revisions.
/// LedgerStore owns saves and rollbacks for this shared context.
struct LedgerSyncStorage {
    private let context: ModelContext

    init(context: ModelContext) { self.context = context }

    func enqueue<T: Encodable>(
        entity: String, id: UUID, action: String, payload: T, sequence: Int64
    ) throws -> PendingChangeValue {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let value = PendingChangeValue(id: UUID(), entityID: id, entity: entity, action: action,
                                       sequence: sequence, payload: try encoder.encode(payload))
        let dependency = entity == "shared_assignment" ? "shared_expense" : entity
        let prior = try firstPendingChange(entity, id, including: dependency)
        let base = prior == nil ? try remoteState(entity, id)?.revision ?? 0 : nil
        context.insert(LedgerSchemaV2.OperationState(id: value.id, baseRevision: base))
        context.insert(PendingChangeRecord(value))
        return value
    }

    func encodeOperation(_ pending: PendingChangeValue, baseRevision: Int64?) throws -> Data {
        var payload = try JSONDecoder().decode(JSONValue.self, from: pending.payload)
        if pending.entity == "shared_expense", case .object(var fields) = payload,
           fields["command"] == .string("share") {
            if fields["sourceRevision"] == nil {
                let key = RemoteRecord.key("source_ack", pending.entityID)
                guard let row = try context.fetch(FetchDescriptor<LedgerSchemaV3.SharedRecord>(predicate: #Predicate { $0.key == key })).first,
                      case .object(let ack) = try JSONDecoder().decode(JSONValue.self, from: row.data),
                      ack["operationID"] == fields["sourceOperationID"], let revision = ack["revision"] else { throw ConnectionError.invalidData }
                fields["sourceRevision"] = revision
            }
            fields.removeValue(forKey: "sourceOperationID")
            payload = .object(fields)
        }
        let expectedRevision: Int64
        if let base = baseRevision { expectedRevision = base }
        else { expectedRevision = try remoteState(pending.entity, pending.entityID)?.revision ?? 0 }
        let wire = WireOperation(operationID: pending.id, entity: pending.entity, entityID: pending.entityID,
                                 action: pending.action, expectedRevision: expectedRevision, payload: payload)
        return try JSONEncoder().encode(wire)
    }

    func recordIssue(_ issue: SyncIssue) throws {
        let state = try stateForWrite(issue.id, initialBase: 0)
        state.issueData = try JSONEncoder().encode(issue)
    }

    func freeze(_ data: Data, for id: UUID) throws {
        try stateForWrite(id, initialBase: 0).wireData = data
    }

    func advanceDependentBase(after acknowledged: PendingChangeValue, revision: Int64) throws -> Bool {
        guard let remaining = try firstPendingChange(acknowledged.entity, acknowledged.entityID) else { return false }
        let state = try stateForWrite(remaining.id, initialBase: nil)
        // A dependent edit uses our acknowledged revision, even if a newer peer revision exists.
        if state.baseRevision == nil { state.baseRevision = revision }
        return true
    }

    func hasPendingChange(_ entity: String, _ id: UUID) throws -> Bool {
        try firstPendingChange(entity, id) != nil
    }

    private func firstPendingChange(_ entity: String, _ id: UUID, including dependency: String? = nil) throws -> PendingChangeRecord? {
        let alternative = dependency ?? entity
        // Fetch the matching rows so SwiftData can account for deletions in this transaction before we take the first.
        let request = FetchDescriptor<PendingChangeRecord>(
            predicate: #Predicate { $0.entityID == id && ($0.entityKind == entity || $0.entityKind == alternative) },
            sortBy: [SortDescriptor(\.sequence)]
        )
        return try context.fetch(request).first
    }

    func pendingRecords() throws -> [PendingChangeRecord] {
        try context.fetch(FetchDescriptor<PendingChangeRecord>(sortBy: [SortDescriptor(\.sequence)]))
    }

    func pendingChanges() throws -> [PendingChangeValue] {
        try pendingRecords().map(\.value)
    }

    func issues() throws -> [SyncIssue] {
        let decoder = JSONDecoder()
        let request = FetchDescriptor<LedgerSchemaV2.OperationState>(predicate: #Predicate { $0.issueData != nil })
        return try context.fetch(request).compactMap { state in
            guard let data = state.issueData else { return nil }
            let issue = try decoder.decode(SyncIssue.self, from: data)
            guard let current = issue.current, let saved = try remoteState(current.entity, current.entityID),
                  saved.revision > current.revision else { return issue }
            return SyncIssue(id: issue.id, entity: issue.entity, entityID: issue.entityID, message: issue.message,
                current: try decoder.decode(RemoteRecord.self, from: saved.data))
        }
    }

    func replaceSequence(_ id: UUID, with sequence: Int64, base: Int64) throws {
        try pendingOperation(id)?.sequence = sequence
        try operationState(id)?.baseRevision = base
    }
    func removeOperation(_ id: UUID) throws {
        if let value = try pendingOperation(id) { context.delete(value) }
        if let value = try operationState(id) { context.delete(value) }
    }
    private func pendingOperation(_ id: UUID) throws -> PendingChangeRecord? {
        try context.fetch(FetchDescriptor<PendingChangeRecord>(predicate: #Predicate { $0.id == id })).first
    }

    func operationState(_ id: UUID) throws -> LedgerSchemaV2.OperationState? {
        try context.fetch(FetchDescriptor<LedgerSchemaV2.OperationState>(predicate: #Predicate { $0.id == id })).first
    }

    private func stateForWrite(_ id: UUID, initialBase: Int64?) throws -> LedgerSchemaV2.OperationState {
        if let state = try operationState(id) { return state }
        let state = LedgerSchemaV2.OperationState(id: id, baseRevision: initialBase)
        context.insert(state)
        return state
    }
    func remoteState(_ entity: String, _ id: UUID) throws -> LedgerSchemaV2.RemoteState? {
        let key = RemoteRecord.key(entity, id)
        return try context.fetch(FetchDescriptor<LedgerSchemaV2.RemoteState>(predicate: #Predicate { $0.key == key })).first
    }
    func formRevisions() throws -> [String: Int64] {
        let rows = try context.fetch(FetchDescriptor<LedgerSchemaV2.RemoteState>(
            predicate: #Predicate { $0.key.starts(with: "expense:") || $0.key.starts(with: "budget_plan:") }
        ))
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0.revision) })
    }
    func metadata() throws -> LedgerSchemaV2.SyncState {
        if let state = try context.fetch(FetchDescriptor<LedgerSchemaV2.SyncState>()).first { return state }
        let state = LedgerSchemaV2.SyncState(); context.insert(state); return state
    }
    @discardableResult
    func remember(_ record: RemoteRecord) throws -> RemoteRecord {
        guard record.revision > 0 else { throw ConnectionError.invalidData }
        if let saved = try remoteState(record.entity, record.entityID) {
            if saved.revision > record.revision {
                return try JSONDecoder().decode(RemoteRecord.self, from: saved.data)
            }
            saved.data = try JSONEncoder().encode(record)
            saved.revision = record.revision
        } else {
            context.insert(LedgerSchemaV2.RemoteState(key: record.key, revision: record.revision,
                data: try JSONEncoder().encode(record)))
        }
        return record
    }
}

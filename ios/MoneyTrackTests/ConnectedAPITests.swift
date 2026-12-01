import XCTest
@testable import MoneyTrack

@MainActor
final class ConnectedAPITests: XCTestCase {
    func testRealServerRetryConflictDeletionAndExpiredSessionRecovery() async throws {
        guard let address = ProcessInfo.processInfo.environment["MONEYTRACK_TEST_SERVER"],
              address == "http://127.0.0.1:4004" else { throw XCTSkip("Run scripts/check-connected for the isolated real-server check.") }
        let server = try ServerAddress.parse(address)
        let transport = HTTPTransport()
        let credential = try await transport.signIn(server: server, username: "native-core-fixture", password: "fixture-passphrase-2026")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let aRoot = root.appending(path: "device-a"), bRoot = root.appending(path: "device-b")
        let namespace = StoreNamespace.serverAccount(server, credential.userID)
        var a: LedgerStore? = try LedgerStore(container: LedgerPersistence.container(root: aRoot, namespace: namespace))
        let category = try a!.saveCategory(name: "Restaurants", year: 2026, annualAmount: 120000)
        let expense = try a!.saveExpense(amount: 7800, description: "Theodor", categoryID: category, day: ExpenseDay(iso: "2026-01-15"))
        let lost = try XCTUnwrap(a!.prepareNextOperation())
        let committed = try await transport.push(lost.1, credential: credential)
        a = nil
        a = try LedgerStore(container: LedgerPersistence.container(root: aRoot, namespace: namespace))
        XCTAssertEqual(try a!.prepareNextOperation()?.1, lost.1)
        let replay = try await transport.push(lost.1, credential: credential)
        XCTAssertEqual(replay, committed)
        try a!.acknowledge(lost.0, record: replay)
        try await pump(a!, transport, credential)
        XCTAssertEqual(a!.overview(month: .init(year: 2026, month: 1)).first?.remaining, 2200)
        let b = try LedgerStore(container: LedgerPersistence.container(root: bRoot, namespace: namespace))
        try await pump(b, transport, credential)
        XCTAssertEqual(b.expenses.count, 1)
        try b.saveExpense(id: expense, amount: 9800, description: "Changed on another client", categoryID: category, day: ExpenseDay(iso: "2026-01-15"))
        try await pump(b, transport, credential)
        try a!.saveExpense(id: expense, amount: 8800, description: "My offline edit", categoryID: category, day: ExpenseDay(iso: "2026-01-15"))
        let stale = try XCTUnwrap(a!.prepareNextOperation())
        do {
            _ = try await transport.push(stale.1, credential: credential)
            XCTFail("Stale edit should not overwrite the server")
        } catch let conflict as ServerRejection {
            XCTAssertEqual(try conflict.current?.payload.decoded(ExpenseValue.self).amount, 9800)
            try a!.recordIssue(stale.0, message: conflict.message, current: conflict.current)
        }
        XCTAssertEqual(a!.expenses.first?.amount, 8800)
        try a!.resolve(XCTUnwrap(a!.issues.first), keepLocal: true)
        try await pump(a!, transport, credential)
        try await pump(b, transport, credential)
        XCTAssertEqual(b.expenses.first?.amount, 8800)
        try b.deleteExpense(expense)
        let deletion = try XCTUnwrap(b.prepareNextOperation())
        try await pump(b, transport, credential)
        let repeatedDeletion = try await transport.push(deletion.1, credential: credential)
        XCTAssertTrue(repeatedDeletion.deleted)
        try await pump(a!, transport, credential)
        XCTAssertTrue(a!.expenses.isEmpty)
        XCTAssertEqual(a!.overview(month: .init(year: 2026, month: 1)).first?.remaining, 10000)

        try await transport.signOut(credential)
        let vault = EphemeralVault(); try vault.write(credential)
        let session = AppSession(vault: vault, transport: transport, root: aRoot)
        try await session.open()
        let expiringStore = try XCTUnwrap(session.store)
        try await expiringStore.update {
            try $0.saveExpense(amount: 5000, description: "Saved after session expired",
                categoryID: category, day: ExpenseDay(iso: "2026-01-15"))
        }
        await session.synchronize()
        let deadline = Date.now.addingTimeInterval(10)
        while !session.needsAuthentication && Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(session.needsAuthentication)
        XCTAssertEqual(session.store?.snapshot.pendingChanges.count, 1)
        let prepared = try await expiringStore.perform { try $0.prepareNextOperation() }
        let preserved = try XCTUnwrap(prepared)
        try await session.signIn(server: address, username: "native-core-fixture", password: "fixture-passphrase-2026", copyLocal: false)
        let syncDeadline = Date.now.addingTimeInterval(10)
        while (session.store?.snapshot.pendingChanges.isEmpty != true || session.isSyncing) && Date.now < syncDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(session.store?.snapshot.pendingChanges.count, 0)
        XCTAssertEqual(session.store?.snapshot.expenses.count, 1)
        XCTAssertEqual(session.store?.snapshot.expenses.first?.amount, 5000)
        let request = try JSONDecoder().decode(WireOperation.self, from: preserved.1)
        XCTAssertEqual(session.store?.snapshot.expenses.first?.id, request.entityID)
        try await session.signOut()
    }

    func testRealServerEmailVerificationRequestRetryAndRejectedCode() async throws {
        guard let address = ProcessInfo.processInfo.environment["MONEYTRACK_TEST_SERVER"], address == "http://127.0.0.1:4004" else {
            throw XCTSkip("Run scripts/check-connected for the isolated real-server check.")
        }
        let transport = HTTPTransport()
        let credential = try await transport.signIn(server: ServerAddress.parse(address), username: "native-core-fixture", password: "fixture-passphrase-2026")
        let initial = try await transport.emailStatus(credential: credential)
        XCTAssertNil(initial.verifiedEmail)
        let id = UUID(), email = "fixture-\(id.uuidString.lowercased())@example.org"
        let pending = try await transport.requestEmail(email, requestID: id, credential: credential)
        XCTAssertEqual(pending.verificationID, id)
        XCTAssertEqual(pending.pendingEmail, email)
        let retried = try await transport.requestEmail(email, requestID: id, credential: credential)
        XCTAssertEqual(pending.verificationID, retried.verificationID)
        XCTAssertEqual(pending.pendingEmail, retried.pendingEmail)
        XCTAssertEqual(pending.expiresAt, retried.expiresAt)
        do {
            _ = try await transport.verifyEmail(id: id, code: "notacode", credential: credential)
            XCTFail("An invalid code must not prove ownership")
        } catch let rejection as ServerRejection {
            XCTAssertTrue(rejection.message.contains("incorrect or expired"))
        }
        let afterFailure = try await transport.emailStatus(credential: credential)
        XCTAssertEqual(afterFailure.verificationID, id)
        XCTAssertNil(afterFailure.verifiedEmail)
        try await transport.signOut(credential)
    }

    func testUnrelatedBookingReachesSecondDeviceWhileCategoryConflictIsPending() async throws {
        guard let address = ProcessInfo.processInfo.environment["MONEYTRACK_TEST_SERVER"],
              address == "http://127.0.0.1:4004" else { throw XCTSkip("Run scripts/check-connected for the isolated real-server check.") }
        let transport = HTTPTransport()
        let server = try ServerAddress.parse(address)
        let first = try await transport.signIn(server: server, username: "native-queue-fixture", password: "fixture-passphrase-2026")
        let second = try await transport.signIn(server: server, username: "native-queue-fixture", password: "fixture-passphrase-2026")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let firstRoot = root.appending(path: "device-a")
        let namespace = StoreNamespace.serverAccount(server, first.userID)
        let peer = try LedgerStore(container: LedgerPersistence.container(root: root.appending(path: "device-b"), namespace: namespace))
        let food = try peer.saveCategory(name: "Food", year: 2026, annualAmount: nil)
        let travel = try peer.saveCategory(name: "Travel", year: 2026, annualAmount: nil)
        try await pump(peer, transport, second)

        let waiting: UUID, independent: UUID
        do {
            let offline = try LedgerStore(container: LedgerPersistence.container(root: firstRoot, namespace: namespace))
            try await pump(offline, transport, first)
            try peer.saveCategory(id: food, name: "Renamed on the second device", year: 2026, annualAmount: nil)
            try await pump(peer, transport, second)
            try offline.saveCategory(id: food, name: "Offline rename", year: 2026, annualAmount: nil)
            let day = try ExpenseDay(iso: "2026-01-15")
            waiting = try offline.saveExpense(amount: 100, description: "Groceries", categoryID: food, day: day)
            independent = try offline.saveExpense(amount: 500, description: "Train", categoryID: travel, day: day)
        }

        let vault = EphemeralVault()
        try vault.write(first)
        let session = AppSession(vault: vault, transport: transport, root: firstRoot)
        try await session.open()
        let store = try XCTUnwrap(session.store)
        try await waitForSync(session)
        XCTAssertEqual(store.snapshot.issues.map(\.entityID), [food])
        XCTAssertEqual(store.snapshot.pendingChanges.map(\.entityID), [food, waiting])
        XCTAssertEqual(store.snapshot.categories.first { $0.id == food }?.name, "Offline rename")
        try await pump(peer, transport, second)
        XCTAssertEqual(peer.expenses.map(\.id), [independent])

        let issue = try XCTUnwrap(store.snapshot.issues.first)
        try await store.update { try $0.resolve(issue, keepLocal: false) }
        try await waitForSync(session)
        try await pump(peer, transport, second)
        XCTAssertEqual(Set(peer.expenses.map(\.id)), [waiting, independent])
        XCTAssertEqual(store.snapshot.categories.first { $0.id == food }?.name, "Renamed on the second device")
        XCTAssertTrue(store.snapshot.pendingChanges.isEmpty)
        XCTAssertTrue(store.snapshot.issues.isEmpty)
        try await session.signOut()
        try await transport.signOut(second)
    }

    private func waitForSync(_ session: AppSession) async throws {
        await session.synchronize()
        let deadline = ContinuousClock.now + .seconds(5)
        while session.isSyncing && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(session.isSyncing)
        XCTAssertNil(session.syncError)
    }

    private func pump(_ store: LedgerStore, _ transport: HTTPTransport, _ credential: SessionCredential) async throws {
        while let (id, data) = try store.prepareNextOperation() {
            let response = try await transport.push(data, credential: credential)
            try store.acknowledge(id, record: response)
        }
        repeat {
            let page = try await transport.pull(cursor: store.cursor, credential: credential)
            try store.receive(page)
            if !page.hasMore { break }
        } while true
    }
}

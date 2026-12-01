import Foundation
import Observation
import XCTest
@testable import MoneyTrack

@MainActor
final class SyncFaultTests: XCTestCase {
    func testSharedBalanceRefreshAppliesPeerRepaymentWhileUploadWaits() async throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = credential("refresh-while-pushing")
        let person = SharingConnection(id: UUID(), otherID: UUID(), otherName: "Partner")
        let category = try remoteCategory("Meals")
        let day = try ExpenseDay(iso: "2026-11-17")
        let expense = SharedExpenseValue(id: UUID(), viewerID: account.userID, creatorID: account.userID,
            recipientID: person.otherID, creatorName: "Tester", recipientName: person.otherName, recipientEmail: nil,
            status: "accepted", amount: 7800, description: "Dinner", day: day, createdAt: .now, paidByCreator: true,
            creatorSplit: .half, categoryID: category.entityID, assignmentRevision: 1, revision: 1, connection: person,
            bootstrapRecords: [], history: [], deleted: false)
        let repayment = RepaymentValue(id: UUID(), viewerID: account.userID, connectionID: person.id,
            payerID: person.otherID, recipientID: account.userID, amount: 1500, day: day,
            createdAt: .now, actorName: person.otherName, connection: person)
        let shared = try RemoteRecord(entity: "shared_expense", entityID: expense.id, revision: 1, deleted: false, payload: .value(expense))
        let payment = try RemoteRecord(entity: "repayment", entityID: repayment.id, revision: 1, deleted: false, payload: .value(repayment))
        let upload = Suspension()
        let session = try await openSession(root, credential: account, transport: FaultTransport(
            push: { data, _ in
                await upload.pause()
                return try accepted(data)
            },
            pull: { cursor, _ in
                .init(changes: cursor == "seed" ? [payment] : [], cursor: "paid", hasMore: false)
            }
        ))
        let store = try XCTUnwrap(session.store)
        let expenseRoute = try XCTUnwrap(SharedPushRoute(userInfo: [
            "type": "shared_expense", "targetID": expense.id.uuidString
        ]))
        let repaymentRoute = try XCTUnwrap(SharedPushRoute(userInfo: [
            "type": "repayment", "targetID": repayment.id.uuidString
        ]))
        XCTAssertNil(SharedPushRoute(userInfo: ["type": "repayment", "targetID": "invalid"]))
        XCTAssertNil(expenseRoute.detail(in: store.snapshot))
        try await store.receive(.init(changes: [category, shared], cursor: "seed", hasMore: false))
        XCTAssertEqual(expenseRoute.detail(in: store.snapshot), .expense(expense.id))
        XCTAssertNil(repaymentRoute.detail(in: store.snapshot))
        try await store.update { try $0.saveCategory(name: "Still uploading", year: 2026, annualAmount: nil) }
        XCTAssertEqual(try store.snapshot.sharedBalance(person.id), 3900)

        let sync = Task { await session.synchronize() }
        defer { Task { await upload.resume() } }
        try await waitUntil { await upload.waiting }
        let checked = await session.refreshSharedBalances()

        XCTAssertTrue(checked)
        XCTAssertEqual(repaymentRoute.detail(in: store.snapshot), .person(person))
        XCTAssertEqual(try store.snapshot.sharedBalance(person.id), 2400)
        XCTAssertEqual(store.snapshot.pendingChanges.count, 1)
        XCTAssertNotNil(session.lastBalanceCheck)
        await upload.resume()
        await sync.value
        XCTAssertTrue(store.snapshot.pendingChanges.isEmpty)
        XCTAssertEqual(store.snapshot.repayments.map(\.id), [repayment.id])
    }

    func testBalanceCheckTimeSurvivesRelaunchAndStaysWithItsAccount() async throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let vault = EphemeralVault()
        let account = credential("persisted-check")
        try vault.write(account)
        let online = AppSession(vault: vault, transport: FaultTransport(), root: root,
            monitorConnectivity: false, defaults: defaults)
        try await online.open()
        let firstCheck = await online.refreshSharedBalances()
        XCTAssertTrue(firstCheck)
        let savedCheck = try XCTUnwrap(online.lastBalanceCheck)

        let offline = AppSession(vault: vault, transport: FaultTransport(pull: { _, _ in
            throw URLError(.notConnectedToInternet)
        }), root: root, monitorConnectivity: false, defaults: defaults)
        try await offline.open()
        let secondCheck = await offline.refreshSharedBalances()
        XCTAssertFalse(secondCheck)
        XCTAssertEqual(offline.lastBalanceCheck, savedCheck)

        try await offline.signOut()
        XCTAssertNil(offline.lastBalanceCheck)
        try vault.write(credential("other-check"))
        try await offline.open()
        XCTAssertNil(offline.lastBalanceCheck)
    }

    func testDatabaseWorkDoesNotBlockMainActorAndPublishesAfterCommit() async throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await LedgerSession.open(root: root, namespace: .localDevice, today: nil)
        let (started, signal) = AsyncStream<Bool>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let save = Task {
            try await store.update { store in
                signal.yield(Thread.isMainThread)
                signal.finish()
                guard release.wait(timeout: .now() + 3) == .success else { throw URLError(.timedOut) }
                return try store.saveCategory(name: "Test", year: 2026, annualAmount: nil)
            }
        }
        var iterator = started.makeAsyncIterator()
        let onMain = await iterator.next()
        XCTAssertEqual(onMain, false)
        XCTAssertTrue(store.snapshot.categories.isEmpty)
        release.signal()
        let id = try await save.value
        XCTAssertEqual(store.snapshot.categories.map(\.id), [id])
        XCTAssertEqual(store.snapshot.pendingChanges.map(\.entityID), [id])
    }

    func testEmptyPagePersistsCursorWithoutPublishingLedger() async throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await LedgerSession.open(root: root, namespace: .localDevice, today: nil)
        let updated = XCTestExpectation(description: "Ledger refresh")
        withObservationTracking { _ = store.snapshot } onChange: { updated.fulfill() }
        updated.isInverted = true

        try await store.receive(.init(changes: [], cursor: "empty-page", hasMore: false))
        let reopened = try await LedgerSession.open(root: root, namespace: .localDevice, today: nil)
        let savedCursor = try await reopened.perform { try $0.cursor }
        XCTAssertEqual(savedCursor, "empty-page")
        await fulfillment(of: [updated], timeout: 0.05)
    }

    func testLostResponseRetriesFrozenOperationExactlyOnce() async throws {
        let account = credential("retry")
        let uploads = UploadProbe(failures: 1)
        let transport = FaultTransport(push: { data, _ in try await uploads.push(data) })
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await openSession(root, credential: account, transport: transport)
        let store = try XCTUnwrap(session.store)
        try await store.update { try $0.saveCategory(name: "Offline category", year: 2026, annualAmount: nil) }
        let prepared = try await store.perform { try $0.prepareNextOperation() }
        let frozen = try XCTUnwrap(prepared).1

        await session.synchronize()

        let result = await uploads.result()
        XCTAssertEqual(result.requests, [frozen, frozen])
        XCTAssertEqual(result.commits, 1)
        XCTAssertTrue(store.snapshot.pendingChanges.isEmpty)
        XCTAssertTrue(store.snapshot.issues.isEmpty)
        XCTAssertNil(session.syncError)
        XCTAssertNotNil(session.lastSync)
    }

    func testPersistentTimeoutStopsRetryingAndKeepsFrozenBytes() async throws {
        let uploads = UploadProbe(failures: 10)
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await openSession(root, credential: credential("timeout"),
            transport: FaultTransport(push: { data, _ in try await uploads.push(data) }))
        let store = try XCTUnwrap(session.store)
        try await store.update { try $0.saveCategory(name: "Pending category", year: 2026, annualAmount: nil) }
        let prepared = try await store.perform { try $0.prepareNextOperation() }
        let frozen = try XCTUnwrap(prepared).1

        await session.synchronize()

        let result = await uploads.result()
        XCTAssertEqual(result.requests, [frozen, frozen, frozen])
        let pending = try await store.perform { try $0.prepareNextOperation()?.1 }
        XCTAssertEqual(pending, frozen)
        XCTAssertTrue(store.snapshot.issues.isEmpty)
        XCTAssertFalse(session.isSyncing)
        XCTAssertFalse(session.needsAuthentication)
        XCTAssertNotNil(session.syncError)
    }

    func testRepeatedPaginationCursorCannotCommitInvalidPage() async throws {
        let first = try remoteCategory("Valid page")
        let invalid = try remoteCategory("Invalid next page")
        let pages = PullProbe(pages: [
            .init(changes: [first], cursor: "page-one", hasMore: true),
            .init(changes: [invalid], cursor: "page-one", hasMore: true)
        ])
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await openSession(root, credential: credential("cursor"),
            transport: FaultTransport(pull: { cursor, _ in try await pages.pull(cursor) }))
        let store = try XCTUnwrap(session.store)

        await session.synchronize()

        let cursors = await pages.requests
        XCTAssertEqual(cursors, [nil, "page-one"])
        let savedCursor = try await store.perform { try $0.cursor }
        XCTAssertEqual(savedCursor, "page-one")
        XCTAssertEqual(store.snapshot.categories.map(\.id), [first.entityID])
        XCTAssertFalse(session.isSyncing)
        XCTAssertNotNil(session.syncError)
    }

    func testPullTimeoutResumesFromLastCommittedPage() async throws {
        let first = try remoteCategory("First page"), second = try remoteCategory("Second page")
        let pages = PullProbe(pages: [
            .init(changes: [first], cursor: "page-one", hasMore: true),
            nil,
            .init(changes: [second], cursor: "page-two", hasMore: false)
        ])
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await openSession(root, credential: credential("interrupted-pull"),
            transport: FaultTransport(pull: { cursor, _ in try await pages.pull(cursor) }))
        let store = try XCTUnwrap(session.store)

        await session.synchronize()

        let cursors = await pages.requests
        XCTAssertEqual(cursors, [nil, "page-one", "page-one"])
        let savedCursor = try await store.perform { try $0.cursor }
        XCTAssertEqual(savedCursor, "page-two")
        XCTAssertEqual(Set(store.snapshot.categories.map(\.id)), [first.entityID, second.entityID])
        XCTAssertNil(session.syncError)
    }

    func testNewAccountCanSyncWhileCancelledRequestFinishesLate() async throws {
        let oldAccount = credential("old"), newAccount = credential("new")
        let oldRequest = Suspension(), newRequest = Suspension()
        let remote = try remoteCategory("New account category")
        let transport = FaultTransport(signIn: { newAccount }, push: { data, _ in
            await oldRequest.pause()
            return try accepted(data)
        }, pull: { _, _ in
            await newRequest.pause()
            return .init(changes: [remote], cursor: "new-account", hasMore: false)
        })
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await openSession(root, credential: oldAccount, transport: transport)
        let oldStore = try XCTUnwrap(session.store)
        try await oldStore.update { try $0.saveCategory(name: "Pending on old account", year: 2026, annualAmount: nil) }
        let prepared = try await oldStore.perform { try $0.prepareNextOperation() }
        let frozen = try XCTUnwrap(prepared).1
        let oldSync = Task { await session.synchronize() }
        defer { Task { await oldRequest.resume(); await newRequest.resume() } }
        try await waitUntil { await oldRequest.waiting }

        try await session.signOut()
        XCTAssertFalse(session.isSyncing)
        try await session.signIn(server: newAccount.server.absoluteString, username: newAccount.username, password: "fixture", copyLocal: false)
        try await waitUntil { await newRequest.waiting }
        await oldRequest.resume()
        await oldSync.value

        XCTAssertTrue(session.isSyncing)
        XCTAssertEqual(session.credential, newAccount)
        let pending = try await oldStore.perform { try $0.prepareNextOperation()?.1 }
        XCTAssertEqual(pending, frozen)
        XCTAssertTrue(try XCTUnwrap(session.store).snapshot.categories.isEmpty)
        await newRequest.resume()
        try await waitUntil { !session.isSyncing }
        XCTAssertEqual(session.store?.snapshot.categories.map(\.id), [remote.entityID])
        XCTAssertNil(session.syncError)
    }

    func testLateSignInCannotRestoreAccountAfterSignOut() async throws {
        let result = credential("late-login")
        let request = Suspension()
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await openSession(root, credential: nil, transport: FaultTransport(signIn: {
            await request.pause()
            return result
        }))
        let login = Task {
            try await session.signIn(server: result.server.absoluteString, username: result.username,
                password: "fixture", copyLocal: false)
        }
        defer { Task { await request.resume() } }
        try await waitUntil { await request.waiting }
        try await session.signOut()
        await request.resume()
        do {
            try await login.value
            XCTFail("An older sign-in must not override sign-out")
        } catch is CancellationError {}
        XCTAssertNil(session.credential)
    }

    func testCancellingSignInCopyPreservesTheSourceAndLeavesTheDestinationEmpty() async throws {
        let account = credential("copy")
        let pull = Suspension()
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await openSession(root, credential: nil, transport: FaultTransport(
            signIn: { account },
            pull: { _, _ in
                await pull.pause()
                return .init(changes: [], cursor: "catchup", hasMore: false)
            }
        ))
        let source = try XCTUnwrap(session.store)
        let original = try await source.update { try $0.saveCategory(name: "Local", year: 2026, annualAmount: nil) }
        var copying = false
        let signIn = Task {
            try await session.signIn(server: account.server.absoluteString, username: account.username,
                password: "fixture", copyLocal: true) { copying = true }
        }
        defer { Task { await pull.resume() } }
        try await waitUntil { await pull.waiting }
        XCTAssertTrue(copying)
        signIn.cancel()
        await pull.resume()
        do {
            try await signIn.value
            XCTFail("Cancelled sign-in should not publish the copied profile")
        } catch is CancellationError {}
        XCTAssertNil(session.credential)
        XCTAssertEqual(session.store?.snapshot.categories.map(\.id), [original])
        let destination = try await LedgerSession.open(root: root, namespace: .serverAccount(account.server, account.userID), today: nil)
        XCTAssertTrue(destination.snapshot.categories.isEmpty)
        XCTAssertTrue(destination.snapshot.pendingChanges.isEmpty)
    }

    func testHTTPProxyPagesAndMalformedSuccessesAreTemporary() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FaultResponseProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let transport = HTTPTransport(session: session)
        for host in ["proxy404", "proxy401", "proxy409", "proxy422", "bad200", "wrong409"] {
            do {
                _ = try await transport.push(Data(), credential: credential(host))
                XCTFail("Expected a temporary error for \(host)")
            } catch ConnectionError.unavailable {}
        }
        do {
            _ = try await transport.pull(cursor: nil, credential: credential("real401"))
            XCTFail("Expected the server's authentication rejection")
        } catch ConnectionError.unauthorized {}
        do {
            _ = try await transport.push(Data(), credential: credential("real422"))
            XCTFail("Expected the server's record rejection")
        } catch let rejection as ServerRejection {
            XCTAssertEqual(rejection.message, "Invalid fields")
        }
    }

    private func openSession(_ root: URL, credential: SessionCredential?, transport: FaultTransport) async throws -> AppSession {
        let vault = EphemeralVault()
        if let credential { try vault.write(credential) }
        let session = AppSession(vault: vault, transport: transport, root: root, monitorConnectivity: false)
        try await session.open()
        return session
    }

    private func credential(_ host: String) -> SessionCredential {
        SessionCredential(userID: UUID(), username: host, server: URL(string: "https://\(host).example.invalid")!, token: "fixture")
    }

    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    }

    private func remoteCategory(_ name: String) throws -> RemoteRecord {
        let category = CategoryValue(id: UUID(), name: name)
        return .init(entity: "category", entityID: category.id, revision: 1, deleted: false, payload: try .value(category))
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for scripted network state")
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private struct FaultTransport: SyncTransport {
    var signIn: @Sendable () async throws -> SessionCredential = { throw ConnectionError.invalidData }
    var push: @Sendable (Data, SessionCredential) async throws -> RemoteRecord = { data, _ in try accepted(data) }
    var pull: @Sendable (String?, SessionCredential) async throws -> ChangePage = { _, _ in
        .init(changes: [], cursor: "caught-up", hasMore: false)
    }

    func signIn(server: URL, username: String, password: String) async throws -> SessionCredential { try await signIn() }
    func push(_ data: Data, credential: SessionCredential) async throws -> RemoteRecord { try await push(data, credential) }
    func pull(cursor: String?, credential: SessionCredential) async throws -> ChangePage { try await pull(cursor, credential) }
    func signOut(_ credential: SessionCredential) async throws {}
}

private func accepted(_ data: Data) throws -> RemoteRecord {
    let wire = try JSONDecoder().decode(WireOperation.self, from: data)
    return .init(entity: wire.entity, entityID: wire.entityID, revision: wire.expectedRevision + 1,
        deleted: false, payload: wire.payload)
}

private actor UploadProbe {
    private var failures: Int
    private var requests: [Data] = []
    private var committed: [Data: RemoteRecord] = [:]

    init(failures: Int) { self.failures = failures }

    func push(_ data: Data) throws -> RemoteRecord {
        requests.append(data)
        let record = try committed[data] ?? accepted(data)
        committed[data] = record
        if failures > 0 {
            failures -= 1
            throw URLError(.networkConnectionLost)
        }
        return record
    }

    func result() -> (requests: [Data], commits: Int) { (requests, committed.count) }
}

private actor PullProbe {
    private let pages: [ChangePage?]
    private(set) var requests: [String?] = []

    init(pages: [ChangePage?]) { self.pages = pages }

    func pull(_ cursor: String?) throws -> ChangePage {
        requests.append(cursor)
        guard requests.count <= pages.count else { throw ConnectionError.invalidData }
        guard let page = pages[requests.count - 1] else { throw URLError(.timedOut) }
        return page
    }
}

private actor Suspension {
    private var continuation: CheckedContinuation<Void, Never>?
    private var resumed = false
    var waiting: Bool { continuation != nil }

    func pause() async {
        guard !resumed else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func resume() {
        resumed = true
        continuation?.resume()
        continuation = nil
    }
}

private final class FaultResponseProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let status: Int, body: String
        switch url.host?.split(separator: ".").first {
        case "proxy401": (status, body) = (401, "<html>Gateway authentication</html>")
        case "proxy404": (status, body) = (404, "<html>Gateway route missing</html>")
        case "proxy409": (status, body) = (409, "<html>Gateway conflict</html>")
        case "proxy422": (status, body) = (422, "<html>Invalid response</html>")
        case "wrong409": (status, body) = (409, #"{"error":"gateway_conflict","message":"Proxy response"}"#)
        case "bad200": (status, body) = (200, "{\"record\":")
        case "real401": (status, body) = (401, #"{"error":"unauthorized","message":"Sign in"}"#)
        default: (status, body) = (422, #"{"error":"validation_failed","message":"Invalid fields"}"#)
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

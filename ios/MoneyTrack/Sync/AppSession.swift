import Foundation
import Observation
import Network
import UIKit
import UserNotifications

@MainActor @Observable
final class AppSession {
    private(set) var store: LedgerSession?
    private(set) var credential: SessionCredential?
    private(set) var isSyncing = false
    private(set) var needsAuthentication = false
    private(set) var status = String(localized: "On this iPhone")
    private(set) var lastSync: Date?
    private(set) var lastBalanceCheck: Date?
    private(set) var syncError: String?
    private(set) var sharedAlertsEnabled = false
    private(set) var changingSharedAlerts = false
    private(set) var sharedAlertsError: String?
    private let vault: any CredentialVault
    private let transport: any SyncTransport
    private let root: URL?
    private let localNamespace: StoreNamespace
    private let fixedToday: Date?
    private let monitor = NWPathMonitor()
    private let monitorConnectivity: Bool
    private let defaults: UserDefaults
    private var monitoring = false
    private var reachable: Bool?
    private var generation = 0
    private var syncTask: Task<Void, Never>?
    private var pullTask: Task<Void, Error>?
    private var pushUpload: Task<Void, Never>?
    private var lastPushReceipt: UUID?
    private var requestedAgain = false
    var profileKey: String { credential?.profileKey ?? localNamespace.directoryName }

    init(vault: any CredentialVault = KeychainVault(), transport: any SyncTransport = HTTPTransport(),
         root: URL? = nil, localNamespace: StoreNamespace = .localDevice, today: Date? = nil,
         monitorConnectivity: Bool = true, defaults: UserDefaults = .standard) {
        self.vault = vault; self.transport = transport; self.root = root
        self.localNamespace = localNamespace; fixedToday = today
        self.monitorConnectivity = monitorConnectivity
        self.defaults = defaults
    }

    deinit { monitor.cancel() }

    func open() async throws {
        let started = generation
        let saved = try vault.read()
        let namespace = saved.map { StoreNamespace.serverAccount($0.server, $0.userID) } ?? localNamespace
        let opened = try await LedgerSession.open(root: root, namespace: namespace, today: fixedToday)
        try checkCurrent(started)
        resetSync()
        credential = saved; store = opened
        if let saved { lastBalanceCheck = savedBalanceCheck(for: saved) }
        if let saved { sharedAlertsEnabled = defaults.bool(forKey: pushPreferenceKey(for: saved)) }
        needsAuthentication = false
        status = saved == nil ? String(localized: "On this iPhone") : String(localized: "Ready to sync")
        if monitorConnectivity && !monitoring {
            monitoring = true
            monitor.pathUpdateHandler = { [weak self] path in
                let reachable = path.status == .satisfied
                Task { @MainActor [weak self] in
                    self?.reachable = reachable
                    if reachable { await self?.synchronize() }
                }
            }
            monitor.start(queue: DispatchQueue(label: "MoneyTrack.Connectivity"))
        }
    }

    func signIn(server: String, username: String, password: String, copyLocal: Bool, onCopy: () -> Void = {}) async throws {
        let url = try ServerAddress.parse(server)
        let started = generation
        let signedIn = try await transport.signIn(server: url, username: username, password: password)
        do {
            try checkCurrent(started)
            if let current = credential, current.profileKey != signedIn.profileKey {
                throw ConnectionError.rejected(String(localized: "Sign out before switching to a different account or server. Your saved entries will stay separate."))
            }
            let destination = try await LedgerSession.open(root: root, namespace: .serverAccount(url, signedIn.userID), today: fixedToday)
            try checkCurrent(started)
            if copyLocal && credential == nil {
                onCopy()
                // Catch up first so copying cannot overwrite an account that already has records.
                try await pullAll(into: destination, credential: signedIn, generation: started)
                try checkCurrent(started)
                let root = self.root, namespace = localNamespace, today = fixedToday
                try await destination.update { store in
                    let container = try LedgerPersistence.container(root: root, namespace: namespace)
                    let source = try LedgerStore(container: container, today: today)
                    try store.importLocal(source)
                }
                try checkCurrent(started)
            }
            try vault.write(signedIn)
            resetSync()
            credential = signedIn; store = destination; needsAuthentication = false
            lastBalanceCheck = savedBalanceCheck(for: signedIn)
            sharedAlertsEnabled = defaults.bool(forKey: pushPreferenceKey(for: signedIn))
            status = String(localized: "Ready to sync")
            Task { await self.synchronize() }
        } catch {
            Task { [transport] in try? await transport.signOut(signedIn) }
            throw error
        }
    }

    func signOut() async throws {
        resetSync()
        let started = generation
        let local: LedgerSession
        do {
            local = try await LedgerSession.open(root: root, namespace: localNamespace, today: fixedToday)
            try checkCurrent(started)
            if PushEnvironment.configured != nil { try AlertPreviewKey.clear() }
            try vault.clear()
        } catch {
            if generation == started { Task { await self.synchronize() } }
            throw error
        }
        let old = credential
        resetSync()
        credential = nil; store = local; needsAuthentication = false
        status = String(localized: "On this iPhone")
        if let old { try? await transport.signOut(old) }
    }

    func synchronize() async {
        guard let credential, let store, !needsAuthentication else { return }
        if syncTask != nil { requestedAgain = true; return }
        let started = generation
        isSyncing = true
        status = String(localized: "Syncing…")
        syncError = nil
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runSync(into: store, credential: credential, generation: started)
        }
        syncTask = task
        await task.value
    }

    private func resetSync() {
        generation += 1
        syncTask?.cancel()
        syncTask = nil
        pullTask?.cancel()
        pullTask = nil
        isSyncing = false
        requestedAgain = false
        lastSync = nil
        lastBalanceCheck = nil
        syncError = nil
        pushUpload?.cancel()
        pushUpload = nil
        lastPushReceipt = nil
        changingSharedAlerts = false
        sharedAlertsEnabled = false
        sharedAlertsError = nil
    }

    private func checkCurrent(_ started: Int) throws {
        try Task.checkCancellation()
        guard generation == started else { throw CancellationError() }
    }

    private func runSync(into store: LedgerSession, credential: SessionCredential, generation started: Int) async {
        defer {
            if generation == started {
                syncTask = nil
                isSyncing = false
                if requestedAgain {
                    requestedAgain = false
                    Task { await self.synchronize() }
                }
            }
        }
        let delays: [Duration] = [.seconds(1), .seconds(3)]
        for attempt in 0...delays.count {
            do {
                try checkCurrent(started)
                try await pushAll(from: store, credential: credential, generation: started)
                try await pullCurrent(into: store, credential: credential, generation: started)
                try checkCurrent(started)
                lastSync = .now
                status = store.snapshot.issues.isEmpty ? String(localized: "Up to date") : String(localized: "Changes need review")
                return
            } catch ConnectionError.unauthorized {
                guard generation == started, !Task.isCancelled else { return }
                markAuthenticationExpired()
                return
            } catch {
                guard generation == started, !Task.isCancelled else { return }
                if attempt < delays.count, isTemporarySyncError(error) {
                    do { try await Task.sleep(for: delays[attempt]) }
                    catch { return }
                    continue
                }
                status = String(localized: "Saved on this iPhone · couldn't sync")
                syncError = isTemporarySyncError(error) ? ConnectionError.unavailable.localizedDescription : error.localizedDescription
                return
            }
        }
    }

    /// Refresh incoming balances without waiting for a potentially large upload queue.
    @discardableResult
    func refreshSharedBalances() async -> Bool {
        guard let credential, let store, !needsAuthentication, reachable != false, !Task.isCancelled else { return false }
        let started = generation
        do {
            try await pullCurrent(into: store, credential: credential, generation: started)
            try checkCurrent(started)
            return true
        } catch ConnectionError.unauthorized {
            if generation == started, !Task.isCancelled { markAuthenticationExpired() }
            return false
        } catch {
            return false
        }
    }

    private func pullCurrent(into store: LedgerSession, credential: SessionCredential, generation started: Int) async throws {
        try checkCurrent(started)
        if let pullTask {
            return try await pullTask.value
        }
        let task = Task {
            defer { if generation == started { pullTask = nil } }
            let checked = Date.now
            try await pullAll(into: store, credential: credential, generation: started)
            try checkCurrent(started)
            defaults.set(checked, forKey: balanceCheckKey(for: credential))
            lastBalanceCheck = checked
        }
        pullTask = task
        try await task.value
    }

    private func balanceCheckKey(for credential: SessionCredential) -> String {
        "BalanceCheck." + StoreNamespace.serverAccount(credential.server, credential.userID).directoryName
    }

    private func savedBalanceCheck(for credential: SessionCredential) -> Date? {
        defaults.object(forKey: balanceCheckKey(for: credential)) as? Date
    }

    private func markAuthenticationExpired() {
        needsAuthentication = true
        status = String(localized: "Sign in again to resume syncing")
    }

    private func isTemporarySyncError(_ error: any Error) -> Bool {
        if case ConnectionError.unavailable = error { return true }
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: return true
        default: return false
        }
    }

    private func pushAll(from store: LedgerSession, credential: SessionCredential, generation started: Int) async throws {
        while let (id, data) = try await store.perform({ try $0.prepareNextOperation() }) {
            try checkCurrent(started)
            do {
                let record = try await transport.push(data, credential: credential)
                try checkCurrent(started)
                try await store.update { try $0.acknowledge(id, record: record) }
            } catch let issue as ServerRejection {
                try checkCurrent(started)
                try await store.update { try $0.recordIssue(id, message: issue.message, current: issue.current) }
            }
        }
    }

    private func pullAll(into store: LedgerSession, credential: SessionCredential, generation started: Int) async throws {
        var restarted = false
        var seenCursors = Set<String>()
        var cursor = try await store.perform { try $0.cursor }
        if let cursor { seenCursors.insert(cursor) }
        repeat {
            try checkCurrent(started)
            let page: ChangePage
            do { page = try await transport.pull(cursor: cursor, credential: credential) }
            catch ConnectionError.invalidCursor {
                try checkCurrent(started)
                guard !restarted else { throw ConnectionError.invalidCursor }
                restarted = true
                seenCursors.removeAll()
                try await store.perform { try $0.restartPull() }
                cursor = nil
                continue
            }
            try checkCurrent(started)
            let unchanged = !page.hasMore && page.changes.isEmpty && page.cursor == cursor
            guard !page.cursor.isEmpty, !page.hasMore || !page.changes.isEmpty,
                  unchanged || seenCursors.insert(page.cursor).inserted else { throw ConnectionError.invalidData }
            try await store.receive(page)
            cursor = page.cursor
            if !page.hasMore { break }
        } while true
    }
}


extension AppSession {
    func emailStatus() async throws -> AccountEmailStatus {
        try await emailOperation { try await self.transport.emailStatus(credential: $0) }
    }
    func requestEmail(_ address: String, requestID: UUID) async throws -> AccountEmailStatus {
        try await emailOperation { try await self.transport.requestEmail(address, requestID: requestID, credential: $0) }
    }
    func verifyEmail(id: UUID, code: String) async throws -> AccountEmailStatus {
        let value = try await emailOperation { try await self.transport.verifyEmail(id: id, code: code, credential: $0) }
        Task { await self.synchronize() }
        return value
    }
    private func emailOperation(_ operation: (SessionCredential) async throws -> AccountEmailStatus) async throws -> AccountEmailStatus {
        guard let credential, !needsAuthentication else { throw ConnectionError.unauthorized }
        let started = generation
        do {
            let result = try await operation(credential)
            try Task.checkCancellation()
            guard started == generation else { throw CancellationError() }
            return result
        } catch {
            if started == generation, case ConnectionError.unauthorized = error {
                needsAuthentication = true
                status = String(localized: "Sign in to sync")
            }
            throw error
        }
    }
}

extension AppSession {
    func setSharedAlerts(_ enabled: Bool) async {
        guard PushEnvironment.configured != nil, let credential, !needsAuthentication, !changingSharedAlerts else { return }
        let started = generation
        changingSharedAlerts = true
        sharedAlertsError = nil
        defer { if generation == started { changingSharedAlerts = false } }

        do {
            if enabled {
                let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                try checkCurrent(started)
                guard allowed else {
                    throw ConnectionError.rejected(String(localized: "Allow notifications for Spendie in Settings."))
                }
            } else {
                // Finish any registration for this session before removing it.
                await pushUpload?.value
                try checkCurrent(started)
                try AlertPreviewKey.clear()
                try await transport.unregisterPush(credential: credential)
                try checkCurrent(started)
                lastPushReceipt = nil
            }

            defaults.set(enabled, forKey: pushPreferenceKey(for: credential))
            sharedAlertsEnabled = enabled
            if enabled { requestDeviceToken() }
        } catch {
            if generation == started, !Task.isCancelled { sharedAlertsError = error.localizedDescription }
        }
    }

    func refreshPushRegistration() async {
        guard PushEnvironment.configured != nil, credential != nil, sharedAlertsEnabled, !needsAuthentication else { return }
        let started = generation
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard generation == started, !Task.isCancelled, sharedAlertsEnabled else { return }

        if [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus) {
            requestDeviceToken()
        } else {
            await setSharedAlerts(false)
        }
    }

    func uploadPushToken(_ token: SharedPushInbox.DeviceToken) async {
        guard let environment = PushEnvironment.configured, let credential else { return }
        let started = generation
        while let pushUpload {
            await pushUpload.value
            guard generation == started, !Task.isCancelled else { return }
        }
        guard sharedAlertsEnabled, !needsAuthentication, !changingSharedAlerts,
              lastPushReceipt != token.receipt, !Task.isCancelled else { return }

        let task = Task {
            defer { if generation == started { pushUpload = nil } }
            do {
                try checkCurrent(started)
                let previewKey = credential.server.scheme == "https"
                    ? try? AlertPreviewKey.registeredKey(for: credential.token) : nil
                try await transport.registerPush(deviceToken: token.value, environment: environment,
                                                 previewKey: previewKey, credential: credential)
                try checkCurrent(started)
                lastPushReceipt = token.receipt
                sharedAlertsError = nil
            } catch {
                if generation == started, !Task.isCancelled { sharedAlertsError = error.localizedDescription }
            }
        }
        pushUpload = task
        await task.value
    }

    private func requestDeviceToken() {
        SharedPushInbox.shared.registrationFailed = false
        UIApplication.shared.registerForRemoteNotifications()
    }

    private func pushPreferenceKey(for credential: SessionCredential) -> String {
        "SharedAlerts." + StoreNamespace.serverAccount(credential.server, credential.userID).directoryName
    }
}

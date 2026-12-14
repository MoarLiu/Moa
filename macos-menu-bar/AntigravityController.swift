import Darwin
import Foundation
import Security

struct AntigravityAccount: Codable, Identifiable {
    var id: UUID
    var name: String
    var identity: String
    var email: String
    var updatedAt: Date
    // Accounts saved by earlier Moa versions have no mode field.
    var loginMode: AntigravityLoginMode?
    var mode: AntigravityLoginMode { loginMode ?? .legacy }
}

struct AntigravityAccountOverview {
    var accounts: [AntigravityAccount] = []
    var currentID: UUID?
    var message: String?
    var mode: AntigravityLoginMode?

    func requiresSignIn(_ account: AntigravityAccount) -> Bool {
        guard let mode else { return false }
        return account.mode != mode
    }

    func detail(for account: AntigravityAccount) -> String {
        guard account.mode == .unified || requiresSignIn(account) else { return account.email }
        let label = account.mode == .unified ? MoaL10n.text("Unified sign-in") : MoaL10n.text("Legacy sign-in")
        return [account.email, label].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

final class AntigravityController {
    private struct LoginLocation: Equatable {
        let mode: AntigravityLoginMode
        let hasMarker: Bool
    }

    private struct LiveState: Equatable {
        let location: LoginLocation
        var keychain: Data?
        var fallback: Data?

        func replacing(with login: AntigravityLogin?) -> LiveState {
            LiveState(location: location, keychain: login?.data,
                      fallback: location.mode == .legacy ? login?.fileData : nil)
        }
        func primaryLogin() throws -> AntigravityLogin? {
            try (keychain ?? fallback).map { try AntigravityLogin($0, mode: location.mode) }
        }
    }
    private struct Database: Codable {
        var version = 1
        var accounts: [AntigravityAccount] = []
    }
    let storageURL: URL
    let fallbackURL: URL
    let unifiedMarkerURL: URL
    private let home: URL
    private let store: AntigravityCredentialStoring
    private let runtime: AntigravityAppManaging
    private let lock = NSRecursiveLock()
    private let fm = FileManager.default

    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         store: AntigravityCredentialStoring = AntigravityKeychain(),
         runtime: AntigravityAppManaging = AntigravityAppManager()) {
        home = MoaDataRoot.homeDirectory(environment: environment).resolvingSymlinksInPath()
        storageURL = home.appendingPathComponent("Library/Application Support/Moa/antigravity-accounts/accounts.json")
        fallbackURL = home.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
        unifiedMarkerURL = home.appendingPathComponent(".gemini/antigravity-unified-session")
        self.store = store
        self.runtime = runtime
    }

    func accounts() throws -> [AntigravityAccount] { try lock.withLock { try load().accounts } }

    /// Called on a background queue. Passive refresh never requests Keychain UI.
    func overview() throws -> AntigravityAccountOverview {
        try lock.withLock {
            let database = try load()
            var overview = AntigravityAccountOverview(accounts: database.accounts)
            do {
                let location = try loginLocation()
                overview.mode = location.mode
                let login = try readLive(at: location, interaction: false).primaryLogin()
                overview.currentID = database.accounts.first { $0.mode == location.mode && $0.identity == login?.identity }?.id
                if location.mode == .unified {
                    if login == nil {
                        overview.message = MoaL10n.text("Unified sign-in · Sign in to Antigravity, then save the current login.")
                    } else if overview.currentID == nil {
                        overview.message = MoaL10n.text("Unified sign-in · Save the current login to switch back to this account.")
                    } else {
                        overview.message = MoaL10n.text("Unified sign-in · Check the account in Antigravity after switching.")
                    }
                }
            } catch AntigravityError.keychain(let status) where [errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled].contains(status) {
                overview.message = MoaL10n.text("Use Save Current Login to allow Moa to read the Antigravity login in Keychain.")
            } catch {
                overview.message = error.localizedDescription
            }
            return overview
        }
    }

    @discardableResult
    func saveCurrent(name: String) throws -> AntigravityAccount {
        try operation {
            let name = try validatedName(name)
            var database = try load()
            try runtime.validateInstallation()
            try runtime.ensureNoOtherClients()
            let location = try loginLocation()
            let wasRunning = runtime.isRunning
            try runtime.quit()
            do {
                try runtime.ensureStopped()
                let state = try readLiveAfterQuit(expected: location)
                guard let login = try state.primaryLogin() else {
                    throw AntigravityError.message("Sign in to Antigravity with your Google account before saving the current login.")
                }
                try preserveDifferentFallback(state, primary: login, in: &database)
                let account = try capture(login, name: name, in: &database)
                if wasRunning { try runtime.launch() }
                return account
            } catch {
                if wasRunning && !runtime.isRunning { try? runtime.launch() }
                throw error
            }
        }
    }

    @discardableResult
    func apply(id: UUID) throws -> AntigravityAccount {
        try operation {
            var database = try load()
            guard let target = database.accounts.first(where: { $0.id == id }) else { throw missingAccount }
            let location = try loginLocation()
            guard target.mode == location.mode else {
                throw AntigravityError.message("This account uses a different sign-in format. Sign in again in Antigravity and save the current login.")
            }
            guard let data = try store.read(.saved(id), interaction: true) else { throw missingAccount }
            let login = try AntigravityLogin(data, mode: target.mode)
            guard login.identity == target.identity else { throw missingAccount }
            try changeLogin(to: login, at: location, database: &database)
            return target
        }
    }

    func prepareNewLogin() throws {
        try operation {
            var database = try load()
            try changeLogin(to: nil, at: loginLocation(), database: &database)
        }
    }

    private func changeLogin(to target: AntigravityLogin?, at location: LoginLocation, database: inout Database) throws {
        try runtime.validateInstallation()
        try runtime.ensureNoOtherClients()
        if location.mode == .unified, !location.hasMarker, !runtime.prefersUnifiedLogin, target == nil {
            // With only a keychain item as evidence, clearing it would silently
            // select legacy credentials on the next launch of an older client.
            throw AntigravityError.message("Open Antigravity and finish setting up unified sign-in before adding an account.")
        }
        let wasRunning = runtime.isRunning
        try runtime.quit()
        var replaced: LiveState?
        do {
            try runtime.ensureStopped()
            let original = try readLiveAfterQuit(expected: location)
            let current = try original.primaryLogin()
            try preserveDifferentFallback(original, primary: current, in: &database)
            if let current { _ = try capture(current, name: nil, in: &database) }
            // Selecting the same Google account retains its latest refreshed grant.
            let destination = original.replacing(with: target?.identity == current?.identity ? current : target)
            if location.mode == .legacy || original != destination {
                try replaceLive(with: destination, expected: original)
                replaced = original
            }
            try runtime.launch()
        } catch {
            let failure = error
            if let original = replaced {
                do {
                    try runtime.quit()
                    try runtime.ensureStopped()
                    let latest = try readLiveAfterQuit(expected: location)
                    let primary = try latest.primaryLogin()
                    let originalIdentity = try original.primaryLogin()?.identity
                    if location.mode == .unified, let primary,
                       primary.identity != target?.identity, primary.identity != originalIdentity {
                        throw AntigravityError.recoveryRequired
                    }
                    try preserveDifferentFallback(latest, primary: primary, in: &database)
                    if let primary { _ = try capture(primary, name: nil, in: &database) }
                    // A restart of the same account can rotate its grant before
                    // failing. Restoring the old bytes would also poison the saved
                    // snapshot on the next attempt, when the live login is captured.
                    let recovery: LiveState
                    if let primary, primary.identity == originalIdentity {
                        recovery = original.replacing(with: primary)
                    } else {
                        recovery = original
                    }
                    try replaceLive(with: recovery, expected: latest)
                } catch {
                    throw AntigravityError.recoveryRequired
                }
            }
            if case AntigravityError.recoveryRequired = failure { throw failure }
            if wasRunning && !runtime.isRunning { try? runtime.launch() }
            throw failure
        }
        // A successful LaunchServices call only confirms that the app opened.
        // If another client changed accounts at launch, leave its session alone.
        if location.mode == .unified, let target {
            let activeLocation = try loginLocation()
            guard activeLocation.mode == .unified,
                  try readLive(at: activeLocation, interaction: true).primaryLogin()?.identity == target.identity else {
                throw AntigravityError.message("The active login changed after reopening. Check the account in Antigravity and save it again.")
            }
        }
    }

    private func replaceLive(with state: LiveState, expected: LiveState) throws {
        try runtime.ensureStopped()
        guard try readLiveAfterQuit(expected: expected.location) == expected else { throw loginChanged }
        if expected.location.mode == .unified {
            do {
                try store.write(state.keychain, to: .unified)
            } catch {
                let failure = error
                do {
                    guard try store.read(.unified, interaction: false) == expected.keychain else {
                        throw AntigravityError.recoveryRequired
                    }
                } catch {
                    throw AntigravityError.recoveryRequired
                }
                throw failure
            }
            return
        }
        // The file can bootstrap sign-in when the keyring is unavailable. Keep
        // both sources on the same login; a Keychain-only enrollment is unsafe.
        try writeFallback(state.fallback)
        do { try store.write(state.keychain, to: .live) }
        catch {
            let failure = error
            do {
                try runtime.ensureStopped()
                guard try readFallback() == state.fallback,
                      try store.read(.live, interaction: true) == expected.keychain else { throw AntigravityError.recoveryRequired }
                try writeFallback(expected.fallback)
            } catch { throw AntigravityError.recoveryRequired }
            throw failure
        }
    }

    private var loginChanged: AntigravityError {
        .message("Antigravity login changed during the operation. Close all shared clients and try again.")
    }

    private func loginLocation() throws -> LoginLocation {
        try rejectSymlinks(unifiedMarkerURL)
        // The session flag belongs to Antigravity. Never write OAuth data into it.
        let hasMarker: Bool
        do {
            let attrs = try fm.attributesOfItem(atPath: unifiedMarkerURL.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular else { throw loginChanged }
            hasMarker = true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            hasMarker = false
        }
        let unified = try hasMarker || runtime.prefersUnifiedLogin || store.hasUnifiedLogin()
        return LoginLocation(mode: unified ? .unified : .legacy, hasMarker: hasMarker)
    }

    private func readLiveAfterQuit(expected: LoginLocation) throws -> LiveState {
        guard try loginLocation() == expected else { throw loginChanged }
        let state = try readLive(at: expected, interaction: true)
        // The user may have spent time with a Keychain authorization prompt open.
        try runtime.ensureStopped()
        guard try loginLocation() == expected else { throw loginChanged }
        return state
    }

    private func readLive(at location: LoginLocation, interaction: Bool) throws -> LiveState {
        let keychain = try store.read(location.mode.liveItem, interaction: interaction)
        let fallback = location.mode == .legacy ? try readFallback() : nil
        return LiveState(location: location, keychain: keychain, fallback: fallback)
    }

    private func preserveDifferentFallback(_ state: LiveState, primary: AntigravityLogin?, in database: inout Database) throws {
        guard let data = state.fallback else { return }
        let fallback = try AntigravityLogin(data)
        // A dormant fallback is not evidence of a newer login. Preserve unknown
        // accounts, but never overwrite an existing account's saved grant with it.
        guard fallback.identity != primary?.identity,
              !database.accounts.contains(where: { $0.identity == fallback.identity }) else { return }
        _ = try capture(fallback, name: nil, in: &database)
    }

    private func readFallback() throws -> Data? {
        try rejectSymlinks(fallbackURL)
        guard fm.fileExists(atPath: fallbackURL.path) else { return nil }
        let attributes = try fm.attributesOfItem(atPath: fallbackURL.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue <= 1_048_576 else {
            throw AntigravityError.message("The Antigravity fallback login file is unsupported. Close Antigravity and restore its login file before switching accounts.")
        }
        return try Data(contentsOf: fallbackURL)
    }

    private func writeFallback(_ data: Data?) throws {
        try rejectSymlinks(fallbackURL)
        if let data {
            let directory = fallbackURL.deletingLastPathComponent()
            // Existing .gemini permissions belong to the client; do not change them.
            if !fm.fileExists(atPath: directory.path) {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            try MoaSecureFile.write(data, to: fallbackURL)
        } else if fm.fileExists(atPath: fallbackURL.path) {
            try fm.removeItem(at: fallbackURL)
        }
    }

    /// Saved credentials live only in Keychain; the local JSON contains labels and
    /// hashed identity metadata. Refreshes of an existing login remain saved
    /// even if writing an updated timestamp or label subsequently fails.
    private func capture(_ login: AntigravityLogin, name: String?, in database: inout Database) throws -> AntigravityAccount {
        let existing = database.accounts.first { $0.identity == login.identity }
        let account = AntigravityAccount(id: existing?.id ?? UUID(),
            name: name ?? existing?.name ?? (login.email.isEmpty ? MoaL10n.text("Antigravity Account") : login.email),
            identity: login.identity, email: login.email, updatedAt: Date(), loginMode: login.mode)
        try store.write(login.data, to: .saved(account.id))
        var updated = database
        if let index = updated.accounts.firstIndex(where: { $0.id == account.id }) { updated.accounts[index] = account }
        else { updated.accounts.append(account) }
        do { try save(updated) }
        catch {
            if existing == nil { try? store.write(nil, to: .saved(account.id)) }
            throw error
        }
        database = updated
        return account
    }

    func rename(id: UUID, name: String) throws {
        try operation {
            let name = try validatedName(name)
            var database = try load()
            guard let index = database.accounts.firstIndex(where: { $0.id == id }) else { throw missingAccount }
            database.accounts[index].name = name
            try save(database)
        }
    }

    func delete(id: UUID) throws {
        try operation {
            var database = try load()
            guard database.accounts.contains(where: { $0.id == id }) else { throw missingAccount }
            let previous = try store.read(.saved(id), interaction: true)
            try store.write(nil, to: .saved(id))
            database.accounts.removeAll { $0.id == id }
            do { try save(database) }
            catch {
                do { try store.write(previous, to: .saved(id)) }
                catch { throw AntigravityError.message("The saved Antigravity login could not be restored after a failed delete. Save that account again after unlocking Keychain.") }
                throw error
            }
        }
    }

    func open() throws { try runtime.launch() }
    func reopen() throws {
        try operation {
            try runtime.ensureNoOtherClients()
            try runtime.quit()
            try runtime.launch()
        }
    }

    private var missingAccount: AntigravityError { .message("The saved Antigravity login is missing or does not match its account. Sign in and save it again.") }
    private func validatedName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 200 else { throw AntigravityError.message("Enter an account name of 1 to 200 characters.") }
        return trimmed
    }

    private func operation<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            let directory = storageURL.deletingLastPathComponent()
            try rejectSymlinks(directory)
            try MoaSecureFile.ensurePrivateDirectory(directory)
            let path = directory.appendingPathComponent("operation.lock")
            let descriptor = Darwin.open(path.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw AntigravityError.message("Unable to lock the Antigravity account store. Check its local directory permissions.") }
            defer { Darwin.close(descriptor) }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw AntigravityError.message("Another Moa instance is updating Antigravity. Wait for it to finish and try again.") }
            defer { flock(descriptor, LOCK_UN) }
            return try body()
        }
    }

    private func rejectSymlinks(_ url: URL) throws {
        var path = url.standardizedFileURL
        let boundary = home.deletingLastPathComponent().path
        while path.path != "/" && path.path != boundary {
            if (try? fm.attributesOfItem(atPath: path.path)[.type]) as? FileAttributeType == .typeSymbolicLink {
                throw AntigravityError.message("Antigravity account metadata paths must not contain symbolic links.")
            }
            path.deleteLastPathComponent()
        }
    }

    private func load() throws -> Database {
        try rejectSymlinks(storageURL)
        guard fm.fileExists(atPath: storageURL.path) else { return Database() }
        guard let attributes = try? fm.attributesOfItem(atPath: storageURL.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue <= 5_242_880,
              let data = try? Data(contentsOf: storageURL),
              let database = try? JSONDecoder().decode(Database.self, from: data), database.version == 1,
              Set(database.accounts.map(\.id)).count == database.accounts.count,
              Set(database.accounts.map(\.identity)).count == database.accounts.count,
              database.accounts.allSatisfy({ $0.identity.count == 64 && $0.identity.allSatisfy(\.isHexDigit) && !$0.name.isEmpty }) else {
            throw AntigravityError.message("Antigravity account metadata is invalid. Restore the local metadata before changing accounts; Keychain logins have not been changed.")
        }
        return database
    }

    private func save(_ database: Database) throws {
        try rejectSymlinks(storageURL)
        try MoaSecureFile.write(JSONEncoder().encode(database), to: storageURL)
    }
}

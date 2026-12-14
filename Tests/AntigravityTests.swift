#if !MOA_TESTING
import Foundation
import Security
import XCTest
@testable import Moa

final class AntigravityTests: XCTestCase {
    func testLegacyKeychainInteractionIsDisabledAndRestoredAfterFailure() throws {
        var original: DarwinBoolean = false
        XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&original), errSecSuccess)
        defer { SecKeychainSetUserInteractionAllowed(original.boolValue) }
        XCTAssertEqual(SecKeychainSetUserInteractionAllowed(true), errSecSuccess)
        enum ProbeError: Error { case expected }
        XCTAssertThrowsError(try AntigravityKeychain.withInteraction(false) {
            var allowed: DarwinBoolean = true
            XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&allowed), errSecSuccess)
            XCTAssertFalse(allowed.boolValue, "The legacy keychain must be unable to show its own UI")
            throw ProbeError.expected
        })
        var restored: DarwinBoolean = false
        XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&restored), errSecSuccess)
        XCTAssertTrue(restored.boolValue)
        try AntigravityKeychain.withInteraction(false) {
            try AntigravityKeychain.withInteraction(true) {
                var allowed: DarwinBoolean = false
                XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&allowed), errSecSuccess)
                XCTAssertTrue(allowed.boolValue)
            }
            var allowed: DarwinBoolean = true
            XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&allowed), errSecSuccess)
            XCTAssertFalse(allowed.boolValue, "Nested operations must restore the enclosing policy")
        }
    }

    func testInteractiveKeychainOperationsWaitForPassiveReads() throws {
        let queued = DispatchSemaphore(value: 0)
        let completed = DispatchSemaphore(value: 0)
        try AntigravityKeychain.withInteraction(false) {
            DispatchQueue.global().async {
                queued.signal()
                defer { completed.signal() }
                do {
                    try AntigravityKeychain.withInteraction(true) {
                        var allowed: DarwinBoolean = false
                        XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&allowed), errSecSuccess)
                        XCTAssertTrue(allowed.boolValue)
                    }
                } catch { XCTFail("\(error)") }
            }
            XCTAssertEqual(queued.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(completed.wait(timeout: .now() + 0.1), .timedOut)
            var allowed: DarwinBoolean = true
            XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&allowed), errSecSuccess)
            XCTAssertFalse(allowed.boolValue)
        }
        XCTAssertEqual(completed.wait(timeout: .now() + 5), .success)
    }

    private final class Store: AntigravityCredentialStoring {
        var values: [AntigravityCredentialItem: Data] = [:]
        var reads: [(AntigravityCredentialItem, Bool)] = []
        var writes: [AntigravityCredentialItem] = []
        var onRead: ((AntigravityCredentialItem) throws -> Void)?
        var onWrite: ((AntigravityCredentialItem) throws -> Void)?
        func hasUnifiedLogin() throws -> Bool { values[.unified] != nil }
        func read(_ item: AntigravityCredentialItem, interaction: Bool) throws -> Data? {
            reads.append((item, interaction))
            try onRead?(item)
            return values[item]
        }
        func write(_ data: Data?, to item: AntigravityCredentialItem) throws {
            try onWrite?(item)
            writes.append(item)
            values[item] = data
        }
    }
    private final class Runtime: AntigravityAppManaging {
        var isRunning = true
        var prefersUnifiedLogin = false
        var otherClient = false
        var refuseQuit = false
        var straggler = false
        var invalidInstallation = false
        var events: [String] = []
        var onQuit: (() throws -> Void)?
        var onLaunch: (() throws -> Void)?
        func validateInstallation() throws {
            if invalidInstallation { throw AntigravityError.message("untrusted-installation") }
        }
        func ensureNoOtherClients() throws {
            if otherClient { throw AntigravityError.message("shared-client") }
        }
        func ensureStopped() throws {
            if isRunning || otherClient || straggler { throw AntigravityError.message("still-running") }
        }
        func quit() throws {
            events.append("quit")
            if refuseQuit { throw AntigravityError.message("refused-quit") }
            try onQuit?()
            isRunning = false
        }
        func launch() throws {
            events.append("launch")
            try onLaunch?()
            isRunning = true
        }
    }

    private func fixture(_ body: (URL, AntigravityController, Store, Runtime) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("moa-antigravity-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = Store()
        let runtime = Runtime()
        let controller = AntigravityController(environment: ["HOME": home.path], store: store, runtime: runtime)
        store.values[.live] = try credential("a")
        try body(home, controller, store, runtime)
    }

    private func credential(_ subject: String?, refresh: String = "synthetic-refresh", access: String = "synthetic-access", wrapper: Bool = true) throws -> Data {
        var token: [String: Any] = ["refresh_token": refresh, "access_token": access, "token_type": "Bearer", "expiry": "2026-01-01T00:00:00Z"]
        if let subject {
            let claims = try JSONSerialization.data(withJSONObject: ["iss": "https://accounts.google.com", "sub": subject, "email": "\(subject)@example.invalid"])
            let jwt = claims.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            token["id_token"] = "synthetic.\(jwt).signature"
        }
        let data = try JSONSerialization.data(withJSONObject: ["token": token, "future": ["retain": true]], options: [.sortedKeys])
        return wrapper ? Data(("go-keyring-base64:" + data.base64EncodedString()).utf8) : data
    }

    private func unifiedCredential(_ user: String, revision: String = "initial", wrapped: Bool = true) throws -> Data {
        let value: [String: Any] = [
            "token": ["access_token": "access-\(revision)", "refresh_token": "refresh-\(user)-\(revision)"],
            "unified": true, "auth_method": "oauth", "id_token_email": "\(user)@example.invalid",
            "writer_id": "synthetic-writer", "future_field": ["retain": true]
        ]
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return wrapped ? Data(("go-keyring-base64:" + data.base64EncodedString()).utf8) : data
    }

    private func createMarker(_ controller: AntigravityController) throws {
        try FileManager.default.createDirectory(at: controller.unifiedMarkerURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data().write(to: controller.unifiedMarkerURL)
    }

    func testUnifiedEnrollmentAndRoundTripKeepLegacySourcesAndMarkerIntact() throws {
        try fixture { home, controller, store, runtime in
            try createMarker(controller)
            let legacy = store.values[.live]
            let fallback = try credential("legacy", wrapper: false)
            try writeFallback(fallback, controller: controller)
            let first = try unifiedCredential("a")
            store.values[.unified] = first
            let a = try controller.saveCurrent(name: "A")
            XCTAssertEqual(a.mode, .unified)
            XCTAssertEqual(a.email, "a@example.invalid")
            XCTAssertEqual(store.values[.saved(a.id)], first)
            try controller.prepareNewLogin()
            XCTAssertNil(store.values[.unified])
            XCTAssertNil(try controller.overview().currentID)
            XCTAssertThrowsError(try controller.saveCurrent(name: "Signed out"))
            let second = try unifiedCredential("b", wrapped: false)
            store.values[.unified] = second
            let b = try controller.saveCurrent(name: "B")
            let reopened = AntigravityController(environment: ["HOME": home.path], store: store, runtime: runtime)
            let rotatedB = try unifiedCredential("b", revision: "rotated")
            store.values[.unified] = rotatedB
            for target in [a, b, a] {
                try reopened.apply(id: target.id)
                XCTAssertEqual(try reopened.overview().currentID, target.id)
                XCTAssertEqual(store.values[.unified], target.id == a.id ? first : rotatedB)
            }
            XCTAssertEqual(try reopened.accounts().count, 2)
            XCTAssertEqual(store.values[.live], legacy)
            XCTAssertFalse(store.reads.contains { $0.0 == .live })
            XCTAssertFalse(store.writes.contains(.live))
            XCTAssertEqual(try Data(contentsOf: controller.fallbackURL), fallback)
            XCTAssertTrue(try Data(contentsOf: controller.unifiedMarkerURL).isEmpty)
            let metadata = try String(contentsOf: controller.storageURL, encoding: .utf8)
            for field in ["access_token", "refresh_token", "synthetic-writer", "go-keyring-", "future_field"] {
                XCTAssertFalse(metadata.contains(field))
            }
        }
    }

    func testOldMetadataAndUnifiedSaveOfSameAccountStaySeparate() throws {
        try fixture { _, controller, store, runtime in
            let legacy = try controller.saveCurrent(name: "Old")
            let oldData = store.values[.saved(legacy.id)]
            var previous = legacy
            previous.loginMode = nil
            let oldAccount = try JSONSerialization.jsonObject(with: JSONEncoder().encode(previous))
            try JSONSerialization.data(withJSONObject: ["version": 1, "accounts": [oldAccount]]).write(to: controller.storageURL)
            store.values[.unified] = try credential("a")
            let current = try controller.saveCurrent(name: "New")
            XCTAssertNotEqual(legacy.id, current.id)
            XCTAssertEqual(store.values[.saved(legacy.id)], oldData)
            let overview = try controller.overview()
            XCTAssertEqual(overview.accounts.count, 2)
            XCTAssertEqual(overview.currentID, current.id)
            XCTAssertTrue(overview.requiresSignIn(previous))
            XCTAssertFalse(overview.requiresSignIn(current))
            runtime.events = []
            store.writes = []
            XCTAssertThrowsError(try controller.apply(id: legacy.id))
            XCTAssertTrue(runtime.events.isEmpty)
            XCTAssertTrue(store.writes.isEmpty)
            store.values[.unified] = nil
            XCTAssertThrowsError(try controller.apply(id: current.id))
            XCTAssertEqual(try controller.overview().currentID, legacy.id)
            XCTAssertTrue(runtime.events.isEmpty)
        }
    }

    func testNewAppWithoutMarkerOrUnifiedItemNeverResurrectsLegacyLogin() throws {
        try fixture { _, controller, store, runtime in
            let old = try controller.saveCurrent(name: "A")
            runtime.prefersUnifiedLogin = true
            store.reads = []
            store.writes = []
            let overview = try controller.overview()
            XCTAssertEqual(overview.mode, .unified)
            XCTAssertNil(overview.currentID)
            XCTAssertTrue(overview.requiresSignIn(old))
            XCTAssertThrowsError(try controller.apply(id: old.id))
            XCTAssertThrowsError(try controller.saveCurrent(name: "A"))
            XCTAssertFalse(store.reads.contains { $0.0 == .live })
            XCTAssertTrue(store.writes.isEmpty)
        }
    }

    func testUnifiedLoginRejectsUnexpectedLabelsAndFailedAccessWithoutLegacyFallback() throws {
        try fixture { _, controller, store, _ in
            try createMarker(controller)
            let raw = try credential("a", wrapper: false)
            var document = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            document["id_token_email"] = "b@example.invalid"
            store.values[.unified] = try JSONSerialization.data(withJSONObject: document)
            XCTAssertThrowsError(try controller.saveCurrent(name: "Mixed"))
            store.values[.unified] = try unifiedCredential("a")
            store.reads = []
            store.onRead = { item in
                if item == .unified { throw AntigravityError.keychain(errSecInteractionNotAllowed) }
            }
            let overview = try controller.overview()
            XCTAssertNil(overview.currentID)
            XCTAssertEqual(overview.mode, .unified)
            XCTAssertNotNil(overview.message)
            XCTAssertTrue(store.reads.allSatisfy { $0.0 == .unified && !$0.1 })
            XCTAssertThrowsError(try controller.prepareNewLogin())
            XCTAssertTrue(store.writes.isEmpty)
        }
    }

    func testUnifiedFailedLaunchPreservesRotatedTargetAndRestoresOriginal() throws {
        try fixture { _, controller, store, runtime in
            try createMarker(controller)
            store.values[.unified] = try unifiedCredential("a")
            let a = try controller.saveCurrent(name: "A")
            let b = try unifiedCredential("b")
            store.values[.unified] = b
            let updated = try unifiedCredential("a", revision: "during-launch")
            runtime.onLaunch = {
                runtime.onLaunch = nil
                store.values[.unified] = updated
                throw AntigravityError.message("launch-failed")
            }
            XCTAssertThrowsError(try controller.apply(id: a.id))
            XCTAssertEqual(store.values[.unified], b)
            XCTAssertEqual(store.values[.saved(a.id)], updated)
            XCTAssertTrue(runtime.isRunning)
            runtime.onLaunch = {
                runtime.onLaunch = nil
                throw AntigravityError.message("launch-failed")
            }
            XCTAssertThrowsError(try controller.prepareNewLogin())
            XCTAssertEqual(store.values[.unified], b)
            XCTAssertFalse(FileManager.default.fileExists(atPath: controller.fallbackURL.path))
        }
    }

    func testUnifiedRejectsRacingChangesBeforeWriteAndAfterLaunch() throws {
        try fixture { _, controller, store, runtime in
            try createMarker(controller)
            store.values[.unified] = try unifiedCredential("a")
            let a = try controller.saveCurrent(name: "A")
            let b = try unifiedCredential("b")
            let external = try unifiedCredential("external")
            store.values[.unified] = b
            var reads = 0
            store.onRead = { item in
                guard item == .unified else { return }
                reads += 1
                if reads == 2 { store.values[item] = external }
            }
            XCTAssertThrowsError(try controller.apply(id: a.id))
            XCTAssertEqual(store.values[.unified], external)
            store.onRead = nil
            store.values[.unified] = b
            runtime.onLaunch = { store.values[.unified] = external }
            XCTAssertThrowsError(try controller.apply(id: a.id))
            XCTAssertEqual(store.values[.unified], external)
            XCTAssertNil(try controller.overview().currentID)
        }
    }

    func testUnifiedMarkerSymlinkAndModeChangeDuringQuitBlockWrites() throws {
        try fixture { home, controller, store, runtime in
            let legacy = try controller.saveCurrent(name: "Old")
            store.writes = []
            runtime.onQuit = { try self.createMarker(controller) }
            XCTAssertThrowsError(try controller.apply(id: legacy.id))
            XCTAssertTrue(store.writes.isEmpty)
            runtime.onQuit = nil
            try FileManager.default.removeItem(at: controller.unifiedMarkerURL)
            let outside = home.appendingPathComponent("outside")
            try Data("outside".utf8).write(to: outside)
            try FileManager.default.createSymbolicLink(at: controller.unifiedMarkerURL, withDestinationURL: outside)
            XCTAssertThrowsError(try controller.prepareNewLogin())
            XCTAssertTrue(store.writes.isEmpty)
            XCTAssertEqual(try Data(contentsOf: outside), Data("outside".utf8))
        }
    }

    func testUnifiedKeychainWriteDeniedStopsSwitchAndKeepsOutgoingLogin() throws {
        try fixture { _, controller, store, runtime in
            runtime.prefersUnifiedLogin = true
            store.values[.unified] = try unifiedCredential("a")
            let a = try controller.saveCurrent(name: "A")
            let outgoing = try unifiedCredential("b")
            store.values[.unified] = outgoing
            store.onWrite = { item in
                if item == .unified { throw AntigravityError.keychain(errSecUserCanceled) }
            }
            XCTAssertThrowsError(try controller.apply(id: a.id)) { error in
                guard case AntigravityError.keychain(errSecUserCanceled) = error else {
                    return XCTFail("Expected the original Keychain cancellation")
                }
            }
            XCTAssertTrue(runtime.isRunning)
            XCTAssertEqual(store.values[.unified], outgoing)
            XCTAssertFalse(FileManager.default.fileExists(atPath: controller.fallbackURL.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: controller.unifiedMarkerURL.path))
        }
    }

    func testKeychainOnlyUnifiedEntryCannotBeClearedIntoLegacyMode() throws {
        try fixture { _, controller, store, runtime in
            let incoming = try unifiedCredential("a")
            store.values[.unified] = incoming
            XCTAssertEqual(try controller.overview().mode, .unified)
            XCTAssertThrowsError(try controller.prepareNewLogin())
            XCTAssertTrue(runtime.events.isEmpty)
            XCTAssertEqual(store.values[.unified], incoming)
            XCTAssertTrue(store.writes.isEmpty)
        }
    }

    func testUntrustedInstallationStopsSaveSwitchAndEnrollmentBeforeQuitOrWrites() throws {
        for action in 0..<3 {
            try fixture { _, controller, store, runtime in
                let saved = try controller.saveCurrent(name: "A")
                let before = store.values
                store.writes.removeAll()
                runtime.events.removeAll()
                runtime.invalidInstallation = true
                XCTAssertThrowsError(try {
                    switch action {
                    case 0: _ = try controller.saveCurrent(name: "Again")
                    case 1: _ = try controller.apply(id: saved.id)
                    default: try controller.prepareNewLogin()
                    }
                }())
                XCTAssertEqual(store.values, before)
                XCTAssertTrue(store.writes.isEmpty)
                XCTAssertTrue(runtime.events.isEmpty)
            }
        }
    }

    func testInstallationRejectsLookalikeBundleEvenWithAnAdHocSignature() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("moa-signature-\(UUID().uuidString)")
        let app = root.appendingPathComponent("Antigravity.app")
        let binary = app.appendingPathComponent("Contents/MacOS/Antigravity")
        let backend = app.appendingPathComponent("Contents/Resources/bin/language_server")
        defer { try? FileManager.default.removeItem(at: root) }
        for file in [binary, backend] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: file)
        }
        let plist: [String: Any] = ["CFBundleIdentifier": "com.google.antigravity",
            "CFBundleExecutable": "Antigravity", "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "2.28.0"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        // Matching names/version and a real Apple-signed binary are insufficient.
        XCTAssertThrowsError(try AntigravityInstallation.validate(app))
        let signer = Process()
        signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signer.arguments = ["--force", "--deep", "--sign", "-", app.path]
        signer.standardOutput = FileHandle.nullDevice
        signer.standardError = FileHandle.nullDevice
        try signer.run()
        signer.waitUntilExit()
        XCTAssertEqual(signer.terminationStatus, 0)
        XCTAssertThrowsError(try AntigravityInstallation.validate(app))
    }

    func testEnvelopePreservesUnknownFieldsAndStableGoogleIdentity() throws {
        let raw = try credential("a")
        let login = try AntigravityLogin(raw)
        XCTAssertEqual(login.data, raw)
        XCTAssertEqual(login.email, "a@example.invalid")
        XCTAssertEqual(login.identity, try AntigravityLogin(credential("a", refresh: "rotated", access: "new")).identity)
        XCTAssertNotEqual(login.identity, try AntigravityLogin(credential("b")).identity)
        let plain = try credential("a", wrapper: false)
        let hex = Data(("go-keyring-encoded:" + plain.map { String(format: "%02x", $0) }.joined()).utf8)
        XCTAssertEqual(try AntigravityLogin(hex).identity, login.identity)
        XCTAssertEqual(try AntigravityLogin(hex).data, hex)
    }

    func testOpaqueAccessTokensUseGrantIdentityInsteadOfWholeBlob() throws {
        let first = try AntigravityLogin(credential(nil, access: "one"))
        XCTAssertEqual(first.identity, try AntigravityLogin(credential(nil, access: "two")).identity)
        XCTAssertNotEqual(first.identity, try AntigravityLogin(credential(nil, refresh: "another-grant")).identity)
        XCTAssertEqual(first.email, "")
    }

    func testFileEmailClaimKeepsIdentityStableWhenRefreshesRotate() throws {
        func file(_ refresh: String) throws -> Data {
            let token: [String: Any] = ["refresh_token": refresh, "access_token": "access", "token_type": "Bearer", "expiry": "2026-01-01T00:00:00Z"]
            return try JSONSerialization.data(withJSONObject: ["token": token, "id_token_email": "Stable@Example.invalid"])
        }
        XCTAssertEqual(try AntigravityLogin(file("one")).identity, try AntigravityLogin(file("two")).identity)
        XCTAssertEqual(try AntigravityLogin(file("one")).email, "stable@example.invalid")
    }

    func testUnsupportedCredentialsFailWithoutDisclosingTokens() throws {
        for data in [Data(), Data("synthetic-secret-never-in-error".utf8), Data("go-keyring-base64:invalid".utf8), Data("go-keyring-encoded:XX".utf8), Data(#"{"token":{"refresh_token":"synthetic-secret-never-in-error"}}"#.utf8)] {
            XCTAssertThrowsError(try AntigravityLogin(data)) { error in
                XCTAssertFalse(error.localizedDescription.contains("synthetic-secret"))
            }
        }
    }

    func testSaveCapturesAfterQuitAndKeepsOnlyMetadataOnDisk() throws {
        try fixture { _, controller, store, runtime in
            let latest = try credential("a", refresh: "latest-refresh")
            runtime.onQuit = { store.values[.live] = latest }
            let saved = try controller.saveCurrent(name: " A ")
            XCTAssertEqual(saved.name, "A")
            XCTAssertEqual(store.values[.saved(saved.id)], latest)
            XCTAssertEqual(runtime.events, ["quit", "launch"])
            let metadata = try Data(contentsOf: controller.storageURL)
            XCTAssertNil(metadata.range(of: Data("latest-refresh".utf8)))
            XCTAssertNil(metadata.range(of: latest))
            XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: controller.storageURL.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: controller.storageURL.deletingLastPathComponent().path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
            runtime.onQuit = nil
            let again = try controller.saveCurrent(name: "Renamed")
            XCTAssertEqual(again.id, saved.id)
            XCTAssertEqual(try controller.accounts().count, 1)
        }
    }

    func testEnrollmentAndAToBToAPreserveExactCredentials() throws {
        try fixture { _, controller, store, _ in
            let a = try controller.saveCurrent(name: "A")
            try controller.prepareNewLogin()
            XCTAssertNil(store.values[.live])
            let bBytes = try credential("b", refresh: "refresh-b")
            store.values[.live] = bBytes
            let b = try controller.saveCurrent(name: "B")
            _ = try controller.apply(id: a.id)
            XCTAssertEqual(try controller.overview().currentID, a.id)
            _ = try controller.apply(id: b.id)
            XCTAssertEqual(store.values[.live], bBytes)
            XCTAssertEqual(try controller.accounts().count, 2)
            let latest = try credential("b", refresh: "b-rotated")
            store.values[.live] = latest
            _ = try controller.apply(id: b.id)
            XCTAssertEqual(store.values[.live], latest, "Selecting the current account must not restore its older token")
            XCTAssertEqual(store.values[.saved(b.id)], latest)
        }
    }

    func testUnknownOutgoingAccountIsSavedBeforeSwitch() throws {
        try fixture { _, controller, store, _ in
            let a = try controller.saveCurrent(name: "A")
            let outgoing = try credential("external", refresh: "external-refresh")
            store.values[.live] = outgoing
            _ = try controller.apply(id: a.id)
            let accounts = try controller.accounts()
            let external = try XCTUnwrap(accounts.first { $0.id != a.id })
            XCTAssertEqual(store.values[.saved(external.id)], outgoing)
        }
    }

    func testLaunchFailureRestoresPreviousLoginAndPreservesRefreshedTarget() throws {
        try fixture { _, controller, store, runtime in
            let a = try controller.saveCurrent(name: "A")
            store.values[.live] = try credential("b")
            let b = try controller.saveCurrent(name: "B")
            _ = try controller.apply(id: a.id)
            let original = store.values[.live]
            let refreshed = try credential("b", refresh: "b-refreshed-during-launch")
            runtime.onLaunch = {
                runtime.onLaunch = nil
                runtime.isRunning = true
                store.values[.live] = refreshed
                throw AntigravityError.message("launch-failed")
            }
            XCTAssertThrowsError(try controller.apply(id: b.id))
            XCTAssertEqual(store.values[.live], original)
            XCTAssertEqual(store.values[.saved(b.id)], refreshed)
            runtime.onLaunch = {
                runtime.onLaunch = nil
                throw AntigravityError.message("launch-failed")
            }
            XCTAssertThrowsError(try controller.prepareNewLogin())
            XCTAssertEqual(store.values[.live], original)
        }
    }

    func testRollbackFailureKeepsClientClosedAndReportsRecovery() throws {
        try fixture { _, controller, store, runtime in
            let a = try controller.saveCurrent(name: "A")
            store.values[.live] = try credential("b")
            runtime.onLaunch = {
                runtime.onLaunch = nil
                store.onWrite = { if $0 == .live { throw AntigravityError.keychain(errSecAuthFailed) } }
                throw AntigravityError.message("launch-failed")
            }
            XCTAssertThrowsError(try controller.apply(id: a.id)) { error in
                XCTAssertTrue(error.localizedDescription.contains("previous login"))
            }
            XCTAssertFalse(runtime.isRunning)
            XCTAssertNotNil(store.values[.saved(a.id)])
        }
    }

    func testSameAccountLaunchFailureAndRetryKeepRefreshedCredentials() throws {
        for fileOnly in [false, true] {
            try fixture { _, controller, store, runtime in
                let original = try credential("a", refresh: "original", wrapper: !fileOnly)
                let refreshed = try credential("a", refresh: "refreshed", wrapper: !fileOnly)
                store.values[.live] = fileOnly ? nil : original
                if fileOnly { try writeFallback(original, controller: controller) }
                let a = try controller.saveCurrent(name: "A")
                runtime.onLaunch = {
                    runtime.onLaunch = nil
                    store.values[.live] = refreshed
                    throw AntigravityError.message("launch-failed")
                }
                XCTAssertThrowsError(try controller.apply(id: a.id))
                XCTAssertTrue(runtime.isRunning)
                XCTAssertEqual(store.values[.live], refreshed)
                XCTAssertEqual(try Data(contentsOf: controller.fallbackURL), try AntigravityLogin(refreshed).fileData)
                XCTAssertEqual(store.values[.saved(a.id)], refreshed)
                _ = try controller.apply(id: a.id)
                XCTAssertEqual(store.values[.live], refreshed)
                XCTAssertEqual(store.values[.saved(a.id)], refreshed, "Retry must not replace the refreshed snapshot with the rolled-back token")
            }
        }
    }

    func testStaleFallbackCannotOverwriteSavedLoginDuringSaveSwitchOrEnrollment() throws {
        for action in ["save", "switch", "enroll"] {
            try fixture { _, controller, store, _ in
                let freshB = try credential("b", refresh: "fresh-b")
                store.values[.live] = freshB
                let b = try controller.saveCurrent(name: "B")
                let metadata = try XCTUnwrap(controller.accounts().first { $0.id == b.id })
                store.values[.live] = try credential("a")
                let a = try controller.saveCurrent(name: "A")
                try writeFallback(credential("b", refresh: "stale-b", wrapper: false), controller: controller)
                switch action {
                case "save": _ = try controller.saveCurrent(name: "A")
                case "switch": _ = try controller.apply(id: a.id)
                default: try controller.prepareNewLogin()
                }
                XCTAssertEqual(store.values[.saved(b.id)], freshB, action)
                XCTAssertEqual(try controller.accounts().first { $0.id == b.id }?.updatedAt, metadata.updatedAt, action)
                _ = try controller.apply(id: b.id)
                XCTAssertEqual(store.values[.live], freshB, action)
            }
        }
    }

    func testRefusedQuitSharedClientsAndStragglersPreventCredentialWrites() throws {
        try fixture { _, controller, store, runtime in
            let a = try controller.saveCurrent(name: "A")
            let before = store.values
            store.writes = []
            runtime.refuseQuit = true
            XCTAssertThrowsError(try controller.prepareNewLogin())
            runtime.refuseQuit = false
            runtime.otherClient = true
            runtime.events = []
            XCTAssertThrowsError(try controller.apply(id: a.id))
            XCTAssertTrue(runtime.events.isEmpty)
            runtime.otherClient = false
            runtime.straggler = true
            XCTAssertThrowsError(try controller.prepareNewLogin())
            XCTAssertTrue(store.writes.isEmpty)
            XCTAssertEqual(store.values, before)
        }
    }

    func testConcurrentCredentialChangeIsNotOverwritten() throws {
        try fixture { _, controller, store, _ in
            let a = try controller.saveCurrent(name: "A")
            store.values[.live] = try credential("b")
            let external = try credential("c")
            var reads = 0
            store.onRead = { item in
                if item == .live {
                    reads += 1
                    if reads == 2 { store.values[.live] = external }
                }
            }
            XCTAssertThrowsError(try controller.apply(id: a.id))
            XCTAssertEqual(store.values[.live], external)
        }
    }

    func testPassiveReadsNeverAllowPromptsAndKeychainCancellationLeavesLogin() throws {
        try fixture { _, controller, store, runtime in
            _ = try controller.saveCurrent(name: "A")
            store.reads = []
            store.onRead = { _ in throw AntigravityError.keychain(errSecInteractionNotAllowed) }
            let overview = try controller.overview()
            XCTAssertEqual(overview.accounts.count, 1)
            XCTAssertNil(overview.currentID)
            XCTAssertNotNil(overview.message)
            XCTAssertTrue(store.reads.allSatisfy { !$0.1 })
            store.writes = []
            XCTAssertThrowsError(try controller.prepareNewLogin())
            XCTAssertTrue(store.writes.isEmpty)
            XCTAssertTrue(runtime.isRunning)
        }
    }

    func testRenameAndForgetOnlyChangeSavedCopy() throws {
        try fixture { _, controller, store, _ in
            let a = try controller.saveCurrent(name: "A")
            let live = store.values[.live]
            try controller.rename(id: a.id, name: "New name")
            XCTAssertEqual(try controller.accounts().first?.name, "New name")
            try controller.delete(id: a.id)
            XCTAssertTrue(try controller.accounts().isEmpty)
            XCTAssertNil(store.values[.saved(a.id)])
            XCTAssertEqual(store.values[.live], live)
        }
    }

    func testCorruptMetadataAndMismatchedSavedLoginFailBeforeQuit() throws {
        try fixture { _, controller, store, runtime in
            let a = try controller.saveCurrent(name: "A")
            store.values[.saved(a.id)] = try credential("someone-else")
            runtime.events = []
            XCTAssertThrowsError(try controller.apply(id: a.id))
            XCTAssertTrue(runtime.events.isEmpty)
            try Data("corrupt-metadata".utf8).write(to: controller.storageURL)
            XCTAssertThrowsError(try controller.prepareNewLogin())
            XCTAssertTrue(runtime.events.isEmpty)
        }
    }

    func testMetadataSymlinksAndOtherMoaInstanceAreRejected() throws {
        try fixture { home, controller, store, runtime in
            let a = try controller.saveCurrent(name: "A")
            let other = AntigravityController(environment: ["HOME": home.path], store: store, runtime: runtime)
            runtime.onQuit = { XCTAssertThrowsError(try other.delete(id: a.id)) }
            _ = try controller.saveCurrent(name: "A")
            runtime.onQuit = nil
            let outside = home.appendingPathComponent("untouched")
            try Data("untouched".utf8).write(to: outside)
            try FileManager.default.removeItem(at: controller.storageURL)
            try FileManager.default.createSymbolicLink(at: controller.storageURL, withDestinationURL: outside)
            XCTAssertThrowsError(try controller.prepareNewLogin())
            XCTAssertEqual(try String(contentsOf: outside), "untouched")
        }
    }

    func testProcessClassificationIncludesCliAndExtensionBackends() {
        for path in ["/Users/test/.local/bin/agy", "/opt/homebrew/bin/antigravity", "/Applications/Antigravity IDE.app/Contents/MacOS/Electron", "/Users/test/.vscode/extensions/google.antigravity/bin/language_server_macos_arm", "/Users/test/.gemini/bin/language_server"] {
            XCTAssertTrue(AntigravityAppManager.isSharedClient(executable: path), path)
        }
        for path in ["/Applications/Codex.app/Contents/MacOS/Codex", "/usr/bin/security", "/usr/local/bin/gemini", "/Applications/Other.app/Contents/Resources/language_server"] {
            XCTAssertFalse(AntigravityAppManager.isSharedClient(executable: path), path)
        }
    }

    func testRunningProcessesCanStillBeClassifiedAfterExecutableIsRemoved() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("moa-process-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? files.removeItem(at: root) }

        for (relativePath, sharesLogin) in [
            ("Other.app/Contents/PlugIns/ServiceExtension.appex/Contents/MacOS/ServiceExtension", false),
            ("bin/agy", true),
            ("Antigravity IDE.app/Contents/MacOS/Electron", true),
            (".vscode/extensions/google.antigravity/bin/language_server_macos_arm", true)
        ] {
            let executable = root.appendingPathComponent(relativePath)
            try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: executable)
            let process = Process()
            process.executableURL = executable
            process.arguments = ["30"]
            try process.run()
            defer {
                if process.isRunning { process.terminate() }
                process.waitUntilExit()
            }

            try files.removeItem(at: executable)
            XCTAssertTrue(process.isRunning, relativePath)
            let path = try XCTUnwrap(AntigravityAppManager.executablePath(pid: process.processIdentifier))
            XCTAssertEqual(path, executable.path)
            XCTAssertEqual(AntigravityAppManager.isSharedClient(executable: path), sharesLogin, relativePath)
        }
    }

    func testMetadataFailurePreventsLiveSwitchAndDeleteRestoresSavedSecret() throws {
        try fixture { _, controller, store, _ in
            let a = try controller.saveCurrent(name: "A")
            let oldMetadata = try Data(contentsOf: controller.storageURL)
            let oldSecret = store.values[.saved(a.id)]
            store.values[.live] = try credential("b")
            let live = store.values[.live]
            store.onWrite = { item in
                if case .saved = item {
                    try FileManager.default.removeItem(at: controller.storageURL)
                    try FileManager.default.createDirectory(at: controller.storageURL, withIntermediateDirectories: false)
                    store.onWrite = nil
                }
            }
            XCTAssertThrowsError(try controller.apply(id: a.id))
            XCTAssertEqual(store.values[.live], live)
            try FileManager.default.removeItem(at: controller.storageURL)
            try oldMetadata.write(to: controller.storageURL)
            store.onWrite = { item in
                if item == .saved(a.id) {
                    try FileManager.default.removeItem(at: controller.storageURL)
                    try FileManager.default.createDirectory(at: controller.storageURL, withIntermediateDirectories: false)
                    store.onWrite = nil
                }
            }
            XCTAssertThrowsError(try controller.delete(id: a.id))
            XCTAssertEqual(store.values[.saved(a.id)], oldSecret)
            XCTAssertEqual(store.values[.live], live)
        }
    }

    func testMetadataStaysOutsideDataPackagesDiagnosticsAndICloudMoves() throws {
        try fixture { home, controller, store, runtime in
            _ = try controller.saveCurrent(name: "private-antigravity-name")
            let environment = ["HOME": home.path]
            let packages = MoaDataPackageController(environment: environment)
            let root = MoaDataRoot.localURL(environment: environment)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: root.appendingPathComponent("profiles.json"))
            let archive = home.appendingPathComponent("data.zip")
            let diagnostics = home.appendingPathComponent("diagnostics.zip")
            _ = try packages.exportDataPackage(to: archive)
            _ = try packages.exportDiagnosticPackage(to: diagnostics)
            for (index, zip) in [archive, diagnostics].enumerated() {
                let destination = home.appendingPathComponent("extracted-\(index)")
                XCTAssertEqual(MoaProcessRunner.run("/usr/bin/ditto", ["-x", "-k", zip.path, destination.path]), 0)
                for case let file as URL in FileManager.default.enumerator(at: destination, includingPropertiesForKeys: nil)! {
                    if !file.hasDirectoryPath, let data = try? Data(contentsOf: file) {
                        XCTAssertFalse(file.path.contains("antigravity-accounts"))
                        XCTAssertNil(data.range(of: Data("private-antigravity-name".utf8)))
                    }
                }
            }
            try FileManager.default.createDirectory(at: MoaDataRoot.iCloudDriveRoot(environment: environment), withIntermediateDirectories: true)
            _ = try packages.enableICloudStorage()
            let after = AntigravityController(environment: environment, store: store, runtime: runtime)
            XCTAssertEqual(after.storageURL, controller.storageURL)
            XCTAssertEqual(try after.accounts().count, 1)
            _ = try packages.disableICloudStorage()
        }
    }

    private func writeFallback(_ data: Data, controller: AntigravityController) throws {
        try FileManager.default.createDirectory(at: controller.fallbackURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: controller.fallbackURL)
    }

    func testFileOnlyLoginIsSavedAndEnrollmentClearsBothSources() throws {
        try fixture { _, controller, store, _ in
            store.values[.live] = nil
            let file = try credential("file-account", wrapper: false)
            try writeFallback(file, controller: controller)
            let account = try controller.saveCurrent(name: "File account")
            XCTAssertEqual(store.values[.saved(account.id)], file)
            XCTAssertNil(store.values[.live], "Saving must not rewrite the live credential")
            try controller.prepareNewLogin()
            XCTAssertNil(store.values[.live])
            XCTAssertFalse(FileManager.default.fileExists(atPath: controller.fallbackURL.path))
            _ = try controller.apply(id: account.id)
            XCTAssertEqual(store.values[.live], file)
            XCTAssertEqual(try Data(contentsOf: controller.fallbackURL), file)
        }
    }

    func testDifferentFallbackIsPreservedAndBothSourcesRollBackExactly() throws {
        try fixture { _, controller, store, runtime in
            let oldFile = try credential("historical", wrapper: false)
            try writeFallback(oldFile, controller: controller)
            let a = try controller.saveCurrent(name: "A")
            let historical = try XCTUnwrap(controller.accounts().first { $0.id != a.id })
            XCTAssertEqual(store.values[.saved(historical.id)], oldFile)
            let oldKeychain = store.values[.live]
            runtime.onLaunch = {
                runtime.onLaunch = nil
                throw AntigravityError.message("launch-failed")
            }
            XCTAssertThrowsError(try controller.apply(id: historical.id))
            XCTAssertEqual(store.values[.live], oldKeychain)
            XCTAssertEqual(try Data(contentsOf: controller.fallbackURL), oldFile)
            _ = try controller.apply(id: historical.id)
            XCTAssertEqual(try AntigravityLogin(Data(contentsOf: controller.fallbackURL)).identity, historical.identity)
        }
    }

    func testFailedKeychainWriteRestoresFallbackBeforeReopening() throws {
        try fixture { _, controller, store, runtime in
            let a = try controller.saveCurrent(name: "A")
            store.values[.live] = try credential("b")
            let file = try credential("b", wrapper: false)
            try writeFallback(file, controller: controller)
            let keychain = store.values[.live]
            store.onWrite = { item in
                if item == .live {
                    store.onWrite = nil
                    throw AntigravityError.keychain(errSecUserCanceled)
                }
            }
            XCTAssertThrowsError(try controller.apply(id: a.id))
            XCTAssertEqual(store.values[.live], keychain)
            XCTAssertEqual(try Data(contentsOf: controller.fallbackURL), file)
            XCTAssertTrue(runtime.isRunning)
        }
    }

    func testFallbackSymlinksAndConcurrentChangesPreventReplacement() throws {
        try fixture { home, controller, store, _ in
            let a = try controller.saveCurrent(name: "A")
            let file = try credential("b", wrapper: false)
            let external = try credential("c", wrapper: false)
            try writeFallback(file, controller: controller)
            var reads = 0
            store.onRead = { item in
                if item == .live {
                    reads += 1
                    if reads == 2 { try external.write(to: controller.fallbackURL) }
                }
            }
            XCTAssertThrowsError(try controller.apply(id: a.id))
            XCTAssertEqual(try Data(contentsOf: controller.fallbackURL), external)
            store.onRead = nil
            let outside = home.appendingPathComponent("unmodified-token")
            try file.write(to: outside)
            try FileManager.default.removeItem(at: controller.fallbackURL)
            try FileManager.default.createSymbolicLink(at: controller.fallbackURL, withDestinationURL: outside)
            XCTAssertThrowsError(try controller.prepareNewLogin())
            XCTAssertEqual(try Data(contentsOf: outside), file)
        }
    }
}
#endif

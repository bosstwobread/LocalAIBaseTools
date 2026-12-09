import Foundation
import XCTest
import Darwin
@testable import MacHelper

final class BrowserSupportInstallerTests: XCTestCase {
    private let helper = "Library/Application Support/LocalAIBaseTools/MacHelper"
    private let chrome = "Library/Application Support/Google/Chrome/NativeMessagingHosts"
    private let edge = "Library/Application Support/Microsoft Edge/NativeMessagingHosts"
    private let customID = String(repeating: "a", count: 32)
    private let legacyID = String(repeating: "b", count: 32)

    private func fixture() throws -> (URL, URL, BrowserSupportInstaller) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("BrowserSupportInstallerTests-" + UUID().uuidString)
        let app = home.appendingPathComponent("Applications/LocalAIBaseTools/MacHelper.app")
        try write(Data("embedded helper fixture".utf8), to: app.appendingPathComponent("Contents/MacOS/mac-helper-host"), mode: 0o700)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return (home, app, BrowserSupportInstaller(homeDirectory: home))
    }

    private func write(_ data: Data, to url: URL, mode: Int = 0o600) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private func json(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }
    private func permissions(_ url: URL) throws -> Int { (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1 }
    private func manifest(_ url: URL) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]) }

    func testChromeStoreInstallationRequestAndSharedOwnership() throws {
        let (home, _, _) = try fixture()
        let installer = ManagedCompanionInstaller(homeDirectory: home)
        let item = SourceBrowserCompanion(browser: .chrome, identifier: customID,
                                          storeURL: "https://chromewebstore.google.com/detail/" + customID)
        let record = home.appendingPathComponent("Library/Application Support/Google/Chrome/External Extensions/" + customID + ".json")
        XCTAssertThrowsError(try installer.requestChromeStoreInstall(.init(browser: .chrome, identifier: customID), for: "org.example.first"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
        XCTAssertEqual(try installer.requestChromeStoreInstall(item, for: "org.example.first"), .registered)
        try installer.requestChromeStoreInstall(item, for: "org.example.first")
        try installer.requestChromeStoreInstall(item, for: "org.example.second")
        XCTAssertEqual(try manifest(record) as? [String: String], ["external_update_url": "https://clients2.google.com/service/update2/crx"])
        _ = try installer.remove(toolID: "org.example.first", companions: [item], preserving: [item])
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.path))
        // Recover the original ID from the claim even after a local source edit.
        _ = try installer.remove(toolID: "org.example.second", companions: [], preserving: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
    }

    func testExplicitReinstallOpensSameReviewedListingEvenWhenChromeAcceptsRegistration() throws {
        let (home, _, _) = try fixture()
        let installer = ManagedCompanionInstaller(homeDirectory: home)
        let tool = "org.example.tool"
        let listing = try XCTUnwrap(URL(string: "https://chromewebstore.google.com/detail/test-tool/" + customID))
        let item = SourceBrowserCompanion(browser: .chrome, identifier: customID, storeURL: listing.absoluteString)
        let record = home.appendingPathComponent("Library/Application Support/Google/Chrome/External Extensions/" + customID + ".json")
        XCTAssertEqual(try installer.chromeStoreListingForInstall(item, for: tool), listing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.path))
        try installer.remove(toolID: tool, companions: [item], preserving: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
        XCTAssertEqual(try installer.chromeStoreListingForInstall(item, for: tool), listing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.path))
    }

    func testChromeRequestFallsBackToReviewedListingWhenExternalDirectoryIsDenied() throws {
        let (home, _, _) = try fixture()
        let installer = ManagedCompanionInstaller(homeDirectory: home)
        let tool = "org.example.tool"
        let listing = try XCTUnwrap(URL(string: "https://chromewebstore.google.com/detail/test-tool/" + customID))
        let item = SourceBrowserCompanion(browser: .chrome, identifier: customID, storeURL: listing.absoluteString)
        let chrome = home.appendingPathComponent("Library/Application Support/Google/Chrome")
        try FileManager.default.createDirectory(at: chrome, withIntermediateDirectories: true)
        // The reported App Protection denial occurs at mkdir(External Extensions).
        // Exercise the equivalent POSIX access denial without using a real profile.
        XCTAssertEqual(chmod(chrome.path, 0o500), 0)
        defer { chmod(chrome.path, 0o700) }
        XCTAssertEqual(try installer.requestChromeStoreInstall(item, for: tool), .openListing(listing))
        XCTAssertEqual(try installer.chromeStoreListingForInstall(item, for: tool), listing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chrome.appendingPathComponent("External Extensions").path))

        XCTAssertEqual(chmod(chrome.path, 0o700), 0)
        let external = chrome.appendingPathComponent("External Extensions")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(external.path, 0), 0)
        defer { chmod(external.path, 0o700) }
        XCTAssertEqual(try installer.requestChromeStoreInstall(item, for: tool), .openListing(listing))
        // The private claim recovers the ID after a source edit. No external file
        // was created, so removal needs no access to the protected directory.
        let removed = try installer.remove(toolID: tool, companions: [], preserving: [])
        XCTAssertEqual(removed.map(\.identifier), [customID])
        XCTAssertThrowsError(try installer.requestChromeStoreInstall(
            .init(browser: .chrome, identifier: customID, storeURL: "https://example.org/detail/" + customID),
            for: tool))
    }

    func testChromeRequestPropagatesPrivateStorageDenial() throws {
        let (home, _, _) = try fixture()
        let installer = ManagedCompanionInstaller(homeDirectory: home)
        let item = SourceBrowserCompanion(browser: .chrome, identifier: customID,
                                          storeURL: "https://chromewebstore.google.com/detail/" + customID)
        let privateParent = home.appendingPathComponent("Library/Application Support/LocalAIBaseTools")
        try FileManager.default.createDirectory(at: privateParent, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(privateParent.path, 0o500), 0)
        defer { chmod(privateParent.path, 0o700) }
        XCTAssertThrowsError(try installer.requestChromeStoreInstall(item, for: "org.example.tool")) { error in
            guard case BrowserSupportError.accessDenied = error else { return XCTFail("Expected a private storage error: \(error)") }
        }
    }

    func testChromeStoreRequestPreservesForeignAndReplacedFiles() throws {
        let (home, _, _) = try fixture()
        let installer = ManagedCompanionInstaller(homeDirectory: home)
        let item = SourceBrowserCompanion(browser: .chrome, identifier: customID,
                                          storeURL: "https://chromewebstore.google.com/detail/" + customID)
        let record = home.appendingPathComponent("Library/Application Support/Google/Chrome/External Extensions/" + customID + ".json")
        let foreign = Data(#"{"external_update_url":"https://example.org/other"}"#.utf8)
        try write(foreign, to: record)
        XCTAssertThrowsError(try installer.requestChromeStoreInstall(item, for: "org.example.tool"))
        _ = try installer.remove(toolID: "org.example.tool", companions: [item], preserving: [])
        XCTAssertEqual(try Data(contentsOf: record), foreign)
        try FileManager.default.removeItem(at: record)
        try installer.requestChromeStoreInstall(item, for: "org.example.tool")
        let identical = try Data(contentsOf: record)
        try identical.write(to: record, options: .atomic)
        try installer.requestChromeStoreInstall(item, for: "org.example.tool")
        _ = try installer.remove(toolID: "org.example.tool", companions: [item], preserving: [])
        XCTAssertEqual(try Data(contentsOf: record), identical)
    }

    func testFreshInstalledAppRegistersBothBrowsersAndAliasesWithPrivateFiles() throws {
        let (home, app, installer) = try fixture()
        let installed = try installer.install(from: app, additionalExtensionIDs: [customID])
        XCTAssertEqual(installed.binaryURL, home.appendingPathComponent(helper + "/mac-helper-host"))
        XCTAssertEqual(try Data(contentsOf: installed.binaryURL), Data("embedded helper fixture".utf8))
        XCTAssertEqual(installed.extensionIDs, (BrowserSupportInstaller.defaultExtensionIDs + [customID]).sorted())
        XCTAssertEqual(installed.manifestURLs.count, 4)
        for folder in [chrome, edge] {
            for name in [BrowserSupportInstaller.hostName, BrowserSupportInstaller.legacyHostName] {
                let url = home.appendingPathComponent(folder + "/" + name + ".json")
                let value = try manifest(url)
                XCTAssertEqual(value["name"] as? String, name)
                XCTAssertEqual(value["path"] as? String, installed.binaryURL.path)
                XCTAssertEqual(value["type"] as? String, "stdio")
                XCTAssertEqual(value["allowed_origins"] as? [String], installed.extensionIDs.map { "chrome-extension://" + $0 + "/" })
                XCTAssertEqual(try permissions(url), 0o600)
            }
        }
        XCTAssertEqual(try permissions(installed.binaryURL), 0o700)
        XCTAssertEqual(try permissions(home.appendingPathComponent(helper)), 0o700)
        XCTAssertEqual(try permissions(home.appendingPathComponent(helper + "/allowed-extension-ids.json")), 0o600)
        let remaining = try FileManager.default.subpathsOfDirectory(atPath: home.path)
        XCTAssertFalse(remaining.contains { $0.contains(".mac-helper-install-") })
    }

    func testUpgradePreservesCurrentAuthorizationAndSettingsWithoutResurrectingLegacyIDs() throws {
        let (home, app, installer) = try fixture()
        let first = try installer.install(from: app, additionalExtensionIDs: [legacyID])
        let settings = home.appendingPathComponent(helper + "/settings.json")
        let sourceState = home.appendingPathComponent(helper + "/source-extensions.json")
        let originalSettings = Data(#"{"provider":"ollama","model":"my-model","baseURL":"http://127.0.0.1:11434"}"#.utf8)
        try write(originalSettings, to: settings)
        try write(Data("retained source state".utf8), to: sourceState)
        try write(try json([customID]), to: home.appendingPathComponent(helper + "/allowed-extension-ids.json"))
        try write(try json([legacyID]), to: home.appendingPathComponent("Library/Application Support/MessageHelper/allowed-extension-ids.json"))
        let unrelated = home.appendingPathComponent(chrome + "/org.example.other-host.json")
        try write(Data("unrelated registration".utf8), to: unrelated)
        let before = try FileHandle(forReadingFrom: first.binaryURL)
        defer { try? before.close() }
        try write(Data("new embedded helper fixture".utf8), to: app.appendingPathComponent("Contents/MacOS/mac-helper-host"), mode: 0o700)
        let updated = try installer.install(from: app)
        XCTAssertEqual(updated.extensionIDs, (BrowserSupportInstaller.defaultExtensionIDs + [customID]).sorted())
        XCTAssertEqual(try before.readToEnd(), Data("embedded helper fixture".utf8), "An existing native-host connection keeps its old inode during an atomic upgrade")
        XCTAssertEqual(try Data(contentsOf: updated.binaryURL), Data("new embedded helper fixture".utf8))
        XCTAssertEqual(try Data(contentsOf: settings), originalSettings)
        XCTAssertEqual(try String(contentsOf: sourceState, encoding: .utf8), "retained source state")
        XCTAssertEqual(try String(contentsOf: unrelated, encoding: .utf8), "unrelated registration")
        XCTAssertFalse((try manifest(updated.manifestURLs[0])["allowed_origins"] as? [String] ?? []).contains("chrome-extension://" + legacyID + "/"))
    }

    func testFirstMigrationKeepsValidatedLegacyAllowlist() throws {
        let (home, app, installer) = try fixture()
        let legacy = home.appendingPathComponent("Library/Application Support/MessageHelper/allowed-extension-ids.json")
        let legacyData = try json([customID, legacyID])
        try write(legacyData, to: legacy)
        let result = try installer.install(from: app)
        XCTAssertEqual(Set(result.extensionIDs), Set(BrowserSupportInstaller.defaultExtensionIDs + [customID, legacyID]))
        XCTAssertEqual(try Data(contentsOf: legacy), legacyData)
    }

    func testInvalidAllowlistFailsBeforeChangingBinaryOrRegistrations() throws {
        let (home, app, installer) = try fixture()
        let result = try installer.install(from: app)
        let oldBinary = try Data(contentsOf: result.binaryURL)
        let oldManifest = try Data(contentsOf: result.manifestURLs[0])
        let config = home.appendingPathComponent(helper + "/allowed-extension-ids.json")
        for invalid in [try json(["*"]), Data("not json".utf8), try json(["extension": customID])] {
            try write(invalid, to: config)
            XCTAssertThrowsError(try installer.install(from: app))
            XCTAssertEqual(try Data(contentsOf: config), invalid)
            XCTAssertEqual(try Data(contentsOf: result.binaryURL), oldBinary)
            XCTAssertEqual(try Data(contentsOf: result.manifestURLs[0]), oldManifest)
        }
        XCTAssertThrowsError(try installer.install(from: app, additionalExtensionIDs: [String(repeating: "z", count: 32)]))
    }

    func testPublicDiscoverySeedsAreInstalledAtomicallyWithoutReplacingUserSettingsOrCache() throws {
        let (home, app, installer) = try fixture()
        let sourceConfig = app.appendingPathComponent("Contents/MacOS/discovery-config.json")
        let sourceIndex = app.appendingPathComponent("Contents/Resources/Discovery/discovery-index.json")
        let sourceManifest = app.appendingPathComponent("Contents/Resources/Discovery/discovery-manifest.json")
        let config = try json(["schemaVersion": 1, "websiteURL": "https://local-ai-extension.nelson007.com/"])
        let index = try json(["schemaVersion": 1, "extensions": []])
        let manifest = try json(["schemaVersion": 1, "revision": "original"])
        for (url, data) in [(sourceConfig, config), (sourceIndex, index), (sourceManifest, manifest)] { try write(data, to: url) }
        _ = try installer.install(from: app)
        let settings = home.appendingPathComponent(helper + "/settings.json")
        let cache = home.appendingPathComponent(helper + "/discovery-cache.json")
        try write(Data("user settings fixture".utf8), to: settings)
        try write(Data("cached public metadata fixture".utf8), to: cache)
        let installedIndex = home.appendingPathComponent(helper + "/discovery-index.json")
        let previous = try FileHandle(forReadingFrom: installedIndex)
        defer { try? previous.close() }
        let updatedIndex = try json(["schemaVersion": 1, "extensions": [["id": "new"]]])
        try write(updatedIndex, to: sourceIndex)
        _ = try installer.install(from: app)
        XCTAssertEqual(try previous.readToEnd(), index, "An existing reader retains the complete old inode")
        for (name, data) in [("discovery-config.json", config), ("discovery-index.json", updatedIndex), ("discovery-manifest.json", manifest)] {
            let installed = home.appendingPathComponent(helper + "/" + name)
            XCTAssertEqual(try Data(contentsOf: installed), data)
            XCTAssertEqual(try permissions(installed), 0o600)
        }
        XCTAssertEqual(try String(contentsOf: settings, encoding: .utf8), "user settings fixture")
        XCTAssertEqual(try String(contentsOf: cache, encoding: .utf8), "cached public metadata fixture")
    }

    func testDiscoveryPromptResourcesAreCopiedVerbatim() throws {
        let (home, app, installer) = try fixture()
        let original = Data("  Owned prompt\n中文  ".utf8)
        for name in ["rank.txt", "expand.txt"] { try write(original, to: app.appendingPathComponent("Contents/Resources/DiscoveryPrompts/" + name)) }
        _ = try installer.install(from: app)
        for name in ["rank.txt", "expand.txt"] {
            let copied = home.appendingPathComponent(helper + "/DiscoveryPrompts/" + name)
            XCTAssertEqual(try Data(contentsOf: copied), original)
            XCTAssertEqual(try permissions(copied), 0o600)
        }
    }

    func testInvalidDiscoveryJSONOrOversizedConfigPreservesExistingInstallation() throws {
        let (home, app, installer) = try fixture()
        let installed = try installer.install(from: app)
        let previousBinary = try Data(contentsOf: installed.binaryURL)
        let previousRegistration = try Data(contentsOf: installed.manifestURLs[0])
        let source = app.appendingPathComponent("Contents/MacOS/discovery-config.json")
        try write(Data("updated helper fixture".utf8), to: app.appendingPathComponent("Contents/MacOS/mac-helper-host"), mode: 0o700)
        for invalid in [Data("invalid".utf8), Data("[]".utf8), Data(repeating: 32, count: 64 * 1024 + 1)] {
            try write(invalid, to: source)
            XCTAssertThrowsError(try installer.install(from: app))
            XCTAssertEqual(try Data(contentsOf: installed.binaryURL), previousBinary)
            XCTAssertEqual(try Data(contentsOf: installed.manifestURLs[0]), previousRegistration)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(helper + "/discovery-config.json").path))
    }

    func testDiscoverySourceAndDestinationSymlinksAreRejectedBeforeUpgrade() throws {
        for embedded in [true, false] {
            let (home, app, installer) = try fixture()
            let installed = try installer.install(from: app)
            let outside = home.appendingPathComponent("outside.json")
            let outsideData = Data(#"{"private":"must remain unchanged"}"#.utf8)
            try write(outsideData, to: outside)
            let link = embedded ? app.appendingPathComponent("Contents/Resources/Discovery/discovery-index.json")
                : home.appendingPathComponent(helper + "/discovery-index.json")
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            try write(Data("updated helper fixture".utf8), to: app.appendingPathComponent("Contents/MacOS/mac-helper-host"), mode: 0o700)
            XCTAssertThrowsError(try installer.install(from: app))
            XCTAssertEqual(try Data(contentsOf: outside), outsideData)
            XCTAssertEqual(try Data(contentsOf: installed.binaryURL), Data("embedded helper fixture".utf8))
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType, .typeSymbolicLink)
        }
    }

    func testCustomOrInvalidOwnedNameRegistrationIsPreservedBeforeAnyUpgrade() throws {
        let (home, app, installer) = try fixture()
        let installed = try installer.install(from: app)
        let host = home.appendingPathComponent(edge + "/" + BrowserSupportInstaller.hostName + ".json")
        var custom = try manifest(host)
        custom["path"] = "/usr/local/bin/user-custom-helper"
        let data = try json(custom)
        try write(data, to: host)
        try write(Data("updated bundle fixture".utf8), to: app.appendingPathComponent("Contents/MacOS/mac-helper-host"), mode: 0o700)
        XCTAssertThrowsError(try installer.install(from: app))
        XCTAssertEqual(try Data(contentsOf: host), data)
        XCTAssertEqual(try Data(contentsOf: installed.binaryURL), Data("embedded helper fixture".utf8))
        custom["path"] = installed.binaryURL.path
        custom["allowed_origins"] = ["chrome-extension://*/"]
        try write(try json(custom), to: host)
        XCTAssertThrowsError(try installer.install(from: app))
        XCTAssertEqual(try Data(contentsOf: installed.binaryURL), Data("embedded helper fixture".utf8))
    }

    func testDirectoryAndFinalFileSymlinksCannotRedirectInstallerWrites() throws {
        for target in ["Library/Application Support/Google/Chrome", helper + "/allowed-extension-ids.json", helper + "/mac-helper-host"] {
            let (home, app, installer) = try fixture()
            let outside = home.appendingPathComponent("outside")
            let link = home.appendingPathComponent(target)
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            if target.hasSuffix("Chrome") { try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true) }
            else { try write(Data("untouched outside file".utf8), to: outside) }
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            XCTAssertThrowsError(try installer.install(from: app), target)
            XCTAssertTrue((try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType) == .typeSymbolicLink)
            if target.hasSuffix("Chrome") { XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty) }
            else { XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "untouched outside file") }
        }
    }

    func testUninstalledOrSymlinkedApplicationDoesNotInstallSupport() throws {
        let (home, app, installer) = try fixture()
        let downloads = home.appendingPathComponent("Downloads/MacHelper.app")
        try FileManager.default.createDirectory(at: downloads.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: app, to: downloads)
        XCTAssertThrowsError(try installer.install(from: downloads)) { XCTAssertEqual($0 as? BrowserSupportError, .notInstalled) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(helper).path))
        try FileManager.default.createSymbolicLink(at: app, withDestinationURL: downloads)
        XCTAssertThrowsError(try installer.install(from: app))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(helper).path))
    }

    func testInstalledLocationPolicyIncludesBothStandardAndLocalAIBaseToolsFolders() throws {
        let (home, _, _) = try fixture()
        for path in [home.appendingPathComponent("Applications/MacHelper.app"), home.appendingPathComponent("Applications/LocalAIBaseTools/MacHelper.app"),
                     URL(fileURLWithPath: "/Applications/MacHelper.app"), URL(fileURLWithPath: "/Applications/LocalAIBaseTools/MacHelper.app")] {
            XCTAssertTrue(BrowserSupportInstaller.isInstalledApplication(path, homeDirectory: home), path.path)
        }
        for path in [home.appendingPathComponent("Downloads/MacHelper.app"), home.appendingPathComponent("Applications/OtherFolder/MacHelper.app"),
                     home.appendingPathComponent("Applications/not-an-app")] {
            XCTAssertFalse(BrowserSupportInstaller.isInstalledApplication(path, homeDirectory: home))
        }
    }

    func testDeniedDirectoryReportsExactOperationPathAndPOSIXError() throws {
        guard geteuid() != 0 else { throw XCTSkip("POSIX permission denial cannot be simulated as root") }
        let (home, app, installer) = try fixture()
        let denied = home.appendingPathComponent("Library/Application Support/Google/Chrome")
        try FileManager.default.createDirectory(at: denied, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: denied.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path) }
        XCTAssertThrowsError(try installer.install(from: app)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("open directory for search without following links"), message)
            XCTAssertTrue(message.contains(denied.path), message)
            XCTAssertTrue(message.contains("macOS error \(EACCES)"), message)
            XCTAssertTrue(message.contains("Translation can continue"), message)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(helper + "/mac-helper-host").path))
    }

    func testSemanticFileRejectionDoesNotReportAnUnrelatedStaleErrno() throws {
        let (home, app, installer) = try fixture()
        let config = home.appendingPathComponent(helper + "/allowed-extension-ids.json")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        XCTAssertThrowsError(try installer.install(from: app)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("validate file type"), message)
            XCTAssertTrue(message.contains(config.path), message)
            XCTAssertTrue(message.contains("Only a regular file"), message)
            XCTAssertFalse(message.contains("macOS error"), message)
        }
    }

    func testBrowserProfileTraversalRequiresSearchPermissionWithoutReadingProfileDirectory() throws {
        guard geteuid() != 0 else { throw XCTSkip("POSIX permission denial cannot be simulated as root") }
        let (home, app, installer) = try fixture()
        let profile = home.appendingPathComponent("Library/Application Support/Google/Chrome")
        let nativeHosts = profile.appendingPathComponent("NativeMessagingHosts")
        try FileManager.default.createDirectory(at: nativeHosts, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o111], ofItemAtPath: profile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: profile.path) }
        let readHandle = Darwin.open(profile.path, O_RDONLY | O_DIRECTORY)
        if readHandle >= 0 { Darwin.close(readHandle) }
        XCTAssertEqual(readHandle, -1, "The fixture must forbid reading/enumerating the browser profile directory")
        let installed = try installer.install(from: app)
        XCTAssertEqual(installed.manifestURLs.count, 4)
        XCTAssertEqual(try manifest(nativeHosts.appendingPathComponent(BrowserSupportInstaller.hostName + ".json"))["path"] as? String,
                       installed.binaryURL.path)
    }

    func testManagedRegistrationKeepsExactBrowserIdentitiesAndSeparateHosts() throws {
        let (home, app, legacy) = try fixture()
        let binary = Data("managed bridge fixture".utf8)
        try write(binary, to: app.appendingPathComponent("Contents/MacOS/mac-helper-companion"), mode: 0o700)
        let original = try legacy.install(from: app)
        let oldManifests = try original.manifestURLs.map { try Data(contentsOf: $0) }
        let installer = ManagedCompanionInstaller(homeDirectory: home)
        let firefox = "Library/Application Support/Mozilla/NativeMessagingHosts"
        for (browser, identity, folder) in [
            (SourceCompanionBrowser.chrome, customID, chrome), (.edge, customID, edge), (.firefox, "sample@example.com", firefox),
        ] {
            try installer.register(browser, identifiers: [identity], from: app)
            let url = home.appendingPathComponent(folder + "/" + ManagedCompanionInstaller.hostName + ".json")
            let value = try manifest(url)
            let executable = URL(fileURLWithPath: try XCTUnwrap(value["path"] as? String))
            XCTAssertEqual(executable.lastPathComponent, "mac-helper-companion-" + browser.rawValue)
            XCTAssertEqual(try Data(contentsOf: executable), binary)
            XCTAssertEqual(try permissions(executable), 0o700)
            XCTAssertEqual(try permissions(url), 0o600)
            XCTAssertEqual(value[browser == .firefox ? "allowed_extensions" : "allowed_origins"] as? [String],
                           [browser == .firefox ? identity : "chrome-extension://" + identity + "/"])
            XCTAssertNil(value[browser == .firefox ? "allowed_origins" : "allowed_extensions"])
        }
        XCTAssertThrowsError(try installer.register(.safari, identifiers: ["org.example.safari"], from: app))
        XCTAssertEqual(try original.manifestURLs.map { try Data(contentsOf: $0) }, oldManifests)
        let external = home.appendingPathComponent(chrome + "/" + ManagedCompanionInstaller.hostName + ".json")
        var custom = try manifest(external)
        custom["path"] = "/usr/local/bin/another-helper"
        let contents = try json(custom)
        try write(contents, to: external)
        XCTAssertThrowsError(try installer.register(.chrome, identifiers: [customID], from: app))
        XCTAssertEqual(try Data(contentsOf: external), contents)
    }

    func testRefreshUpdatesOnlyRegisteredBridgeAndPreservesItsAllowlist() throws {
        let (home, app, _) = try fixture()
        let installer = ManagedCompanionInstaller(homeDirectory: home)
        let embedded = app.appendingPathComponent("Contents/MacOS/mac-helper-companion")
        try write(Data("previous".utf8), to: embedded, mode: 0o700)
        try installer.register(.chrome, identifiers: [customID], from: app)
        try installer.register(.edge, identifiers: [customID], from: app)
        let manifestName = "/" + ManagedCompanionInstaller.hostName + ".json"
        let chromeManifest = home.appendingPathComponent(chrome + manifestName)
        let edgeManifest = home.appendingPathComponent(edge + manifestName)
        let original = try Data(contentsOf: chromeManifest)
        let chromeBinary = URL(fileURLWithPath: try XCTUnwrap(manifest(chromeManifest)["path"] as? String))
        let edgeBinary = URL(fileURLWithPath: try XCTUnwrap(manifest(edgeManifest)["path"] as? String))
        var custom = try manifest(edgeManifest)
        custom["path"] = "/a-different-host"
        try write(json(custom), to: edgeManifest)
        let updated = Data("updated bridge".utf8)
        try write(updated, to: embedded, mode: 0o700)

        for browser in SourceCompanionBrowser.allCases { try installer.refreshRegisteredBridge(browser, from: app) }
        XCTAssertEqual(try Data(contentsOf: chromeBinary), updated)
        XCTAssertEqual(try Data(contentsOf: chromeManifest), original)
        XCTAssertEqual(try Data(contentsOf: edgeBinary), Data("previous".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("Library/Application Support/Mozilla").path))
    }

    func testManagedBrowserPackagePinsIdentityHashAndPathsBeforeStaging() async throws {
        let (home, _, _) = try fixture()
        let installer = ManagedCompanionInstaller(homeDirectory: home)
        let testKey = Data("public key for an isolated fixture".utf8)
        let digits = Array("abcdefghijklmnop")
        let id = String(SourcePackageRules.digest(testKey).prefix(32).map { digits[$0.hexDigitValue!] })
        let manifest = try json(["manifest_version": 3, "key": testKey.base64EncodedString(), "permissions": ["nativeMessaging"]])
        func archive(_ files: [String: Data]) throws -> Data {
            try json(["schemaVersion": 1, "files": files.mapValues { $0.base64EncodedString() }])
        }
        let data = try archive(["manifest.json": manifest, "background.js": Data("/* fixture */".utf8)])
        let path = "https://raw.githubusercontent.com/example/tools/" + String(repeating: "a", count: 40) + "/browser.json"
        func companion(_ data: Data, identifier: String) -> SourceBrowserCompanion {
            .init(browser: .chrome, identifier: identifier, packageURL: path, packageSHA256: SourcePackageRules.digest(data))
        }
        let toolID = "org.example.test"
        let accepted = companion(data, identifier: id)
        XCTAssertThrowsError(try installer.stageDevelopmentPackage(Data("tampered".utf8), for: accepted, toolID: toolID))
        XCTAssertThrowsError(try installer.stageDevelopmentPackage(data, for: companion(data, identifier: customID), toolID: toolID))
        let traversal = try archive(["manifest.json": manifest, "../outside.js": Data()])
        XCTAssertThrowsError(try installer.stageDevelopmentPackage(traversal, for: companion(traversal, identifier: id), toolID: toolID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(
            "Library/Application Support/LocalAIBaseTools/BrowserCompanions").path))
        let folder = try installer.stageDevelopmentPackage(data, for: accepted, toolID: toolID)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("manifest.json")), manifest)
        XCTAssertEqual(try permissions(folder), 0o700)
        XCTAssertEqual(try permissions(folder.appendingPathComponent("background.js")), 0o600)
        let cached = try await installer.fetchDevelopmentPackage(accepted, toolID: toolID)
        XCTAssertEqual(cached, data)
        _ = try installer.remove(toolID: toolID, companions: [accepted], preserving: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path + ".json"))
    }

    func testEditableCompanionCopySurvivesUpdatesAndRemovalAndRejectsCollisions() throws {
        let (home, _, _) = try fixture()
        let installer = ManagedCompanionInstaller(homeDirectory: home)
        let toolID = "org.example.captions"
        let key = Data("chrome workspace fixture key".utf8)
        let alphabet = Array("abcdefghijklmnop")
        let id = String(SourcePackageRules.digest(key).prefix(32).map { alphabet[$0.hexDigitValue!] })
        let manifest = try json(["manifest_version": 3, "key": key.base64EncodedString(), "permissions": ["nativeMessaging"]])
        func release(_ contents: String) throws -> (SourceBrowserCompanion, Data) {
            let archive = try json(["schemaVersion": 1, "files": ["manifest.json": manifest.base64EncodedString(),
                                                                  "background.js": Data(contents.utf8).base64EncodedString()]])
            return (.init(browser: .chrome, identifier: id, storeURL: "https://chromewebstore.google.com/detail/" + id,
                          packageURL: "https://raw.githubusercontent.com/example/tools/\(String(repeating: "a", count: 40))/browser.json",
                          packageSHA256: SourcePackageRules.digest(archive)), archive)
        }
        let (first, firstArchive) = try release("release one")
        let (next, nextArchive) = try release("release two")
        let parent = home.appendingPathComponent("Projects")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let blocked = home.appendingPathComponent("managed")
        let nested = blocked.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let destination = parent.appendingPathComponent(toolID + "-chrome")

        func open(_ item: SourceBrowserCompanion, at parent: URL, archive: Data? = nil) throws -> URL? {
            try installer.editableSource(for: item, toolID: toolID, in: parent, excluding: [blocked], archive: archive)
        }
        XCTAssertNil(try open(first, at: parent))
        XCTAssertThrowsError(try open(first, at: parent, archive: nextArchive))
        XCTAssertThrowsError(try open(first, at: nested, archive: firstArchive))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))

        let link = home.appendingPathComponent("linked-parent")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: parent)
        XCTAssertThrowsError(try open(first, at: link, archive: firstArchive))
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: nested)
        XCTAssertThrowsError(try open(first, at: parent, archive: firstArchive))
        try FileManager.default.removeItem(at: destination)
        let unrelated = destination.appendingPathComponent("notes.txt")
        try write(Data("keep this".utf8), to: unrelated)
        XCTAssertThrowsError(try open(first, at: parent, archive: firstArchive))
        XCTAssertEqual(try String(contentsOf: unrelated), "keep this")
        try FileManager.default.removeItem(at: destination)

        XCTAssertEqual(try open(first, at: parent, archive: firstArchive)?.path, destination.path)
        let script = destination.appendingPathComponent("background.js")
        XCTAssertEqual(try String(contentsOf: script), "release one")
        try Data("my edits".utf8).write(to: script)
        XCTAssertEqual(try open(next, at: parent)?.path, destination.path)
        XCTAssertEqual(try open(next, at: parent, archive: nextArchive)?.path, destination.path)
        try installer.remove(toolID: toolID, companions: [next], preserving: [])
        XCTAssertEqual(try String(contentsOf: script), "my edits")
    }

    func testRemovingManagedCompanionsKeepsSharedRegistrationsAndBrowserProfiles() throws {
        let (home, app, legacy) = try fixture()
        let installer = ManagedCompanionInstaller(homeDirectory: home)
        try write(Data("managed bridge fixture".utf8), to: app.appendingPathComponent("Contents/MacOS/mac-helper-companion"), mode: 0o700)
        let shared = try legacy.install(from: app)
        let sharedContents = try shared.manifestURLs.map { try Data(contentsOf: $0) }
        try installer.register(.chrome, identifiers: [customID, legacyID], from: app)
        try installer.register(.edge, identifiers: [customID], from: app)
        let chromeRegistration = home.appendingPathComponent(chrome + "/" + ManagedCompanionInstaller.hostName + ".json")
        let edgeRegistration = home.appendingPathComponent(edge + "/" + ManagedCompanionInstaller.hostName + ".json")
        let chromeBridge = try XCTUnwrap(try manifest(chromeRegistration)["path"] as? String)
        let edgeBridge = try XCTUnwrap(try manifest(edgeRegistration)["path"] as? String)
        let profileFile = home.appendingPathComponent("Library/Application Support/Google/Chrome/Default/Extensions/\(customID)/settings.json")
        try write(Data("browser-owned fixture".utf8), to: profileFile)
        let removed: [SourceBrowserCompanion] = [.init(browser: .chrome, identifier: customID), .init(browser: .edge, identifier: customID)]
        let overlapping: SourceBrowserCompanion = .init(browser: .chrome, identifier: legacyID)
        for _ in 0..<2 {
            XCTAssertEqual(try installer.remove(toolID: "org.example.remove", companions: removed + [overlapping], preserving: [overlapping]), removed)
            XCTAssertEqual(try manifest(chromeRegistration)["allowed_origins"] as? [String], ["chrome-extension://\(legacyID)/"])
            XCTAssertTrue(FileManager.default.fileExists(atPath: chromeBridge))
            XCTAssertFalse(FileManager.default.fileExists(atPath: edgeBridge))
            XCTAssertFalse(FileManager.default.fileExists(atPath: edgeRegistration.path))
            XCTAssertEqual(try Data(contentsOf: profileFile), Data("browser-owned fixture".utf8))
            XCTAssertEqual(try shared.manifestURLs.map { try Data(contentsOf: $0) }, sharedContents)
        }
    }

    func testRemovingManagedPackageFindsOldStagedIdentityAndDoesNotFollowLinks() throws {
        let (home, app, _) = try fixture()
        let installer = ManagedCompanionInstaller(homeDirectory: home)
        try write(Data("managed bridge fixture".utf8), to: app.appendingPathComponent("Contents/MacOS/mac-helper-companion"), mode: 0o700)
        let browserID = "sample@example.com"
        let toolID = "org.example.remove"
        let manifestData = try json(["manifest_version": 3, "permissions": ["nativeMessaging"],
                                     "browser_specific_settings": ["gecko": ["id": browserID]]])
        let packageData = try json(["schemaVersion": 1, "files": ["manifest.json": manifestData.base64EncodedString(),
                                                                  "nested/background.js": Data("fixture".utf8).base64EncodedString()]])
        let companion = SourceBrowserCompanion(browser: .firefox, identifier: browserID,
            packageURL: "https://raw.githubusercontent.com/example/tools/\(String(repeating: "a", count: 40))/browser.json",
            packageSHA256: SourcePackageRules.digest(packageData))
        let package = try installer.stageDevelopmentPackage(packageData, for: companion, toolID: toolID)
        let kept = try installer.stageDevelopmentPackage(packageData, for: companion, toolID: "org.example.keep")
        try installer.register(.firefox, identifiers: [browserID], from: app)
        let registration = home.appendingPathComponent("Library/Application Support/Mozilla/NativeMessagingHosts/" + ManagedCompanionInstaller.hostName + ".json")
        let bridge = try XCTUnwrap(try manifest(registration)["path"] as? String)
        let outside = home.appendingPathComponent("outside/user-data")
        try write(Data("keep this".utf8), to: outside)
        try FileManager.default.createSymbolicLink(at: package.appendingPathComponent("link"), withDestinationURL: outside.deletingLastPathComponent())
        let removals = try installer.remove(toolID: toolID, companions: [], preserving: [])
        XCTAssertEqual(removals, [.init(browser: .firefox, identifier: browserID)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: package.deletingLastPathComponent().deletingLastPathComponent().path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: registration.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bridge))
        XCTAssertEqual(try Data(contentsOf: kept.appendingPathComponent("manifest.json")), manifestData)
        XCTAssertEqual(try Data(contentsOf: outside), Data("keep this".utf8))
    }

    func testRemovingManagedCompanionsPreservesCustomHostAndRetriesFailedBridgeRemoval() throws {
        let (home, app, _) = try fixture()
        let installer = ManagedCompanionInstaller(homeDirectory: home)
        let binary = Data("managed bridge fixture".utf8)
        try write(binary, to: app.appendingPathComponent("Contents/MacOS/mac-helper-companion"), mode: 0o700)
        try installer.register(.chrome, identifiers: [customID], from: app)
        try installer.register(.edge, identifiers: [customID], from: app)
        let chromeRegistration = home.appendingPathComponent(chrome + "/" + ManagedCompanionInstaller.hostName + ".json")
        let edgeRegistration = home.appendingPathComponent(edge + "/" + ManagedCompanionInstaller.hostName + ".json")
        var custom = try manifest(chromeRegistration)
        custom["path"] = "/usr/local/bin/another-helper"
        let customData = try json(custom)
        try write(customData, to: chromeRegistration)
        let edgeData = try Data(contentsOf: edgeRegistration)
        let edgeBridge = URL(fileURLWithPath: try XCTUnwrap(try manifest(edgeRegistration)["path"] as? String))
        try FileManager.default.removeItem(at: edgeBridge)
        try FileManager.default.createSymbolicLink(at: edgeBridge, withDestinationURL: chromeRegistration)
        let companions: [SourceBrowserCompanion] = [.init(browser: .chrome, identifier: customID), .init(browser: .edge, identifier: customID)]
        XCTAssertThrowsError(try installer.remove(toolID: "org.example.remove", companions: companions, preserving: []))
        XCTAssertEqual(try Data(contentsOf: chromeRegistration), customData)
        XCTAssertEqual(try Data(contentsOf: edgeRegistration), edgeData)
        try FileManager.default.removeItem(at: edgeBridge)
        try write(binary, to: edgeBridge, mode: 0o700)
        XCTAssertEqual(try installer.remove(toolID: "org.example.remove", companions: companions, preserving: []), companions)
        XCTAssertEqual(try Data(contentsOf: chromeRegistration), customData)
        XCTAssertFalse(FileManager.default.fileExists(atPath: edgeRegistration.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: edgeBridge.path))
    }
}

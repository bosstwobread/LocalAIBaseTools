import Darwin
import Foundation

public enum BrowserSupportError: LocalizedError, Equatable {
    case notInstalled
    case invalid(String)
    case accessDenied(at: URL, message: String)

    public var errorDescription: String? {
        switch self {
        case .notInstalled: return "Move MacHelper.app into Applications or Applications/LocalAIBaseTools, then open it again to install browser support. The app will not move itself."
        case .invalid(let text), .accessDenied(_, let text): return text
        }
    }
}

public enum ChromeStoreInstallRequest: Equatable {
    case registered
    case openListing(URL)
}

public struct BrowserSupportInstallation: Sendable {
    public let binaryURL: URL
    public let manifestURLs: [URL]
    public let extensionIDs: [String]
}

/// Installs the embedded native host for this user without a repository, Python,
/// Xcode, or administrator privileges. AI settings are never read or modified.
public struct BrowserSupportInstaller: Sendable {
    public static let hostName = "com.localaibasetools.mac_helper"
    public static let legacyHostName = "com.messagehelper.gpt"
    public static let defaultExtensionID = "fmhfobfddchbeibojepeocgfemkpcklo"
    public static let connectorExtensionID = "kkmffpbghoojlnldpdolonpjmkhdenkh"
    public static let defaultExtensionIDs = [defaultExtensionID, connectorExtensionID]
    private static let discoveryFiles = [("discovery-index.json", 16 * 1024 * 1024),
        ("discovery-manifest.json", 64 * 1024), ("discovery-config.json", 64 * 1024)]
    private static let supportPath = "Library/Application Support"
    private static let helperPath = supportPath + "/LocalAIBaseTools/MacHelper"
    private static let browserPaths = [supportPath + "/Google/Chrome/NativeMessagingHosts", supportPath + "/Microsoft Edge/NativeMessagingHosts"]
    public let homeDirectory: URL

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDirectory = homeDirectory.standardizedFileURL
    }

    public static func isInstalledApplication(_ appURL: URL, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let app = appURL.standardizedFileURL
        guard app.pathExtension == "app" else { return false }
        let parent = app.deletingLastPathComponent()
        return [homeDirectory.appendingPathComponent("Applications"), homeDirectory.appendingPathComponent("Applications/LocalAIBaseTools"),
                URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/Applications/LocalAIBaseTools")]
            .map { $0.standardizedFileURL.path }.contains(parent.path)
    }

    public func install(from appURL: URL, additionalExtensionIDs: [String] = []) throws -> BrowserSupportInstallation {
        guard Self.isInstalledApplication(appURL, homeDirectory: homeDirectory) else { throw BrowserSupportError.notInstalled }
        guard additionalExtensionIDs.count <= 128, additionalExtensionIDs.allSatisfy(Self.validID) else {
            throw BrowserSupportError.invalid("A browser extension ID must contain exactly 32 lowercase letters from a through p.")
        }
        let app = appURL.standardizedFileURL
        let applications: URL
        let relativeApp: String
        let homeApps = homeDirectory.appendingPathComponent("Applications").standardizedFileURL
        if app.path.hasPrefix(homeApps.path + "/") {
            applications = homeApps
            relativeApp = String(app.path.dropFirst(homeApps.path.count + 1))
        } else {
            applications = URL(fileURLWithPath: "/Applications")
            relativeApp = String(app.path.dropFirst(applications.path.count + 1))
        }
        let sourceRoot = try BrowserSafeDirectory(root: applications)
        guard let source = try sourceRoot.read(relativeApp + "/Contents/MacOS/mac-helper-host", maximum: 64 * 1024 * 1024, requireUserOwner: false, executable: true) else {
            throw BrowserSupportError.invalid("This MacHelper app does not contain its browser helper. Download a complete MacHelper release.")
        }
        // Discovery seeds contain only public marketplace metadata. Resolve the
        // embedded release files explicitly; never copy the user's cache or AI
        // settings into browser support. Older app fixtures may omit all seeds.
        var discovery: [(String, Data)] = []
        for (name, maximum) in Self.discoveryFiles {
            let direct = try sourceRoot.read(relativeApp + "/Contents/MacOS/" + name, maximum: maximum, requireUserOwner: false)
            if let data = try direct ?? sourceRoot.read(relativeApp + "/Contents/Resources/Discovery/" + name, maximum: maximum, requireUserOwner: false) {
                guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
                    throw BrowserSupportError.invalid("A bundled discovery file is invalid. Existing browser support was preserved; download a complete MacHelper release.")
                }
                discovery.append((name, data))
            }
        }
        for name in ["rank.txt", "expand.txt"] {
            if let data = try sourceRoot.read(relativeApp + "/Contents/Resources/DiscoveryPrompts/" + name, maximum: 16 * 1024, requireUserOwner: false) {
                guard let text = String(data: data, encoding: .utf8), !text.isEmpty, !text.contains("\0") else { throw BrowserSupportError.invalid("A bundled discovery prompt is invalid.") }
                discovery.append(("DiscoveryPrompts/" + name, data))
            }
        }
        let home = try BrowserSafeDirectory(root: homeDirectory)
        let currentConfig = Self.helperPath + "/allowed-extension-ids.json"
        let legacyConfig = Self.supportPath + "/MessageHelper/allowed-extension-ids.json"
        var ids = Set(Self.defaultExtensionIDs + additionalExtensionIDs)
        let current = try home.read(currentConfig, maximum: 64 * 1024)
        let previous = try current ?? home.read(legacyConfig, maximum: 64 * 1024)
        if let data = previous {
            guard let existing = try? JSONSerialization.jsonObject(with: data) as? [String], existing.count <= 128,
                  existing.allSatisfy(Self.validID) else {
                throw BrowserSupportError.invalid("The existing browser extension allowlist is invalid. It was preserved; review it before installing browser support.")
            }
            ids.formUnion(existing)
        }
        let binaryURL = homeDirectory.appendingPathComponent(Self.helperPath + "/mac-helper-host")
        let ownedPaths = Set([binaryURL.path,
            homeDirectory.appendingPathComponent(Self.supportPath + "/MessageHelper/messagehelper-host").path,
            homeDirectory.appendingPathComponent(Self.supportPath + "/MessageHelper/message-helper-host").path,
            homeDirectory.appendingPathComponent(Self.supportPath + "/MessageHelper/MessageHelperHost").path])
        let manifestPaths = Self.browserPaths.flatMap { folder in
            [Self.hostName, Self.legacyHostName].map { (folder + "/" + $0 + ".json", $0) }
        }
        // Preflight every registration before replacing a binary or allowlist.
        // A dedicated filename alone does not establish ownership of custom code.
        for (path, name) in manifestPaths {
            if let data = try home.read(path, maximum: 64 * 1024) {
                guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      value["name"] as? String == name, value["type"] as? String == "stdio",
                      let executable = value["path"] as? String, ownedPaths.contains(executable),
                      let origins = value["allowed_origins"] as? [String], origins.count <= 128 else {
                    throw BrowserSupportError.invalid("An existing browser registration uses a custom or unrelated helper. It was preserved; review it before installing browser support.")
                }
                for origin in origins {
                    guard origin.hasPrefix("chrome-extension://"), origin.hasSuffix("/") else {
                        throw BrowserSupportError.invalid("An existing browser registration has invalid allowed origins. It was preserved.")
                    }
                    let id = String(origin.dropFirst("chrome-extension://".count).dropLast())
                    guard Self.validID(id) else { throw BrowserSupportError.invalid("An existing browser registration has invalid allowed origins. It was preserved.") }
                }
            }
        }
        guard ids.count <= 128 else { throw BrowserSupportError.invalid("The browser extension allowlist exceeds its size limit.") }
        // Validate the old destination too, even though rename never follows a
        // final symlink. No registration can redirect writes outside this home.
        _ = try home.read(Self.helperPath + "/mac-helper-host", maximum: 64 * 1024 * 1024)
        for (name, maximum) in Self.discoveryFiles {
            _ = try home.read(Self.helperPath + "/" + name, maximum: maximum)
        }
        for name in ["rank.txt", "expand.txt"] { _ = try home.read(Self.helperPath + "/DiscoveryPrompts/" + name, maximum: 16 * 1024) }
        let orderedIDs = ids.sorted()
        let allowed = try JSONSerialization.data(withJSONObject: orderedIDs, options: [.prettyPrinted, .sortedKeys])
        var registrations: [(String, Data)] = []
        for (path, name) in manifestPaths {
            let value: [String: Any] = ["name": name, "description": "LocalAIBaseTools MacHelper shared local AI bridge",
                "path": binaryURL.path, "type": "stdio", "allowed_origins": orderedIDs.map { "chrome-extension://" + $0 + "/" }]
            registrations.append((path, try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])))
        }
        try home.makePrivateDirectory(Self.helperPath)
        try home.write(source, path: Self.helperPath + "/mac-helper-host", mode: 0o700)
        if discovery.contains(where: { $0.0.hasPrefix("DiscoveryPrompts/") }) { try home.makePrivateDirectory(Self.helperPath + "/DiscoveryPrompts") }
        for (name, data) in discovery { try home.write(data, path: Self.helperPath + "/" + name, mode: 0o600) }
        try home.write(allowed, path: currentConfig, mode: 0o600)
        for (path, data) in registrations { try home.write(data, path: path, mode: 0o600) }
        return BrowserSupportInstallation(binaryURL: binaryURL, manifestURLs: manifestPaths.map { homeDirectory.appendingPathComponent($0.0) }, extensionIDs: orderedIDs)
    }

    private static func validID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (97...112).contains($0) }
    }
}

/// Native Messaging registration for source companions using MacHelper's scoped
/// IPC. The standard AI browser host keeps its own separate manifest and binary.
public struct ManagedCompanionInstaller: Sendable {
    public static let hostName = "com.localaibasetools.companion"
    private static let bridgeName = "mac-helper-companion"
    private static let supportPath = "Library/Application Support/LocalAIBaseTools/BrowserCompanions"
    private static let chromeExternalFolder = "Library/Application Support/Google/Chrome/External Extensions"
    private static let chromeStoreRecord = Data(#"{"external_update_url":"https://clients2.google.com/service/update2/crx"}"#.utf8)
    private static let maximumBinaryBytes = 64 * 1024 * 1024
    private static let maximumArchiveBytes = 2 * 1024 * 1024
    private static let maximumManifestBytes = 64 * 1024
    public let homeDirectory: URL

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDirectory = homeDirectory.standardizedFileURL
    }

    public func register(_ browser: SourceCompanionBrowser, identifiers: Set<String>, from appURL: URL) throws {
        guard let directory = Self.manifestFolder(browser),
              !identifiers.isEmpty, identifiers.count <= 128,
              identifiers.allSatisfy(browser.acceptsIdentifier) else {
            throw BrowserSupportError.invalid(L("The browser companion declaration is invalid."))
        }
        let binary = try embeddedBridge(in: appURL)
        let home = try BrowserSafeDirectory(root: homeDirectory)
        let executable = Self.supportPath + "/" + Self.bridgeName + "-" + browser.rawValue
        let absoluteExecutable = homeDirectory.appendingPathComponent(executable).path
        let path = directory + "/" + Self.hostName + ".json"
        let allowedKey = browser == .firefox ? "allowed_extensions" : "allowed_origins"
        let allowed = identifiers.sorted().map { Self.allowedValue($0, browser: browser) }
        let manifest: [String: Any] = [
            "name": Self.hostName, "description": "MacHelper source companion bridge",
            "path": absoluteExecutable, "type": "stdio", allowedKey: allowed,
        ]
        // Never replace a registration that points to a different, user-owned program.
        let original = try home.read(path, maximum: Self.maximumManifestBytes)
        if let original {
            guard let registered = try JSONSerialization.jsonObject(with: original) as? [String: Any],
                  registered["name"] as? String == Self.hostName, registered["path"] as? String == absoluteExecutable,
                  registered["type"] as? String == "stdio" else {
                throw BrowserSupportError.invalid(L("An existing registration uses a different companion bridge."))
            }
        }
        let oldBinary = try home.read(executable, maximum: Self.maximumBinaryBytes)
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        try home.makePrivateDirectory(Self.supportPath)
        if oldBinary != binary { try home.write(binary, path: executable, mode: 0o700) }
        if original != data { try home.write(data, path: path, mode: 0o600) }
    }

    /// Upgrade only an existing, registered copy. Setup and approval still own the allowlist.
    public func refreshRegisteredBridge(_ browser: SourceCompanionBrowser, from appURL: URL) throws {
        guard let directory = Self.manifestFolder(browser) else { return }
        let home = try BrowserSafeDirectory(root: homeDirectory)
        let executable = Self.supportPath + "/" + Self.bridgeName + "-" + browser.rawValue
        let manifest = directory + "/" + Self.hostName + ".json"
        guard let data = try home.read(manifest, maximum: Self.maximumManifestBytes),
              let registration = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              registration["name"] as? String == Self.hostName,
              registration["type"] as? String == "stdio",
              registration["path"] as? String == homeDirectory.appendingPathComponent(executable).path,
              let previous = try home.read(executable, maximum: Self.maximumBinaryBytes, executable: true)
        else { return }
        let binary = try embeddedBridge(in: appURL)
        if previous != binary { try home.write(binary, path: executable, mode: 0o700) }
    }

    /// Chrome reads this external-extension registration on launch and owns the enable prompt.
    @discardableResult
    public func requestChromeStoreInstall(_ companion: SourceBrowserCompanion, for toolID: String) throws -> ChromeStoreInstallRequest {
        let result = try prepareChromeStoreRequest(companion, for: toolID)
        return result.registered ? .registered : .openListing(result.listing)
    }

    /// Chrome can suppress external installs after the user removed this extension.
    /// Always offer the verified listing when the user explicitly requests installation.
    public func chromeStoreListingForInstall(_ companion: SourceBrowserCompanion, for toolID: String) throws -> URL {
        try prepareChromeStoreRequest(companion, for: toolID).listing
    }

    private func prepareChromeStoreRequest(_ companion: SourceBrowserCompanion, for toolID: String) throws -> (registered: Bool, listing: URL) {
        try SourcePackageRules.validateIdentifier(toolID)
        try companion.validate()
        guard companion.browser == .chrome, let address = companion.storeURL, let listing = URL(string: address) else {
            throw BrowserSupportError.invalid(L("The browser companion declaration is invalid."))
        }
        let home = try BrowserSafeDirectory(root: homeDirectory)
        let id = companion.identifier
        let receipt = Self.supportPath + "/ChromeStore/" + id + ".json"
        let external = Self.chromeExternalFolder + "/" + id + ".json"
        try home.write(Self.chromeStoreRecord, path: receipt, mode: 0o600, exclusive: true)
        guard try home.read(receipt, maximum: Self.maximumManifestBytes) == Self.chromeStoreRecord else {
            throw BrowserSupportError.invalid(L("The browser companion declaration is invalid."))
        }
        // Record this tool's claim before publishing, so interrupted requests are removable too.
        let claim = Self.supportPath + "/Packages/" + toolID + "/chrome/store-" + id
        guard try home.manageLink(from: receipt, to: claim, action: .create) else {
            throw BrowserSupportError.invalid(L("The browser companion declaration is invalid."))
        }
        do {
            if try !home.manageLink(from: receipt, to: external, action: .create) {
                // Another application can have registered the same store item. Never adopt its file.
                guard let data = try home.read(external, maximum: Self.maximumManifestBytes),
                      let existing = try? JSONDecoder().decode([String: String].self, from: data),
                      existing == ["external_update_url": "https://clients2.google.com/service/update2/crx"] else {
                    throw BrowserSupportError.invalid(L("Chrome already has a different installation request for this companion."))
                }
            }
        } catch BrowserSupportError.accessDenied(let path, let message) {
            // macOS App Protection can deny creating External Extensions even when
            // the user's Chrome directory is writable. Keep the reviewed bridge and
            // the tool's identity claim for removal, including after a manifest edit.
            let chrome = homeDirectory.appendingPathComponent(Self.chromeExternalFolder).deletingLastPathComponent()
            guard path.pathComponents.starts(with: chrome.pathComponents) else {
                throw BrowserSupportError.accessDenied(at: path, message: message)
            }
            return (false, listing)
        }
        return (true, listing)
    }

    private func embeddedBridge(in appURL: URL) throws -> Data {
        guard BrowserSupportInstaller.isInstalledApplication(appURL, homeDirectory: homeDirectory) else {
            throw BrowserSupportError.notInstalled
        }
        let app = appURL.standardizedFileURL
        let fromUserApplications = app.path.hasPrefix(homeDirectory.appendingPathComponent("Applications").path + "/")
        let applications = fromUserApplications ? homeDirectory.appendingPathComponent("Applications") : URL(fileURLWithPath: "/Applications")
        let relativeApp = String(app.path.dropFirst(applications.path.count + 1))
        guard let binary = try BrowserSafeDirectory(root: applications).read(
            relativeApp + "/Contents/MacOS/" + Self.bridgeName, maximum: Self.maximumBinaryBytes,
            requireUserOwner: false, executable: true
        ) else {
            throw BrowserSupportError.invalid(L("This MacHelper build is missing its companion bridge."))
        }
        return binary
    }

    /// Removes source-companion artifacts owned by this tool. The browser's own
    /// extension inventory and its profile data are managed by the browser UI.
    @discardableResult
    public func remove(toolID: String, companions: [SourceBrowserCompanion],
                       preserving: [SourceBrowserCompanion]) throws -> [SourceBrowserCompanion] {
        try SourcePackageRules.validateIdentifier(toolID)
        let home = try BrowserSafeDirectory(root: homeDirectory)
        let packages = Self.supportPath + "/Packages/" + toolID
        var browserRemovals: [SourceBrowserCompanion] = []
        var registrations: [(path: String, executable: String, data: Data?)] = []
        for browser in SourceCompanionBrowser.allCases {
            var identities = Set(companions.filter { $0.browser == browser }.map(\.identifier))
            if browser != .safari {
                // Revisions have different hashes and may have different browser
                // identities. The staged manifest can recover an older identity.
                let staged = packages + "/" + browser.rawValue
                let entries = try home.childNames(at: staged)
                if browser == .chrome {
                    for claim in entries where claim.hasPrefix("store-") {
                        let id = String(claim.dropFirst("store-".count))
                        if browser.acceptsIdentifier(id) { identities.insert(id) }
                    }
                }
                for revision in entries where Self.isPackageDigest(revision) {
                    if let data = try home.read(staged + "/" + revision + "/manifest.json", maximum: 512 * 1024),
                       let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let identifier = Self.manifestIdentifier(manifest, browser: browser) {
                        identities.insert(identifier)
                    }
                }
            }
            identities.subtract(preserving.filter { $0.browser == browser }.map(\.identifier))
            identities = identities.filter(browser.acceptsIdentifier)
            browserRemovals += identities.sorted().map { SourceBrowserCompanion(browser: browser, identifier: $0) }
            guard !identities.isEmpty, let folder = Self.manifestFolder(browser) else { continue }
            let path = folder + "/" + Self.hostName + ".json"
            let executable = Self.supportPath + "/" + Self.bridgeName + "-" + browser.rawValue
            guard let data = try home.read(path, maximum: Self.maximumManifestBytes),
                  var registration = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  registration["name"] as? String == Self.hostName,
                  registration["path"] as? String == homeDirectory.appendingPathComponent(executable).path,
                  registration["type"] as? String == "stdio" else { continue }
            let allowedKey = browser == .firefox ? "allowed_extensions" : "allowed_origins"
            guard let allowed = registration[allowedKey] as? [String], allowed.count <= 128 else {
                throw BrowserSupportError.invalid(L("The browser companion declaration is invalid."))
            }
            let removed = Set(identities.map { Self.allowedValue($0, browser: browser) })
            let remaining = allowed.filter { !removed.contains($0) }
            guard remaining.count != allowed.count else { continue }
            registration[allowedKey] = remaining
            let replacement = remaining.isEmpty ? nil : try JSONSerialization.data(
                withJSONObject: registration, options: [.prettyPrinted, .sortedKeys])
            registrations.append((path, executable, replacement))
        }
        for (path, executable, data) in registrations {
            if let data {
                try home.write(data, path: path, mode: 0o600)
            } else {
                // Keep the registration available for a retry if removing the
                // executable fails. The tool's runtime authorization is revoked.
                try home.removeFile(executable)
                try home.removeFile(path)
            }
        }
        for item in browserRemovals where item.browser == .chrome {
            let receipt = Self.supportPath + "/ChromeStore/" + item.identifier + ".json"
            if let data = try home.read(receipt, maximum: Self.maximumManifestBytes) {
                let claim = packages + "/chrome/store-" + item.identifier
                if data == Self.chromeStoreRecord, try home.hasLinks(to: receipt, besides: claim) {
                    _ = try home.manageLink(from: receipt, to: Self.chromeExternalFolder + "/" + item.identifier + ".json", action: .remove)
                }
                try home.removeFile(receipt)
            }
        }
        try home.removeDirectoryTree(packages)
        return browserRemovals
    }

    /// Reuse the exact archive prepared for this installation, including locally built releases.
    public func fetchDevelopmentPackage(_ companion: SourceBrowserCompanion, toolID: String) async throws -> Data {
        try SourcePackageRules.validateIdentifier(toolID)
        try companion.validate()
        if let checksum = companion.packageSHA256 {
            let directory = packageDirectory(toolID: toolID, browser: companion.browser, checksum: checksum)
            let home = try BrowserSafeDirectory(root: homeDirectory)
            if let data = try home.read(directory + ".json", maximum: Self.maximumArchiveBytes),
               SourcePackageRules.digest(data) == checksum { return data }
        }
        return try await fetchDevelopmentPackage(companion)
    }

    public func fetchDevelopmentPackage(_ companion: SourceBrowserCompanion) async throws -> Data {
        try companion.validate()
        guard let address = companion.packageURL, let url = URL(string: address),
              let checksum = companion.packageSHA256 else {
            throw BrowserSupportError.invalid(L("The browser companion declaration is invalid."))
        }
        let transport = SourceDownloadTransport(session: URLSession(configuration: .ephemeral))
        let data = try await transport.read(url, maximumBytes: Self.maximumArchiveBytes)
        guard SourcePackageRules.digest(data) == checksum else {
            throw BrowserSupportError.invalid(L("The downloaded browser package failed verification."))
        }
        return data
    }

    public func stageDevelopmentPackage(_ data: Data, for companion: SourceBrowserCompanion, toolID: String) throws -> URL {
        try SourcePackageRules.validateIdentifier(toolID)
        let package = try verifiedDevelopmentPackage(data, for: companion)
        let directory = packageDirectory(toolID: toolID, browser: companion.browser, checksum: package.checksum)
        let home = try BrowserSafeDirectory(root: homeDirectory)
        try home.makePrivateDirectory(directory)
        // Publish the manifest last, so a browser cannot open a partially staged package.
        for (path, contents) in package.files where path != "manifest.json" {
            try home.write(contents, path: directory + "/" + path, mode: 0o600)
        }
        try home.write(package.manifest, path: directory + "/manifest.json", mode: 0o600)
        try home.write(data, path: directory + ".json", mode: 0o600)
        return homeDirectory.appendingPathComponent(directory, isDirectory: true)
    }

    /// A user-selected working copy is independent of the release cache. A lookup
    /// never writes. Passing an archive initializes the folder only if it is new.
    public func editableSource(for companion: SourceBrowserCompanion, toolID: String, in parentURL: URL,
                               excluding managedRoots: [URL], archive: Data? = nil) throws -> URL? {
        try SourcePackageRules.validateIdentifier(toolID)
        try companion.validate()
        guard companion.browser == .chrome, companion.packageSHA256 != nil else {
            throw BrowserSupportError.invalid(L("The browser companion declaration is invalid."))
        }
        let roots = managedRoots + [homeDirectory.appendingPathComponent(Self.supportPath)]
        let parent = try BrowserSafeDirectory.editableParent(parentURL, excluding: roots)
        let name = toolID + "-" + companion.browser.rawValue
        let folder = parentURL.appendingPathComponent(name, isDirectory: true)
        let markerPath = ".machelper-companion-source"
        let marker = Data([toolID, companion.browser.rawValue, companion.identifier].joined(separator: "\n").utf8)
        if try !parent.recognizesEditableDirectory(name, markerPath: markerPath, marker: marker) {
            guard let archive else { return nil }
            var files = try verifiedDevelopmentPackage(archive, for: companion).files
            files[markerPath] = marker
            try parent.publishEditableDirectory(name, files: files)
        }
        return folder
    }

    private func verifiedDevelopmentPackage(_ data: Data, for companion: SourceBrowserCompanion) throws -> (checksum: String, manifest: Data, files: [String: Data]) {
        try companion.validate()
        let failure = BrowserSupportError.invalid(L("The downloaded browser package failed verification."))
        guard let checksum = companion.packageSHA256,
              data.count <= Self.maximumArchiveBytes, SourcePackageRules.digest(data) == checksum,
              let archive = try? JSONDecoder().decode(DevelopmentPackage.self, from: data),
              archive.schemaVersion == 1, (1...128).contains(archive.files.count),
              Set(archive.files.keys.map { $0.lowercased() }).count == archive.files.count else { throw failure }
        var files: [String: Data] = [:]
        for (path, contents) in archive.files {
            try SourcePackageRules.validatePath(path)
            let kind = URL(fileURLWithPath: path).pathExtension.lowercased()
            guard ["json", "js", "css", "html", "png"].contains(kind),
                  let decoded = Data(base64Encoded: contents), decoded.count <= 512 * 1024 else { throw failure }
            files[path] = decoded
        }
        guard let manifest = files["manifest.json"],
              let object = try JSONSerialization.jsonObject(with: manifest) as? [String: Any],
              object["manifest_version"] as? Int == 3,
              (object["permissions"] as? [String])?.contains("nativeMessaging") == true,
              Self.manifestIdentifier(object, browser: companion.browser) == companion.identifier else { throw failure }
        return (checksum, manifest, files)
    }

    private func packageDirectory(toolID: String, browser: SourceCompanionBrowser, checksum: String) -> String {
        Self.supportPath + "/Packages/" + toolID + "/" + browser.rawValue + "/" + checksum
    }

    private struct DevelopmentPackage: Decodable {
        let schemaVersion: Int
        let files: [String: String]
    }

    private static func manifestFolder(_ browser: SourceCompanionBrowser) -> String? {
        switch browser {
        case .chrome: return "Library/Application Support/Google/Chrome/NativeMessagingHosts"
        case .edge: return "Library/Application Support/Microsoft Edge/NativeMessagingHosts"
        case .firefox: return "Library/Application Support/Mozilla/NativeMessagingHosts"
        case .safari: return nil
        }
    }

    private static func allowedValue(_ identifier: String, browser: SourceCompanionBrowser) -> String {
        browser == .firefox ? identifier : "chrome-extension://" + identifier + "/"
    }

    private static func isPackageDigest(_ path: String) -> Bool {
        path.utf8.count == 64 && path.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func manifestIdentifier(_ object: [String: Any], browser: SourceCompanionBrowser) -> String? {
        if browser == .firefox {
            let settings = object["browser_specific_settings"] as? [String: Any]
            return (settings?["gecko"] as? [String: Any])?["id"] as? String
        }
        guard browser == .chrome || browser == .edge, let key = object["key"] as? String,
              let decoded = Data(base64Encoded: key), (1...8192).contains(decoded.count) else { return nil }
        let alphabet = Array("abcdefghijklmnop")
        return String(SourcePackageRules.digest(decoded).prefix(32).compactMap { digit in
            digit.hexDigitValue.map { alphabet[$0] }
        })
    }
}

/// Descriptor-relative traversal rejects symlinks at every directory/file edge.
/// Atomic rename publishes each complete file while existing browser processes
/// can finish using the previous executable. No subprocess is launched here.
private final class BrowserSafeDirectory {
    private let descriptor: Int32
    private let url: URL
    init(root: URL) throws {
        url = root.standardizedFileURL
        descriptor = Darwin.open(root.path, O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Self.failure("open directory for search", at: root, code: errno) }
    }
    private init(descriptor: Int32, url: URL) { self.descriptor = descriptor; self.url = url }
    deinit { Darwin.close(descriptor) }

    private static func failure(_ operation: String, at url: URL, code: Int32? = nil, reason: String? = nil) -> BrowserSupportError {
        var message = "Browser support could not \(operation).\nPath: \(url.path)"
        if let code { message += "\nmacOS error \(code): \(String(cString: strerror(code)))" }
        if let reason { message += "\n" + reason }
        if code == EPERM || code == EACCES {
            message += "\nmacOS or folder permissions denied this access. Translation can continue without browser support; no privacy permission has been changed."
            return .accessDenied(at: url, message: message)
        }
        return .invalid(message)
    }

    private func directory(_ pieces: ArraySlice<String>, create: Bool) throws -> BrowserSafeDirectory? {
        defer { withExtendedLifetime(self) {} }
        var current = Darwin.dup(descriptor)
        guard current >= 0 else { throw Self.failure("duplicate directory handle", at: url, code: errno) }
        var currentURL = url
        defer { Darwin.close(current) }
        for piece in pieces {
            guard !piece.isEmpty, piece != ".", piece != "..", !piece.contains("/") else {
                throw Self.failure("validate directory path", at: currentURL, reason: "The directory path contains an unsafe component.")
            }
            let nextURL = currentURL.appendingPathComponent(piece, isDirectory: true)
            // Traversal needs search permission, not permission to read a
            // browser's profile directory or enumerate any of its contents.
            var next = Darwin.openat(current, piece, O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
            if next < 0, errno == ENOENT {
                if !create { return nil }
                guard Darwin.mkdirat(current, piece, 0o700) == 0 || errno == EEXIST else {
                    throw Self.failure("create directory", at: nextURL, code: errno)
                }
                next = Darwin.openat(current, piece, O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
            }
            guard next >= 0 else { throw Self.failure("open directory for search without following links", at: nextURL, code: errno) }
            Darwin.close(current); current = next
            currentURL = nextURL
        }
        let result = Darwin.dup(current)
        guard result >= 0 else { throw Self.failure("duplicate directory handle", at: currentURL, code: errno) }
        _ = fcntl(result, F_SETFD, FD_CLOEXEC)
        return BrowserSafeDirectory(descriptor: result, url: currentURL)
    }

    static func editableParent(_ url: URL, excluding managedRoots: [URL]) throws -> BrowserSafeDirectory {
        let invalid = BrowserSupportError.invalid(L("Choose a folder for editable source outside MacHelper’s managed files."))
        guard url.isFileURL, url.path.hasPrefix("/") else { throw invalid }
        let protected = managedRoots.compactMap { root -> stat? in
            var info = stat()
            return stat(root.path, &info) == 0 ? info : nil
        }
        var parts = url.standardizedFileURL.pathComponents.dropFirst()
        // Darwin supplies some user-selected paths under /var and /tmp through
        // these system aliases. Explicitly traverse the real, root-owned prefix.
        var current = try BrowserSafeDirectory(root: URL(fileURLWithPath: "/"))
        if let prefix = parts.first, ["var", "tmp"].contains(prefix),
           (try? FileManager.default.destinationOfSymbolicLink(atPath: "/" + prefix)) == "private/" + prefix {
            current = try BrowserSafeDirectory(root: URL(fileURLWithPath: "/private"))
        }
        var info = stat()
        while let piece = parts.popFirst() {
            guard let child = try current.directory([piece][...], create: false),
                  fstat(child.descriptor, &info) == 0,
                  !protected.contains(where: { $0.st_dev == info.st_dev && $0.st_ino == info.st_ino }) else { throw invalid }
            current = child
        }
        guard fstat(current.descriptor, &info) == 0, info.st_uid == geteuid() else { throw invalid }
        return current
    }

    func recognizesEditableDirectory(_ name: String, markerPath: String, marker: Data) throws -> Bool {
        guard let existing = try attributesIfPresent(name) else { return false }
        guard existing.st_mode & S_IFMT == S_IFDIR, existing.st_uid == geteuid(),
              try read(name + "/" + markerPath, maximum: 512) == marker else {
            throw BrowserSupportError.invalid(L("An unrelated folder already exists here. Choose another location for the editable source."))
        }
        return true
    }

    func publishEditableDirectory(_ name: String, files: [String: Data]) throws {
        defer { withExtendedLifetime(self) {} }
        let temporary = ".machelper-source-" + UUID().uuidString
        guard Darwin.mkdirat(descriptor, temporary, 0o700) == 0 else {
            throw Self.failure("create source folder", at: url, code: errno)
        }
        defer { try? removeDirectoryTree(temporary) }
        guard let stage = try directory([temporary][...], create: false) else {
            throw Self.failure("open source folder", at: url)
        }
        for (path, data) in files { try stage.write(data, path: path, mode: 0o600) }
        guard Darwin.renameatx_np(descriptor, temporary, descriptor, name, UInt32(RENAME_EXCL)) == 0 else {
            throw Self.failure("publish new source folder", at: url.appendingPathComponent(name), code: errno)
        }
    }

    func makePrivateDirectory(_ path: String) throws {
        defer { withExtendedLifetime(self) {} }
        let target = url.appendingPathComponent(path, isDirectory: true)
        guard let directory = try directory(path.split(separator: "/").map(String.init)[...], create: true) else {
            throw Self.failure("create private helper directory", at: target)
        }
        defer { withExtendedLifetime(directory) {} }
        var attributes = stat()
        guard fstat(directory.descriptor, &attributes) == 0 else { throw Self.failure("inspect helper directory", at: target, code: errno) }
        guard attributes.st_uid == geteuid() else {
            throw Self.failure("validate helper directory ownership", at: target, reason: "The directory must be owned by the current user.")
        }
        guard fchmod(directory.descriptor, 0o700) == 0 else { throw Self.failure("set private helper directory permissions", at: target, code: errno) }
    }

    func read(_ path: String, maximum: Int, requireUserOwner: Bool = true, executable: Bool = false) throws -> Data? {
        defer { withExtendedLifetime(self) {} }
        let pieces = path.split(separator: "/").map(String.init)
        let target = url.appendingPathComponent(path)
        guard let name = pieces.last, let parent = try directory(pieces.dropLast(), create: false) else { return nil }
        // A copied Int32 descriptor does not retain the object that owns it.
        // Keep that owner alive across native calls in optimized app builds.
        defer { withExtendedLifetime(parent) {} }
        let file = Darwin.openat(parent.descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if file < 0, errno == ENOENT { return nil }
        guard file >= 0 else { throw Self.failure("open file without following links", at: target, code: errno) }
        defer { Darwin.close(file) }
        var attributes = stat()
        guard fstat(file, &attributes) == 0 else { throw Self.failure("inspect file", at: target, code: errno) }
        guard attributes.st_mode & S_IFMT == S_IFREG else {
            throw Self.failure("validate file type", at: target, reason: "Only a regular file is permitted.")
        }
        guard !requireUserOwner || attributes.st_uid == geteuid() else {
            throw Self.failure("validate file ownership", at: target, reason: "The file must be owned by the current user.")
        }
        guard attributes.st_size >= 0, attributes.st_size <= maximum else {
            throw Self.failure("validate file size", at: target, reason: "The file exceeds the supported size limit.")
        }
        guard !executable || attributes.st_mode & 0o111 != 0 else {
            throw Self.failure("validate helper executable", at: target, reason: "The embedded helper is not executable.")
        }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 32 * 1024)
        while true {
            let count = Darwin.read(file, &buffer, min(buffer.count, maximum + 1 - result.count))
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw Self.failure("read file", at: target, code: errno) }
            if count == 0 { return result }
            result.append(contentsOf: buffer.prefix(count))
            guard result.count <= maximum else { throw Self.failure("read bounded file", at: target, reason: "The file grew beyond the supported size limit.") }
        }
    }

    func childNames(at path: String) throws -> [String] {
        let pieces = path.split(separator: "/").map(String.init)
        return try directory(pieces[...], create: false)?.childNames() ?? []
    }

    private func childNames() throws -> [String] {
        defer { withExtendedLifetime(self) {} }
        let fd = Darwin.openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.failure("open managed package directory", at: url, code: errno) }
        guard let stream = Darwin.fdopendir(fd) else {
            let code = errno
            Darwin.close(fd)
            throw Self.failure("open managed package directory stream", at: url, code: code)
        }
        defer { Darwin.closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = Darwin.readdir(stream) else {
                if errno != 0 { throw Self.failure("read managed package directory", at: url, code: errno) }
                return names
            }
            let capacity = Int(entry.pointee.d_namlen) + 1
            let name = withUnsafePointer(to: &entry.pointee.d_name) { bytes in
                bytes.withMemoryRebound(to: CChar.self, capacity: capacity) { String(validatingUTF8: $0) }
            }
            guard let name else { throw Self.failure("validate managed package entry name", at: url) }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    func removeFile(_ path: String) throws {
        let pieces = path.split(separator: "/").map(String.init)
        guard let name = pieces.last, let parent = try directory(pieces.dropLast(), create: false),
              let attributes = try parent.attributesIfPresent(name) else { return }
        guard attributes.st_uid == geteuid(), attributes.st_mode & S_IFMT == S_IFREG else {
            throw Self.failure("validate file before removal", at: parent.url.appendingPathComponent(name),
                               reason: "The file must be regular and owned by the current user.")
        }
        try parent.unlink(name, flags: 0)
    }

    func removeDirectoryTree(_ path: String) throws {
        let pieces = path.split(separator: "/").map(String.init)
        guard let name = pieces.last, let parent = try directory(pieces.dropLast(), create: false),
              let attributes = try parent.attributesIfPresent(name) else { return }
        defer { withExtendedLifetime(parent) {} }
        var parentAttributes = stat()
        guard fstat(parent.descriptor, &parentAttributes) == 0 else {
            throw Self.failure("inspect managed package parent", at: parent.url, code: errno)
        }
        try parent.removeDirectory(name, attributes: attributes, device: parentAttributes.st_dev, depth: 0)
    }

    private func removeDirectory(_ name: String, attributes: stat, device: dev_t, depth: Int) throws {
        let target = url.appendingPathComponent(name, isDirectory: true)
        guard depth <= 16, attributes.st_dev == device, attributes.st_uid == geteuid(),
              attributes.st_mode & S_IFMT == S_IFDIR else {
            throw Self.failure("validate managed package directory before removal", at: target,
                               reason: "The directory must belong to the current user and be on the same volume, without following links.")
        }
        guard let contents = try directory([name][...], create: false) else { return }
        defer { withExtendedLifetime(contents) {} }
        var opened = stat()
        guard fstat(contents.descriptor, &opened) == 0 else {
            throw Self.failure("inspect managed package directory", at: target, code: errno)
        }
        guard opened.st_dev == device, opened.st_ino == attributes.st_ino, opened.st_uid == geteuid() else {
            throw Self.failure("verify managed package directory before removal", at: target)
        }
        for child in try contents.childNames() {
            guard let entry = try contents.attributesIfPresent(child) else { continue }
            if entry.st_mode & S_IFMT == S_IFDIR {
                try contents.removeDirectory(child, attributes: entry, device: device, depth: depth + 1)
            } else {
                guard entry.st_uid == geteuid() else {
                    throw Self.failure("validate managed package entry ownership", at: target.appendingPathComponent(child))
                }
                // Unlink non-directory entries themselves. A link's target is
                // never opened or traversed.
                try contents.unlink(child, flags: 0)
            }
        }
        guard let current = try attributesIfPresent(name) else { return }
        guard current.st_dev == device, current.st_ino == opened.st_ino else {
            throw Self.failure("verify managed package directory before removal", at: target)
        }
        try unlink(name, flags: AT_REMOVEDIR)
    }

    private func attributesIfPresent(_ name: String) throws -> stat? {
        defer { withExtendedLifetime(self) {} }
        var attributes = stat()
        if fstatat(descriptor, name, &attributes, AT_SYMLINK_NOFOLLOW) == 0 { return attributes }
        if errno == ENOENT { return nil }
        throw Self.failure("inspect removal destination", at: url.appendingPathComponent(name), code: errno)
    }

    private func unlink(_ name: String, flags: Int32) throws {
        defer { withExtendedLifetime(self) {} }
        guard Darwin.unlinkat(descriptor, name, flags) == 0 || errno == ENOENT else {
            throw Self.failure("remove managed browser support", at: url.appendingPathComponent(name), code: errno)
        }
    }

    enum LinkAction { case create, remove }

    /// A store fallback can leave just these two private names. In that case
    /// removal has no external registration to inspect in Chrome's directories.
    func hasLinks(to receipt: String, besides claim: String) throws -> Bool {
        func attributes(_ path: String) throws -> stat? {
            let pieces = path.split(separator: "/").map(String.init)
            guard let name = pieces.last, let parent = try directory(pieces.dropLast(), create: false) else { return nil }
            return try parent.attributesIfPresent(name)
        }
        guard let file = try attributes(receipt), file.st_nlink > 1 else { return false }
        guard file.st_nlink == 2, let other = try attributes(claim) else { return true }
        return file.st_dev != other.st_dev || file.st_ino != other.st_ino
    }

    /// The private receipt and external registration share an inode. A same-name replacement belongs to its writer.
    func manageLink(from source: String, to destination: String, action: LinkAction) throws -> Bool {
        let src = source.split(separator: "/").map(String.init)
        let dst = destination.split(separator: "/").map(String.init)
        guard let from = try directory(src.dropLast(), create: false), let srcName = src.last,
              let to = try directory(dst.dropLast(), create: action == .create), let dstName = dst.last else { return false }
        defer { withExtendedLifetime((from, to)) {} }
        guard let original = try from.attributesIfPresent(srcName), original.st_mode & S_IFMT == S_IFREG,
              original.st_uid == geteuid() else { return false }
        if action == .create {
            if linkat(from.descriptor, srcName, to.descriptor, dstName, 0) == 0 { return true }
            guard errno == EEXIST else { throw Self.failure("register Chrome companion", at: to.url.appendingPathComponent(dstName), code: errno) }
        }
        guard let current = try to.attributesIfPresent(dstName), current.st_ino == original.st_ino,
              current.st_dev == original.st_dev else { return false }
        if action == .remove { try to.unlink(dstName, flags: 0) }
        return true
    }

    func write(_ data: Data, path: String, mode: mode_t, exclusive: Bool = false) throws {
        defer { withExtendedLifetime(self) {} }
        let pieces = path.split(separator: "/").map(String.init)
        let target = url.appendingPathComponent(path)
        guard let name = pieces.last, let parent = try directory(pieces.dropLast(), create: true) else {
            throw Self.failure("create destination directory", at: target)
        }
        defer { withExtendedLifetime(parent) {} }
        var existing = stat()
        if fstatat(parent.descriptor, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            guard existing.st_mode & S_IFMT == S_IFREG, existing.st_uid == geteuid() else {
                throw Self.failure("validate existing destination", at: target, reason: "The destination must be a regular file owned by the current user.")
            }
        } else if errno != ENOENT { throw Self.failure("inspect existing destination", at: target, code: errno) }
        let temporary = ".mac-helper-install-" + UUID().uuidString
        let file = Darwin.openat(parent.descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard file >= 0 else { throw Self.failure("create temporary destination file", at: target, code: errno) }
        defer { Darwin.close(file); _ = Darwin.unlinkat(parent.descriptor, temporary, 0) }
        var offset = 0
        while offset < data.count {
            let amount = data.withUnsafeBytes { bytes in Darwin.write(file, bytes.baseAddress!.advanced(by: offset), bytes.count - offset) }
            if amount < 0, errno == EINTR { continue }
            guard amount > 0 else { throw Self.failure("write temporary destination file", at: target, code: errno) }
            offset += amount
        }
        guard fchmod(file, mode) == 0 else { throw Self.failure("set private file permissions", at: target, code: errno) }
        guard fsync(file) == 0 else { throw Self.failure("flush temporary destination file", at: target, code: errno) }
        let flags: UInt32 = exclusive ? UInt32(RENAME_EXCL) : 0
        if Darwin.renameatx_np(parent.descriptor, temporary, parent.descriptor, name, flags) != 0 {
            if exclusive && errno == EEXIST { return }
            throw Self.failure("atomically replace destination file", at: target, code: errno)
        }
    }
}

import Darwin
import Foundation
#if !canImport(Darwin.C.removefile)
// Older SDKs export this libSystem API but omit its header from the Darwin module.
import CMacHelperRemovefile
#endif

public struct SourcePackageDiscoveryIssue: Sendable {
    public let rootURL: URL
    public let identifier: String?
    public let message: String
}

public struct SourcePackageDiscovery: Sendable {
    public let packages: [SourcePackageSnapshot]
    public let issues: [SourcePackageDiscoveryIssue]
}

public struct SourcePackageStore: @unchecked Sendable {
    private static let sourceCommitLock = NSLock()

    public static var defaultUserDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/LocalAIBaseTools/Extensions", isDirectory: true)
    }
    public let directory: URL
    private let transport: SourceDownloadTransport
    public init(directory: URL = Self.defaultUserDirectory, session: URLSession = .shared) {
        self.directory = directory; transport = SourceDownloadTransport(session: session)
    }
    public func installedURL(for identifier: String) throws -> URL {
        try SourcePackageRules.validateIdentifier(identifier)
        return directory.appendingPathComponent(identifier + ".macsource", isDirectory: true)
    }

    public static func nativeBuildCacheURL(for identifier: String, stateDirectory: URL) throws -> URL {
        try SourcePackageRules.validateIdentifier(identifier)
        return stateDirectory.appendingPathComponent("NativeBuildCache", isDirectory: true)
            .appendingPathComponent(identifier, isDirectory: true)
    }

    public static func nativePrebuiltCacheURL(for identifier: String, stateDirectory: URL) throws -> URL {
        try SourcePackageRules.validateIdentifier(identifier)
        return stateDirectory.appendingPathComponent("NativePrebuiltCache", isDirectory: true)
            .appendingPathComponent(identifier, isDirectory: true)
    }

    public func backupURLs(for identifier: String) throws -> [URL] {
        try SourcePackageRules.validateIdentifier(identifier)
        guard try managedDirectoryExists(directory) else { return [] }
        return try operationItems(in: directory, withPrefix: Self.backupPrefix(for: identifier))
    }

    public func validateRemovalDirectories(stateDirectory: URL) throws {
        _ = try managedDirectoryExists(directory)
        guard try managedDirectoryExists(stateDirectory) else { return }
        for name in ["ExtensionSettings", "SourceCache", "NativeBuildCache", "NativePrebuiltCache"] {
            _ = try managedDirectoryExists(stateDirectory.appendingPathComponent(name, isDirectory: true))
        }
    }

    public func snapshot(for identifier: String) throws -> SourcePackageSnapshot {
        let result = try SourcePackageInspector.snapshot(at: installedURL(for: identifier))
        guard result.manifest.identifier == identifier else { throw SourcePackageError.invalid("The installed source package identifier changed. Restore its original identifier.") }
        return result
    }
    public func installedPackages() throws -> [SourcePackageSnapshot] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { $0.pathExtension == "macsource" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { try SourcePackageInspector.snapshot(at: $0) }
    }

    /// An in-progress or broken edit in one package must not hide other tools.
    public func discoverInstalled() -> SourcePackageDiscovery {
        guard FileManager.default.fileExists(atPath: directory.path) else { return .init(packages: [], issues: []) }
        let candidates: [URL]
        do {
            candidates = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                .filter { $0.pathExtension == "macsource" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        } catch { return .init(packages: [], issues: [.init(rootURL: directory, identifier: nil, message: error.localizedDescription)]) }
        var packages: [SourcePackageSnapshot] = []
        var issues: [SourcePackageDiscoveryIssue] = []
        for root in candidates {
            let folderID = root.deletingPathExtension().lastPathComponent
            let identifier = (try? SourcePackageRules.validateIdentifier(folderID)) != nil ? folderID : nil
            do {
                let package = try SourcePackageInspector.snapshot(at: root)
                guard package.manifest.identifier == folderID else {
                    throw SourcePackageError.invalid("The source folder name no longer matches its extension identifier.")
                }
                packages.append(package)
            } catch { issues.append(.init(rootURL: root, identifier: identifier, message: error.localizedDescription)) }
        }
        return .init(packages: packages, issues: issues)
    }

    /// Imports an entire source tree without replacing an existing editable copy.
    public func importSource(from input: URL) throws -> SourcePackageSnapshot {
        try importSource(from: input, allowing: { _ in })
    }

    public func importSource(from input: URL, allowing check: (String) throws -> Void) throws -> SourcePackageSnapshot {
        let source = try SourcePackageInspector.snapshot(at: input)
        try check(source.manifest.identifier)
        let destination = try installedURL(for: source.manifest.identifier)
        if source.rootURL == destination.standardizedFileURL.resolvingSymlinksInPath() { return source }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw SourcePackageError.invalid("This extension already has editable source installed. Your changes were preserved; open its source folder instead.")
        }
        let stage = try createStage()
        defer { try? FileManager.default.removeItem(at: stage) }
        for path in source.fileHashes.keys.sorted() {
            let target = stage.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let original = try SourcePackageRules.containedURL(path, root: source.rootURL)
            let data = try SourcePackageRules.boundedData(original)
            guard SourcePackageRules.digest(data) == source.fileHashes[path] else {
                throw SourcePackageError.invalid("The source changed during import. Try again after saving your files.")
            }
            try data.write(to: target, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        }
        return try activate(stage: stage, destination: destination, identifier: source.manifest.identifier, hashes: source.fileHashes)
    }

    /// Enabling an unavailable tool materializes every catalog file first. An
    /// existing copy is always retained, even if upstream version/hash changed.
    public func materialize(entry: SourceCatalogEntry, baseURL: URL) async throws -> SourcePackageSnapshot {
        try entry.validate()
        let destination = try installedURL(for: entry.identifier)
        if FileManager.default.fileExists(atPath: destination.path) { return try snapshot(for: entry.identifier) }
        let stage = try createStage()
        defer { try? FileManager.default.removeItem(at: stage) }
        let candidate = try await download(entry: entry, baseURL: baseURL, to: stage)
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: destination.path) { return try snapshot(for: entry.identifier) }
        return try activate(stage: stage, destination: destination, identifier: entry.identifier, hashes: candidate.fileHashes)
    }

    /// Staging leaves the installed working folder available while the caller
    /// validates settings, reviews permissions, and prepares the new worker.
    public func stageUpdate(entry: SourceCatalogEntry, baseURL: URL) async throws -> SourcePackageSnapshot {
        try entry.validate()
        let stage = try createStage(prefix: ".source-update-")
        do {
            let candidate = try await download(entry: entry, baseURL: baseURL, to: stage)
            try writeReceipt(for: candidate)
            try Task.checkCancellation()
            return candidate
        } catch {
            try? FileManager.default.removeItem(at: stage)
            throw error
        }
    }

    public func discardStagedUpdate(_ staged: SourcePackageSnapshot) {
        guard ownsUpdateStage(staged.rootURL) else { return }
        try? FileManager.default.removeItem(at: staged.rootURL)
    }

    /// Replace the complete directory atomically and retain the previous source.
    /// `persist` must write the updated approvals atomically or throw.
    public func commitUpdate(_ staged: SourcePackageSnapshot, replacing expected: SourcePackageSnapshot,
                             persist: () throws -> Void) throws -> (snapshot: SourcePackageSnapshot, backupURL: URL) {
        Self.sourceCommitLock.lock()
        defer { Self.sourceCommitLock.unlock() }

        let identifier = staged.manifest.identifier
        let destination = try installedURL(for: identifier)
        guard ownsUpdateStage(staged.rootURL),
              expected.manifest.identifier == identifier,
              expected.rootURL.path == destination.standardizedFileURL.resolvingSymlinksInPath().path
        else { throw SourcePackageError.invalid("The update does not match this installed extension.") }
        guard SourcePackageRules.isNewerVersion(staged.manifest.version, than: expected.manifest.version) else {
            throw SourcePackageError.invalid("The catalog does not have a newer version of this extension.")
        }
        try Task.checkCancellation()
        _ = try verifiedUpdate(at: staged.rootURL, matching: staged)
        guard try snapshot(for: identifier).fingerprint == expected.fingerprint else {
            throw SourcePackageError.invalid("Installed source changed during the update. Try again after saving your files.")
        }

        // Move the candidate first so the stage path can never refer to the
        // user's previous working copy, even if rollback fails.
        let backup = directory.appendingPathComponent(Self.backupPrefix(for: identifier) + UUID().uuidString,
                                                       isDirectory: true)
        let files = FileManager.default
        try files.moveItem(at: staged.rootURL, to: backup)
        var keepBackup = false
        defer { if !keepBackup { try? files.removeItem(at: backup) } }
        try swapSource(backup, destination)
        keepBackup = true
        do {
            let previous = try SourcePackageInspector.snapshot(at: backup)
            guard previous.fingerprint == expected.fingerprint else {
                throw SourcePackageError.invalid("Installed source changed during the update. Try again after saving your files.")
            }
            let installed = try verifiedUpdate(at: destination, matching: staged)
            try persist()
            return (installed, previous.rootURL)
        } catch {
            do {
                try swapSource(backup, destination)
                keepBackup = false
            } catch {
                throw SourcePackageError.invalid("The previous source could not be restored automatically. Its backup is at \(backup.path).")
            }
            throw error
        }
    }

    /// Remove one installed source and its attributable state after the caller
    /// stops its workers and waits for any in-flight source or cache writes.
    /// `persist` atomically clears the extension's enablement and grants.
    /// Returns the paths of any staged items that could not be purged after commit.
    public func uninstall(identifier: String, stateDirectory: URL, persist: () throws -> Void) throws -> [String] {
        Self.sourceCommitLock.lock()
        defer { Self.sourceCommitLock.unlock() }

        let installed = try installedURL(for: identifier)
        let stagePrefix = ".source-removal-" + identifier + "-"
        let purgePrefix = ".source-purge-" + identifier + "-"
        let stateURLs = try stateArtifacts(for: identifier, in: stateDirectory)
        var candidates = try backupURLs(for: identifier) + stateURLs
        var roots = Set(stateURLs.map { $0.deletingLastPathComponent() })
        if try managedDirectoryExists(directory) {
            candidates.append(installed)
            roots.insert(directory)
        }
        let priorPurges = try roots.flatMap { try operationItems(in: $0, withPrefix: purgePrefix) }

        var staged: [(original: URL, pending: URL)] = []
        do {
            for original in candidates where try itemExists(at: original) {
                // Stage beside each original to keep the move on the same
                // volume, including when source and state have separate roots.
                let pending = original.deletingLastPathComponent()
                    .appendingPathComponent(stagePrefix + UUID().uuidString)
                try moveExclusively(from: original, to: pending)
                staged.append((original, pending))
            }
            try persist()
        } catch {
            var leftovers: [String] = []
            for item in staged.reversed() {
                do { try moveExclusively(from: item.pending, to: item.original) }
                catch { leftovers.append(item.pending.path) }
            }
            if !leftovers.isEmpty {
                throw SourcePackageError.invalid(L("Some extension files could not be restored automatically. They remain at %@.",
                                                   leftovers.joined(separator: "\n")))
            }
            throw error
        }
        let leftovers = staged.compactMap { item -> String? in
            let committed = item.pending.deletingLastPathComponent()
                .appendingPathComponent(purgePrefix + UUID().uuidString)
            // Only post-commit items get the name recognized by disk retries.
            // A failed rollback leaves its own recoverable staging path.
            do {
                try moveExclusively(from: item.pending, to: committed)
                return purge(committed)
            } catch {
                return purge(item.pending)
            }
        }
        return (leftovers + priorPurges.compactMap { purge($0) }).sorted()
    }

    private static func backupPrefix(for identifier: String) -> String {
        ".source-backup-" + identifier + "-"
    }

    private func stateArtifacts(for identifier: String, in root: URL) throws -> [URL] {
        guard try managedDirectoryExists(root) else { return [] }
        let settings = root.appendingPathComponent("ExtensionSettings", isDirectory: true)
            .appendingPathComponent(identifier, isDirectory: true)
        let lastGood = root.appendingPathComponent("SourceCache", isDirectory: true)
            .appendingPathComponent(identifier + ".macsource", isDirectory: true)
        return try [settings, lastGood, Self.nativeBuildCacheURL(for: identifier, stateDirectory: root),
                    Self.nativePrebuiltCacheURL(for: identifier, stateDirectory: root)]
            .filter { try managedDirectoryExists($0.deletingLastPathComponent()) }
    }

    private func operationItems(in directory: URL, withPrefix prefix: String) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter {
                let name = $0.lastPathComponent
                return name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
            }
    }

    private func purge(_ url: URL) -> String? {
        do {
            let parent = try openRemovalParent(of: url)
            defer { close(parent) }
            let name = url.lastPathComponent
            // Remove links themselves and keep traversal on this volume.
            guard removefileat(parent, name, nil, UInt32(REMOVEFILE_RECURSIVE)) == 0 || errno == ENOENT else {
                return url.path
            }
            var remaining = stat()
            return Darwin.fstatat(parent, name, &remaining, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT ? nil : url.path
        } catch {
            return url.path
        }
    }

    private func managedDirectoryExists(_ url: URL) throws -> Bool {
        guard let descriptor = try openManagedDirectory(at: url) else { return false }
        close(descriptor)
        return true
    }

    private func itemExists(at url: URL) throws -> Bool {
        guard let parent = try openManagedDirectory(at: url.deletingLastPathComponent()) else { return false }
        defer { close(parent) }
        var info = stat()
        if Darwin.fstatat(parent, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        if errno == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private func moveExclusively(from source: URL, to destination: URL) throws {
        let parent = try openRemovalParent(of: source)
        defer { close(parent) }
        guard Darwin.renameatx_np(parent, source.lastPathComponent, parent, destination.lastPathComponent,
                                 UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func openRemovalParent(of url: URL) throws -> Int32 {
        guard let descriptor = try openManagedDirectory(at: url.deletingLastPathComponent()) else {
            throw POSIXError(.ENOENT)
        }
        return descriptor
    }

    private func openManagedDirectory(at url: URL) throws -> Int32? {
        let path = url.standardizedFileURL.pathComponents
        guard url.isFileURL, path.first == "/" else {
            throw SourcePackageError.invalid(L("MacHelper could not verify a managed extension folder."))
        }
        var components = Array(path.dropFirst())
        // macOS supplies temporary directories through /var and /tmp. Open
        // their fixed /private counterparts without following arbitrary links.
        if let first = components.first, first == "var" || first == "tmp" || first == "etc" {
            components.insert("private", at: 0)
        }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var descriptor = Darwin.open("/", flags)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        for component in components {
            let child = Darwin.openat(descriptor, component, flags)
            let code = errno
            close(descriptor)
            if child < 0 {
                if code == ENOENT { return nil }
                if code == ENOTDIR || code == ELOOP {
                    throw SourcePackageError.invalid(L("MacHelper could not verify a managed extension folder."))
                }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            descriptor = child
        }
        return descriptor
    }

    private func ownsUpdateStage(_ root: URL) -> Bool {
        let prefix = ".source-update-"
        return root.deletingLastPathComponent().path == directory.standardizedFileURL.resolvingSymlinksInPath().path
            && root.lastPathComponent.hasPrefix(prefix)
            && UUID(uuidString: String(root.lastPathComponent.dropFirst(prefix.count))) != nil
    }

    private func verifiedUpdate(at root: URL, matching staged: SourcePackageSnapshot) throws -> SourcePackageSnapshot {
        let candidate = try SourcePackageInspector.snapshot(at: root)
        let receiptURL = root.appendingPathComponent(SourcePackageRules.receiptName)
        let receipt = try JSONDecoder().decode(SourcePackageReceipt.self,
            from: SourcePackageRules.boundedData(receiptURL, maximum: 128 * 1024))
        guard candidate.manifest.identifier == staged.manifest.identifier,
              candidate.fingerprint == staged.fingerprint,
              receipt.identifier == candidate.manifest.identifier,
              receipt.version == candidate.manifest.version,
              receipt.hashes == candidate.fileHashes
        else { throw SourcePackageError.invalid("The downloaded update changed before it could be installed.") }
        return candidate
    }

    private func swapSource(_ first: URL, _ second: URL) throws {
        guard Darwin.renamex_np(first.path, second.path, UInt32(RENAME_SWAP)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private func download(entry: SourceCatalogEntry, baseURL: URL, to stage: URL) async throws -> SourcePackageSnapshot {
        var hashes: [String: String] = [:]
        var total = 0
        for file in entry.files {
            try Task.checkCancellation()
            let data = try await transport.readSourceFile(file, relativeTo: baseURL, maximumBytes: SourcePackageRules.maximumFileBytes)
            total += data.count
            guard total <= SourcePackageRules.maximumPackageBytes else {
                throw SourcePackageError.invalid("The source package is too large.")
            }
            let target = stage.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: target, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            hashes[file.path] = file.sha256.lowercased()
        }
        let candidate = try SourcePackageInspector.snapshot(at: stage)
        guard candidate.manifest.identifier == entry.identifier, candidate.manifest.version == entry.version,
              candidate.manifest.displayName == entry.displayName, candidate.manifest.summary == entry.summary,
              candidate.fileHashes == hashes else { throw SourcePackageError.invalid("The downloaded source manifest does not match its catalog entry.") }
        try Task.checkCancellation()
        return candidate
    }

    private func createStage(prefix: String = ".source-install-") throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stage = directory.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return stage
    }
    private func activate(stage: URL, destination: URL, identifier: String, hashes: [String: String]) throws -> SourcePackageSnapshot {
        Self.sourceCommitLock.lock()
        defer { Self.sourceCommitLock.unlock() }

        let candidate = try SourcePackageInspector.snapshot(at: stage)
        guard candidate.manifest.identifier == identifier, candidate.fileHashes == hashes else {
            throw SourcePackageError.invalid("The source package changed during installation.")
        }
        try writeReceipt(for: candidate)
        try FileManager.default.moveItem(at: stage, to: destination)
        return try SourcePackageInspector.snapshot(at: destination)
    }

    private func writeReceipt(for snapshot: SourcePackageSnapshot) throws {
        let receipt = SourcePackageReceipt(identifier: snapshot.manifest.identifier, version: snapshot.manifest.version,
                                           hashes: snapshot.fileHashes)
        let url = snapshot.rootURL.appendingPathComponent(SourcePackageRules.receiptName)
        try JSONEncoder().encode(receipt).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

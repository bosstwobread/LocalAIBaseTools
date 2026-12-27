import AppKit
import Darwin
import Foundation
import MacHelper

/// Exercises the actual offscreen list controls with isolated extension state.
/// It never observes other apps or opens source folders in an external editor.
@MainActor
enum ExtensionListVerification {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run() async -> Int32 {
        var manager: SourceExtensionManager?
        var workers: [Int32] = []
        var checks: [String] = []
        let hostPID = getpid()
        do {
            func option(_ key: String) throws -> String {
                guard let index = CommandLine.arguments.firstIndex(of: key),
                      CommandLine.arguments.indices.contains(index + 1) else {
                    throw Failure(message: "Missing list verification argument: " + key)
                }
                return CommandLine.arguments[index + 1]
            }
            let root = URL(fileURLWithPath: try option("--workspace-root"), isDirectory: true)
                .standardizedFileURL.resolvingSymlinksInPath()
            try check((try? String(contentsOf: root.appendingPathComponent(".mac-helper-list-verification"), encoding: .utf8)) == "isolated-list-workspace\n",
                      "Refusing an unmarked list verification workspace.")
            let state = root.appendingPathComponent("state"), sources = root.appendingPathComponent("extensions")
            try check(!FileManager.default.fileExists(atPath: state.path) && !FileManager.default.fileExists(atPath: sources.path),
                      "List verification state must start empty.")
            let worker = URL(fileURLWithPath: try option("--worker"))
            let helper = URL(fileURLWithPath: try option("--helper"))
            try check(FileManager.default.isExecutableFile(atPath: worker.path) && FileManager.default.isExecutableFile(atPath: helper.path),
                      "List verification executables are missing.")
            let catalogID = "com.example.list-catalog-only"
            let catalog = root.appendingPathComponent("catalog.json")
            let entry = SourceCatalogEntry(identifier: catalogID, displayName: "Z Catalog fixture", version: "1.0.0",
                summary: "Metadata-only test tool", files: [.init(path: "extension.json", url: "never-downloaded.json",
                    sha256: String(repeating: "0", count: 64), size: 0)])
            try JSONEncoder().encode(SourceCatalog(extensions: [entry])).write(to: catalog)
            let current = SourceExtensionManager(workerExecutableURL: worker, helperExecutableURL: helper,
                initialCatalogURL: catalog, stateDirectory: state, sourceDirectory: sources, headless: false,
                testTransform: { _ in throw Failure(message: "The list verification must never request AI.") },
                companionSocketDirectory: root.appendingPathComponent("sockets"), browserHomeDirectory: root.appendingPathComponent("User"))
            manager = current
            await current.start()
            let a = "com.example.list-a", b = "com.example.list-b", c = "com.example.list-c"
            let native = "com.example.list-native"
            for (id, name) in [(a, "A fixture"), (b, "B fixture"), (c, "C fixture")] {
                let author = root.appendingPathComponent("authors/" + id)
                try writePackage(id: id, name: name, native: false, localized: id == b, to: author)
                try await current.importSource(from: author)
            }
            try await current.setEnabled(true, for: a)
            try await current.setEnabled(true, for: c)
            let initialA = try pid(current, a), stableC = try pid(current, c)
            workers += [initialA, stableC]
            var opened: [[URL]] = []
            var reviewedUpdates: [SourceExtensionUpdatePreview] = []
            var approveUpdate = false
            var approveRemoval = false
            var removalReviews: [NSAlert] = []
            var sourceChoice: NSApplication.ModalResponse = .alertThirdButtonReturn
            var sourceChoices: [[String]] = []
            let applications = root.appendingPathComponent("Applications", isDirectory: true)
            let userApplications = root.appendingPathComponent("User/Applications", isDirectory: true)
            let chrome = applications.appendingPathComponent("Google Chrome.app")
            let edge = userApplications.appendingPathComponent("Browsers/Microsoft Edge.app")
            let missingEdge = applications.appendingPathComponent("Old Microsoft Edge.app")
            let foreignBundle = applications.appendingPathComponent("Example.app")
            let updaterCopy = root.appendingPathComponent("User/Library/Application Support/Microsoft/EdgeUpdater/apps/Microsoft Edge.app")
            let stagingCopy = root.appendingPathComponent("Applications Backup/Microsoft Edge.app")
            let nestedCopy = applications.appendingPathComponent("Setup.app/Contents/Resources/Microsoft Edge.app")
            let chromeID = SourceCompanionBrowser.chrome.appBundleIdentifier
            let edgeID = SourceCompanionBrowser.edge.appBundleIdentifier
            try writeBrowser(chrome, identifier: chromeID)
            try writeBrowser(foreignBundle, identifier: "com.example.not-edge")
            for copy in [updaterCopy, stagingCopy, nestedCopy] {
                try writeBrowser(copy, identifier: edgeID)
            }
            var registeredBrowsers = [chromeID: [chrome], edgeID: [updaterCopy, stagingCopy, nestedCopy, missingEdge, foreignBundle]]
            var runningBrowsers: [String: [URL]] = [:]
            let discovered = BrowserCompanionDiscovery(applicationDirectories: [applications, userApplications],
                registeredApplications: { registeredBrowsers[$0] ?? [] }, runningApplications: { runningBrowsers[$0] ?? [] })
            var detectionChanges = 0
            discovered.onChange = { detectionChanges += 1 }
            try check(discovered.applications == [.chrome: chrome], "An updater, staging, missing, or unrelated bundle was detected as installed.")
            discovered.refresh(launched: .edge, at: foreignBundle)
            try check(discovered.applications[.edge] == nil && detectionChanges == 0, "A launch with a mismatched bundle was accepted.")
            try writeBrowser(edge, identifier: edgeID)
            registeredBrowsers[edgeID]?.append(edge)
            discovered.refresh(launched: .edge, at: edge)
            try check(discovered.applications[.edge] == edge && detectionChanges == 1,
                      "A browser installed and launched later did not replace unrelated registrations.")
            discovered.refresh(launched: .edge, at: edge)
            discovered.refresh()
            try check(detectionChanges == 1, "Activating the same browser repeated setup.")
            let movedEdge = root.appendingPathComponent("Microsoft Edge.app")
            try FileManager.default.moveItem(at: edge, to: movedEdge)
            discovered.refresh()
            try check(discovered.applications[.edge] == nil && detectionChanges == 2,
                      "A removed browser remained available while Launch Services still listed it.")
            discovered.refresh(launched: .edge, at: movedEdge)
            try check(discovered.applications[.edge] == movedEdge && detectionChanges == 3,
                      "A valid browser launched outside Applications did not become available.")
            runningBrowsers[edgeID] = [movedEdge]
            discovered.refresh()
            try check(detectionChanges == 3, "Refreshing a browser that stayed running repeated setup.")
            runningBrowsers[edgeID] = nil
            discovered.refresh()
            try check(discovered.applications[.edge] == nil && detectionChanges == 4,
                      "A non-installed browser remained available after it stopped running.")
            checks.append("browser setup rejects updater, staged and stale registrations, detects later installs and running browsers, and avoids duplicate changes")
            let controller = ExtensionsViewController(manager: current, sourceFolderOpener: { urls, completion in
                opened.append(urls)
                completion(nil)
            }, sourceUpdateReviewer: { preview in
                reviewedUpdates.append(preview)
                return approveUpdate
            }, removalReviewer: { alert in
                removalReviews.append(alert)
                return approveRemoval
            }, browserDiscovery: discovered, sourceChoiceReviewer: { alert in
                sourceChoices.append(alert.buttons.map(\.title))
                return sourceChoice
            })
            controller.loadViewIfNeeded()
            controller.view.frame = NSRect(x: 0, y: 0, width: 820, height: 700)
            controller.view.layoutSubtreeIfNeeded()
            try check(try field("batch-selection-count", in: controller).stringValue == "0 selected", "New tools were selected automatically.")
            try check(current.tools.contains { $0.id == catalogID && $0.sourceURL == nil }, "Missing catalog metadata fixture.")
            try check(find("source-tool-" + catalogID, in: controller.view) == nil &&
                      find("select-extension-" + catalogID, in: controller.view) == nil,
                      "A catalog-only tool appeared in the installed list.")
            try check(!labelValues(in: controller.view).contains { $0.hasPrefix("Create or customize JavaScript and native Swift tools") },
                      "The Extensions overview still displays the authoring paragraph.")
            checks.append("Extensions shows installed tools and excludes catalog-only entries")
            for id in ["batch-reload", "batch-edit-source", "batch-enable", "batch-disable", "batch-remove"] {
                try check(!(try button(id, in: controller)).isEnabled, "A batch action was enabled without a selection.")
            }

            let disableButton = try button("batch-disable", in: controller)
            let removeButton = try button("batch-remove", in: controller)
            try check((disableButton.superview as? NSStackView)?.arrangedSubviews.suffix(2).elementsEqual([disableButton, removeButton]) == true,
                      "Remove does not follow Disable in the list toolbar.")

            let enabledCard = try button("source-tool-" + a, in: controller)
            let disabledCard = try button("source-tool-" + b, in: controller)
            try check(labelValues(in: enabledCard).contains("Enabled") && labelValues(in: disabledCard).contains("Disabled") &&
                      enabledCard.accessibilityLabel()?.contains(", Enabled.") == true &&
                      disabledCard.accessibilityLabel()?.contains(", Disabled.") == true,
                      "The installed badges did not reflect enablement.")
            try check(Darwin.kill(initialA, SIGTERM) == 0, "Could not stop the disposable fixture worker.")
            try await eventually("The stopped worker did not clear its running state.", timeout: 5) {
                current.tools.contains { $0.id == a && $0.isEnabled && !$0.isRunning }
            }
            controller.refreshDisplay()
            try check(try button("source-tool-" + a, in: controller) === enabledCard,
                      "A worker exit changed the enabled card.")
            let resumed = try await current.performCommand(for: a, text: "worker recovery fixture")
            let resumedA = try pid(current, a); workers.append(resumedA)
            try check(resumed.text == "worker recovery fixture" && resumedA != initialA &&
                      (try button("source-tool-" + a, in: controller)) === enabledCard,
                      "A request did not restore the worker or changed the enabled card.")
            controller.selectTool(a)
            try await drain(controller)
            try check(!labelValues(in: controller.view).contains("Running · watching local source for changes."),
                      "The extension details still show a routine worker-running label.")
            controller.showOverview()
            try await drain(controller)
            checks.append("Enabled and Disabled badges reflect the saved setting through worker exit and on-demand restart")

            try await select([a, b], manager: current, controller: controller)
            try check(try button("batch-select-all", in: controller).state == .mixed, "Partial selection was not reflected by Select All.")
            try await click("batch-reload", in: controller)
            let reloadedA = try pid(current, a); workers.append(reloadedA)
            try check(reloadedA != resumedA && current.workerPID(for: b) == nil && current.workerPID(for: c) == stableC,
                      "Batch reload enabled a disabled tool or touched an unselected worker.")
            try check(!(current.tools.first { $0.id == b }?.isEnabled ?? true), "Disabled reload changed enablement.")
            checks.append("real list selection reloads only enabled selected tools and leaves unselected workers unchanged")

            try await click("batch-enable", in: controller)
            let firstB = try pid(current, b); workers.append(firstB)
            try check(current.workerPID(for: a) == reloadedA && current.workerPID(for: c) == stableC,
                      "Batch enable restarted a tool already enabled.")
            try await click("batch-edit-source", in: controller)
            let expectedPaths = Set([current.sourceURL(for: a), current.sourceURL(for: b)].compactMap { $0?.path })
            try check(opened.count == 1 && Set(opened[0].map(\.path)) == expectedPaths,
                      "Batch Edit Source did not pass exactly the selected installed folders.")
            checks.append("batch enable skips enabled tools and Edit Source opens every selected folder through the shared opener")

            current.onChange?()
            controller.selectTool(a)
            try await drain(controller)
            controller.showOverview()
            try await drain(controller)
            try check(try button("select-extension-" + a, in: controller).state == .on &&
                      button("select-extension-" + b, in: controller).state == .on &&
                      field("batch-selection-count", in: controller).stringValue == "2 selected",
                      "Refresh or detail navigation lost the batch selection.")
            try await click("batch-select-all", in: controller)
            try check(try button("batch-select-all", in: controller).state == .on &&
                      field("batch-selection-count", in: controller).stringValue == "3 selected",
                      "Select All did not select exactly the installed tools.")
            try await click("batch-select-all", in: controller)
            try check(try field("batch-selection-count", in: controller).stringValue == "0 selected",
                      "Select All did not clear the installed selection.")
            try await select([a, b], manager: current, controller: controller)
            checks.append("checkboxes survive status refresh and detail navigation; Select All supports mixed state and excludes catalog tools")

            guard let installedA = current.sourceURL(for: a) else { throw Failure(message: "Fixture A source disappeared.") }
            try Data("Deliberately invalid JavaScript !!!\n".utf8).write(to: installedA.appendingPathComponent("main.js"), options: [.atomic])
            try await eventually("Invalid fixture did not report its watcher reload failure.") {
                current.tools.first { $0.id == a }?.error != nil
            }
            try check(current.workerPID(for: a) == reloadedA, "Watcher failure replaced the working fixture.")
            let failedCard = try button("source-tool-" + a, in: controller)
            try check(labelValues(in: failedCard).contains("Enabled") &&
                      failedCard.toolTip == current.tools.first(where: { $0.id == a })?.error,
                      "A reload error replaced the enabled badge or hid the diagnostic.")
            try await click("batch-reload", in: controller)
            let secondB = try pid(current, b); workers.append(secondB)
            try check(current.workerPID(for: a) == reloadedA && secondB != firstB && current.workerPID(for: c) == stableC,
                      "A failing batch item prevented another reload or touched an unselected worker.")
            let failureSummary = try field("extension-overview-message", in: controller).stringValue
            try check(failureSummary.contains("1 failed") && failureSummary.contains("Reloaded 1"),
                      "Batch summary did not distinguish the failed and successful items.")
            checks.append("one failed reload keeps its working process while later selected tools reload and report individual results")

            try await click("batch-disable", in: controller)
            try check(current.workerPID(for: a) == nil && current.workerPID(for: b) == nil && current.workerPID(for: c) == stableC,
                      "Batch disable touched an unselected tool or left selected workers running.")
            try check(try !button("batch-reload", in: controller).isEnabled && !button("batch-disable", in: controller).isEnabled,
                      "Disabled selections retained reload/disable actions.")
            checks.append("batch disable stops selected workers and updates list action eligibility")

            let nativeAuthor = root.appendingPathComponent("authors/" + native)
            try writePackage(id: native, name: "A Native fixture", native: true, to: nativeAuthor)
            try await current.importSource(from: nativeAuthor)
            controller.refreshDisplay()
            try check(try button("select-extension-" + native, in: controller).state == .off,
                      "A newly installed extension joined the selection automatically.")
            var nativeApprovals = 0
            current.onApproveNativeExecution = { manifest in
                if manifest.identifier == native { nativeApprovals += 1 }
                return false
            }
            try await select([native, b], manager: current, controller: controller)
            try await click("batch-enable", in: controller)
            workers.append(try pid(current, b))
            try check(nativeApprovals == 1 && current.workerPID(for: native) == nil && current.requiresNativeApproval(for: native) &&
                      current.workerPID(for: c) == stableC && current.workerPID(for: a) == nil,
                      "Cancelled native approval was bypassed or affected unrelated tools.")
            try check(!FileManager.default.fileExists(atPath: state.appendingPathComponent("NativeBuildCache").path),
                      "Cancelling native approval compiled code.")
            let cancellationSummary = try field("extension-overview-message", in: controller).stringValue
            try check(cancellationSummary.contains("1 cancelled") && cancellationSummary.contains("Enabled 1"),
                      "Native cancellation prevented the next selected extension from enabling.")
            checks.append("cancelled native approval never builds or runs native code and does not block another selected enable")

            // An external extension owns these labels, including an English
            // override. A resource-only edit must refresh its already-open form
            // from the running generation rather than stale prepared settings.
            try await current.updateSetting("choice", value: "two", for: b)
            let beforeLocalizedReload = try pid(current, b); workers.append(beforeLocalizedReload)
            controller.selectTool(b)
            try await drain(controller)
            guard let installedB = current.sourceURL(for: b) else { throw Failure(message: "Fixture B source disappeared.") }
            let settingsFile = state.appendingPathComponent("ExtensionSettings/" + b + "/settings.json")
            let settingsBytes = try Data(contentsOf: settingsFile)
            let promptFile = installedB.appendingPathComponent("prompts/fixture.txt")
            let promptBytes = try Data(contentsOf: promptFile)
            let sourceBytes = try Data(contentsOf: installedB.appendingPathComponent("main.js"))
            try check(labelValues(in: controller.view).contains("Initial localized setting") &&
                      labelValues(in: controller.view).contains("Initial localized prompt"),
                      "Extension-owned localization did not render schema or prompt labels.")
            guard let initialPopup = popup(label: "Initial localized setting", in: controller.view) else {
                throw Failure(message: "The localized settings control was not accessible by its extension-owned label.")
            }
            try check(initialPopup.itemTitles == ["Initial first option", "Initial second option"] &&
                      initialPopup.selectedItem?.representedObject as? String == "two",
                      "Extension-owned option labels changed the stored option identity.")
            let beforeReloadCount = current.tools.first { $0.id == b }?.reloadCount ?? 0
            try writeLocalizations(to: installedB, updated: true)
            try await eventually("Edited extension labels did not hot reload into the open form.") {
                controller.refreshDisplay()
                return (current.tools.first { $0.id == b }?.reloadCount ?? 0) > beforeReloadCount &&
                    labelValues(in: controller.view).contains("Updated localized setting") &&
                    labelValues(in: controller.view).contains("Updated localized prompt")
            }
            let afterLocalizedReload = try pid(current, b); workers.append(afterLocalizedReload)
            guard let updatedPopup = popup(label: "Updated localized setting", in: controller.view) else {
                throw Failure(message: "The open settings control retained its stale localized label after reload.")
            }
            try check(afterLocalizedReload != beforeLocalizedReload && current.workerPID(for: c) == stableC &&
                      current.workerPID(for: a) == nil && current.workerPID(for: native) == nil,
                      "A localization resource edit failed to replace its own worker or touched another tool.")
            try check(updatedPopup.itemTitles == ["Updated first option", "Updated second option"] &&
                      updatedPopup.selectedItem?.representedObject as? String == "two" &&
                      current.settings(for: b)["choice"] as? String == "two",
                      "Reloaded translated labels reset a stored setting or its selected option identity.")
            try check(try Data(contentsOf: settingsFile) == settingsBytes &&
                      Data(contentsOf: promptFile) == promptBytes &&
                      Data(contentsOf: installedB.appendingPathComponent("main.js")) == sourceBytes,
                      "Localizing interface labels rewrote settings, a source prompt, or command code.")
            let unchangedCommand = try await current.performCommand(for: b, text: "localization fixture input")
            try check(unchangedCommand.text == "localization fixture input" &&
                      (try current.promptValue("sourcePrompt", for: b)) == String(decoding: promptBytes, as: UTF8.self),
                      "Localizing the form changed command execution or the original source prompt.")
            checks.append("extension-owned schema and option labels hot reload in the open form while settings, prompt bytes, command behavior, and other workers remain unchanged")

            let updateCatalog = root.appendingPathComponent("update-catalog.json")
            let originalSource = try SourcePackageInspector.snapshot(at: installedB)
            try writeUpdate(b, version: "1.0.0", root: root, catalog: updateCatalog)
            try await current.addCatalog(from: updateCatalog)
            try check(try button("update-current-extension", in: controller).isHidden, "A matching version offered an update.")
            controller.showOverview()
            try await drain(controller)
            // Show the one-line update status for both measurements so the scrollbar takes the same space.
            try await click("check-for-extension-updates", in: controller)
            try check(find("update-extension-" + b, in: controller.view) == nil, "A matching version showed an update icon.")
            controller.view.layoutSubtreeIfNeeded()
            let originalCardSize = try button("source-tool-" + b, in: controller).bounds.size

            try writeUpdate(b, version: "2.0.0", root: root, catalog: updateCatalog,
                            script: "MacHelper.define({commands:{greet(input){return {text:'Updated '+input.text};}}});\n")
            try await click("check-for-extension-updates", in: controller)
            controller.view.layoutSubtreeIfNeeded()
            let updateIcon = try button("update-extension-" + b, in: controller)
            let updatedCard = try button("source-tool-" + b, in: controller)
            try check(updateIcon.isEnabled && updateIcon.image != nil && updateIcon.title.isEmpty &&
                      updateIcon.toolTip == "Version 2.0.0 available" &&
                      find("update-extension-" + c, in: controller.view) == nil,
                      "A newer release did not show the matching icon and version tooltip.")
            guard let container = updatedCard.superview, let row = container.superview else {
                throw Failure(message: "The updated card is missing its list row.")
            }
            let iconCenter = updateIcon.convert(NSPoint(x: updateIcon.bounds.midX, y: updateIcon.bounds.midY), to: row)
            let cardCenter = updatedCard.convert(NSPoint(x: updatedCard.bounds.midX, y: updatedCard.bounds.midY), to: row)
            try check(originalCardSize.width > 0 && originalCardSize.height > 0 && updatedCard.bounds.size == originalCardSize &&
                      updateIcon.superview === container && updatedCard.frame.contains(updateIcon.frame) &&
                      updateIcon.frame.midX > updatedCard.frame.midX && updateIcon.frame.midY > updatedCard.frame.midY &&
                      container.hitTest(iconCenter) === updateIcon && container.hitTest(cardCenter) === updatedCard,
                      "The update icon changed the card size or interfered with the card's own action.")
            controller.selectTool(b)
            try await drain(controller)
            let detailUpdate = try button("update-current-extension", in: controller)
            try check(!detailUpdate.isHidden && detailUpdate.isEnabled, "A newer release did not show the detail Update button.")
            try await click("update-current-extension", in: controller)
            try check(reviewedUpdates.count == 1 && reviewedUpdates[0].currentVersion == "1.0.0" &&
                      reviewedUpdates[0].manifest.version == "2.0.0" && reviewedUpdates[0].isLocallyModified &&
                      current.workerPID(for: b) == afterLocalizedReload,
                      "Update review omitted the local edits or versions, or cancellation restarted the worker.")
            try check((try SourcePackageInspector.snapshot(at: installedB)).fingerprint == originalSource.fingerprint,
                      "Cancelling the update changed the installed source.")
            approveUpdate = true
            controller.showOverview()
            try await drain(controller)
            try await click("update-extension-" + b, in: controller)
            let updatedPID = try pid(current, b); workers.append(updatedPID)
            let updatedSource = try SourcePackageInspector.snapshot(at: installedB)
            let backupFolders = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".source-backup-" + b + "-") }
            try check(backupFolders.count == 1, "Updating did not keep exactly one backup for the previous copy.")
            let backedUpSource = try SourcePackageInspector.snapshot(at: backupFolders[0])
            let updatedResult = try await current.performCommand(for: b, text: "fixture input")
            try check(reviewedUpdates.count == 2 && updatedPID != afterLocalizedReload && current.workerPID(for: c) == stableC &&
                      backedUpSource.fingerprint == originalSource.fingerprint &&
                      updatedSource.manifest.version == "2.0.0" &&
                      (try Data(contentsOf: settingsFile)) == settingsBytes && updatedResult.text == "Updated fixture input",
                      "Updating did not preserve the previous source/settings or activate only the intended worker.")
            controller.selectTool(b)
            try await drain(controller)
            try check(try button("update-current-extension", in: controller).isHidden, "The installed release still offered an update.")
            controller.showOverview()
            try await drain(controller)
            try check(find("update-extension-" + b, in: controller.view) == nil, "The list retained Update after installation.")
            checks.append("the installed list and detail show Update only for a newer catalog version, and updating backs up edited source while retaining settings")

            try writeUpdate(b, version: "3.0.0", root: root, catalog: updateCatalog, script: "Deliberately invalid JavaScript !!!\n")
            try await click("check-for-extension-updates", in: controller)
            try await click("update-extension-" + b, in: controller)
            let sourceAfterFailure = try SourcePackageInspector.snapshot(at: installedB)
            let resultAfterFailure = try await current.performCommand(for: b, text: "fixture input")
            try check(reviewedUpdates.count == 3 && reviewedUpdates[2].manifest.version == "3.0.0" &&
                      (try field("extension-overview-message", in: controller)).stringValue.hasPrefix("Extension error:") &&
                      current.workerPID(for: b) == updatedPID &&
                      sourceAfterFailure.fingerprint == updatedSource.fingerprint &&
                      resultAfterFailure.text == updatedResult.text,
                      "A broken release replaced the last working source or worker.")
            checks.append("a broken newer release leaves the current source and active worker intact")

            let companionID = "com.example.list-companion"
            let companionAuthor = root.appendingPathComponent("authors/" + companionID)
            let browserID = String(repeating: "a", count: 32)
            let chromeCompanion = SourceBrowserCompanion(browser: .chrome, identifier: browserID,
                storeURL: "https://chromewebstore.google.com/detail/" + browserID,
                packageURL: "https://raw.githubusercontent.com/example/tools/" + String(repeating: "a", count: 40) + "/chrome.json",
                packageSHA256: String(repeating: "0", count: 64))
            try writePackage(id: companionID, name: "Browser fixture", native: false,
                             companion: SourceCompanion(browsers: [
                                chromeCompanion,
                                .init(browser: .edge, identifier: browserID),
                                .init(browser: .firefox, identifier: "list-fixture@example.com"),
                                .init(browser: .safari, identifier: "com.example.safari-list-fixture")
                             ]), to: companionAuthor)
            try await current.importSource(from: companionAuthor)
            var companionApprovals = 0
            current.onApproveCompanion = { manifest, _ in
                guard manifest.identifier == companionID else { return false }
                companionApprovals += 1
                return true
            }
            try await current.setEnabled(true, for: companionID)
            workers.append(try pid(current, companionID))
            controller.selectTool(companionID)
            try await drain(controller)
            guard let rows = find("browser-companions", in: controller.view),
                  let form = find("extension-settings-form", in: controller.view),
                  let stack = rows.superview as? NSStackView,
                  let browserIndex = stack.arrangedSubviews.firstIndex(of: rows),
                  let formIndex = stack.arrangedSubviews.firstIndex(of: form),
                  let installed = current.sourceURL(for: companionID) else {
                throw Failure(message: "The companion settings are missing from the tool detail.")
            }
            let manifest = try SourcePackageInspector.snapshot(at: installed).manifest
            try check(!rows.isHidden && browserIndex < formIndex &&
                      controller.chromeStoreCompanion(for: manifest) == chromeCompanion,
                      "The detected store companion is unavailable or appears below the settings form.")
            let openCount = opened.count
            try await click("edit-current-source", in: controller)
            try check(sourceChoices.last == ["MacHelper Source", "Create Chrome Source Copy…", "Cancel"] &&
                      opened.count == openCount, "Cancelling Edit Source opened a folder or omitted the editable companion.")
            sourceChoice = .alertFirstButtonReturn
            try await click("edit-current-source", in: controller)
            try check(opened.last == [installed], "Choosing the MacHelper source did not open the installed tool.")
            try await current.setEnabled(false, for: companionID)
            try await click("edit-current-source", in: controller)
            try check(sourceChoices.count == 3 && opened.last == [installed], "Disabled tools lost their companion editing choice.")
            controller.showOverview()
            try await drain(controller)
            checks.append("browser setup appears above settings, Edit Source offers an editable Chrome copy, and editing the installed tool works when enabled or disabled")
            try Data().write(to: root.appendingPathComponent("connect-removal-fixture"))
            try await eventually("The disposable companion did not connect.") {
                FileManager.default.fileExists(atPath: root.appendingPathComponent("removal-fixture-connected").path)
            }
            try await select([b, companionID], manager: current, controller: controller)
            try await click("batch-remove", in: controller)
            guard let review = removalReviews.first as? ExtensionRemovalAlert,
                  let list = (review.accessoryView as? NSScrollView)?.documentView as? NSTextView else {
                throw Failure(message: "Remove did not present the selected tools for confirmation.")
            }
            try check(removalReviews.count == 1 && review.buttons.map(\.title) == ["Cancel", "Remove"] &&
                      review.buttons[1].hasDestructiveAction && Set(list.string.components(separatedBy: "\n")) == Set(["Browser fixture", companionID, "B fixture", b]) &&
                      review.informativeText.contains("Google Chrome") && review.informativeText.contains("uninstall themselves"),
                      "Removal review omitted a selected identity or the automatic uninstall request.")
            try check(review.showsHelp, "The removal confirmation did not offer browser help.")
            for step in ["chrome://extensions", "edge://extensions", "about:addons", "Safari Settings → Extensions"] {
                try check(!review.informativeText.contains(step) && review.browserHelpText.contains(step),
                          "The manual browser step for " + step + " should appear only in removal help.")
            }
            try check(current.workerPID(for: b) == updatedPID && current.sourceURL(for: companionID) != nil &&
                      (try field("batch-selection-count", in: controller)).stringValue == "2 selected",
                      "Cancelling removal changed a selected installation.")
            approveRemoval = true
            try await click("batch-remove", in: controller)
            let overviewMessage = try field("extension-overview-message", in: controller)
            try check(overviewMessage.isHidden && overviewMessage.stringValue.isEmpty,
                      "The Extensions overview retained a message after successful removal.")
            try check(removalReviews.count == 2 &&
                      (try field("batch-selection-count", in: controller)).stringValue == "0 selected" && !removeButton.isEnabled &&
                      find("source-tool-" + b, in: controller.view) == nil && find("source-tool-" + companionID, in: controller.view) == nil &&
                      current.workerPID(for: b) == nil && current.workerPID(for: c) == stableC,
                      "Confirmed removal did not refresh the selection or stop exactly the selected worker.")
            for url in [installedB, settingsFile, backupFolders[0], sources.appendingPathComponent(companionID + ".macsource")] {
                try check(!FileManager.default.fileExists(atPath: url.path), "A removed extension still has an installed file: " + url.lastPathComponent)
            }
            let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: state.appendingPathComponent("source-extensions.json"))) as? [String: Any]
            try check(saved != nil && ["enabled", "permissions", "companionGrants", "sourceCatalogs"].allSatisfy { key in
                let values = saved?[key] as? [String: Any] ?? [:]
                return values[companionID] == nil && values[b] == nil
            }, "A removed extension retained enablement, permissions, companion grants, or its catalog origin.")
            try check(current.sourceURL(for: a) != nil && FileManager.default.fileExists(atPath: companionAuthor.path),
                      "Removal deleted an unselected extension or an original import folder.")
            try await current.importSource(from: companionAuthor)
            try check(current.workerPID(for: companionID) == nil && current.approvedBrowserCompanions(for: companionID).isEmpty,
                      "Reinstalling restored a removed worker or approval.")
            try await current.setEnabled(true, for: companionID)
            workers.append(try pid(current, companionID))
            try check(companionApprovals == 2, "A fresh installation reused a removed companion grant.")
            checks.append("Remove offers browser instructions through confirmation Help, requests self-uninstall from a connected profile while the tool is disabled, and returns to the refreshed list without a removal report")
            checks.append("Remove follows Disable, preserves cancellation, deletes only selected installations, and requires fresh approval after reinstall")

            try check(getpid() == hostPID, "The host restarted during list actions.")
            try await verifyAccessibilitySetup(in: root, manager: current, discovery: discovered, otherTool: a)
            checks.append("selection tools show Accessibility below the title and open it once on a new install only when access is missing")
            await current.stopAll()
            try await verifyEditableCompanion(in: root, worker: worker, helper: helper)
            checks.append("an offline editable companion reopens after relaunch and survives uninstall without enabling a worker or granting browser access")

            let previousID = SourceExtensionManager.translationID
            let legacyState = root.appendingPathComponent("legacy-state")
            let legacySources = root.appendingPathComponent("legacy-extensions")
            let marketplace = root.appendingPathComponent("official-catalog.json")
            try writeUpdate(previousID, version: "2.0.1", root: root, catalog: marketplace)
            try FileManager.default.createDirectory(at: legacyState, withIntermediateDirectories: true)
            let legacyPreferences = legacyState.appendingPathComponent("source-extensions.json")
            let preferences: [String: Any] = ["schemaVersion": 1, "enabled": [previousID: true],
                                              "permissions": [previousID: [String]()], "catalogs": [marketplace.absoluteString]]
            try JSONSerialization.data(withJSONObject: preferences).write(to: legacyPreferences)
            let missing = SourceExtensionManager(workerExecutableURL: worker, helperExecutableURL: helper,
                marketplaceCatalogURL: marketplace, stateDirectory: legacyState, sourceDirectory: legacySources, headless: true)
            manager = missing
            await missing.start()
            try check(missing.sourceURL(for: previousID) == nil && missing.workerPID(for: previousID) == nil,
                      "An old enablement preference downloaded a missing package at launch.")
            await missing.stopAll()

            // Originally bundled copies used the same editable source and settings paths,
            // but not all saved which catalog supplied their first installation.
            let legacyFolder = legacySources.appendingPathComponent(previousID + ".macsource")
            try writePackage(id: previousID, name: "Legacy installed fixture", native: false, localized: true, to: legacyFolder)
            let legacyPrompt = Data("Keep the user's edited prompt.\n".utf8)
            try legacyPrompt.write(to: legacyFolder.appendingPathComponent("prompts/fixture.txt"))
            let legacySettings = legacyState.appendingPathComponent("ExtensionSettings/\(previousID)/settings.json")
            try FileManager.default.createDirectory(at: legacySettings.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["choice": "two"]).write(to: legacySettings)
            var unpinnedPreferences = preferences
            unpinnedPreferences["catalogs"] = [String]()
            try JSONSerialization.data(withJSONObject: unpinnedPreferences).write(to: legacyPreferences)

            let legacy = SourceExtensionManager(workerExecutableURL: worker, helperExecutableURL: helper,
                marketplaceCatalogURL: marketplace, stateDirectory: legacyState, sourceDirectory: legacySources, headless: true)
            manager = legacy
            await legacy.start()
            let legacyPID = try pid(legacy, previousID); workers.append(legacyPID)
            try await legacy.checkForUpdates(includeConfigured: false)
            let legacyUpdate = try await legacy.previewUpdate(previousID)
            try check(legacyUpdate.currentVersion == "1.0.0" && legacyUpdate.manifest.version == "2.0.1" &&
                      legacyUpdate.catalogURL == marketplace && legacy.workerPID(for: previousID) == legacyPID &&
                      (try Data(contentsOf: legacyFolder.appendingPathComponent("prompts/fixture.txt"))) == legacyPrompt,
                      "Checking or reviewing updates did not preserve the existing legacy package or use the official catalog.")
            let legacyBackup = try await legacy.installUpdate(legacyUpdate)
            workers.append(try pid(legacy, previousID))
            let savedLegacyPreferences = try JSONSerialization.jsonObject(with: Data(contentsOf: legacyPreferences)) as? [String: Any]
            try check((try Data(contentsOf: legacyBackup.appendingPathComponent("prompts/fixture.txt"))) == legacyPrompt &&
                      legacy.settings(for: previousID)["choice"] as? String == "two" &&
                      (savedLegacyPreferences?["sourceCatalogs"] as? [String: String])?[previousID] == marketplace.absoluteString,
                      "The approved legacy update lost the edited source, saved setting, or official catalog origin.")
            await legacy.stopAll()
            checks.append("startup retains existing packages without downloading missing ones; an unpinned legacy tool can review an official update and keep its edited backup and settings")

            try await eventually("List verification left a worker process running.") { workers.allSatisfy { !processExists($0) } }
            emit(["success": true, "hostPID": Int(hostPID), "workerPIDs": workers.map(Int.init), "checks": checks])
            return 0
        } catch {
            await manager?.stopAll()
            emit(["success": false, "hostPID": Int(hostPID), "workerPIDs": workers.map(Int.init),
                  "checks": checks, "error": error.localizedDescription])
            return 1
        }
    }

    private static func verifyAccessibilitySetup(in root: URL, manager: SourceExtensionManager,
                                                 discovery: BrowserCompanionDiscovery, otherTool: String) async throws {
        var granted = false
        var opened: [URL] = []
        let controller = ExtensionsViewController(manager: manager, browserDiscovery: discovery,
            accessibilityGranted: { granted }, openAccessibilityURL: { opened.append($0) })
        controller.view.frame = NSRect(x: 0, y: 0, width: 699, height: 600)
        let id = "com.example.selection"
        let source = root.appendingPathComponent("authors/" + id)
        try writePackage(id: id, name: "Selection fixture", native: false, localized: true, selection: true, to: source)
        controller.importSource(from: source)
        try await drain(controller)
        controller.view.layoutSubtreeIfNeeded()
        let buttonID = "extension-accessibility-settings"
        let button = try button(buttonID, in: controller)
        guard let row = button.superview, let stack = row.superview as? NSStackView,
              let installed = manager.sourceURL(for: id) else { throw Failure(message: "Missing selection setup.") }
        try check(stack.arrangedSubviews.firstIndex(of: row) == 1 && !row.isHidden &&
                  labelValues(in: row).contains("Allow selection access in other apps.") &&
                  controller.view.bounds.contains(button.convert(button.bounds, to: controller.view)),
                  "Accessibility must be visible immediately below the extension header.")
        try check(manager.workerPID(for: id) == nil && opened.count == 1 &&
                  opened.first?.absoluteString == "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
                  "Importing a selection tool should open Accessibility once and leave the tool disabled.")
        controller.showOverview()
        controller.selectTool(id)
        controller.importSource(from: installed)
        controller.importSource(from: source)
        try await drain(controller)
        try check(opened.count == 1, "Navigation, an existing folder or a failed import repeated setup.")
        granted = true
        controller.selectTool(id, newlyInstalled: true)
        try await drain(controller)
        try check(opened.count == 1 && labelValues(in: row).contains("Accessibility enabled"),
                  "An existing Accessibility grant was ignored.")
        try await click(buttonID, in: controller)
        try check(opened.count == 2 && opened.first == opened.last, "The manual Accessibility button stopped working.")
        granted = false
        controller.selectTool(otherTool, newlyInstalled: true)
        try await drain(controller)
        try check(row.isHidden && opened.count == 2, "A tool without selection.read requested Accessibility.")
    }

    private static func writeBrowser(_ app: URL, identifier: String) throws {
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = ["CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL"]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
    }

    private static func writePackage(id: String, name: String, native: Bool, localized: Bool = false, selection: Bool = false,
                                     version: String = "1.0.0", script: String? = nil, companion: SourceCompanion? = nil, to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var permissions = native ? ["native.execute"] : []
        if companion != nil { permissions.append("companion.message") }
        if selection { permissions.append("selection.read") }
        let manifest = SourceExtensionManifest(runtime: native ? "native" : "javascript", identifier: id,
            displayName: name, version: version, summary: "Synthetic extension-list fixture",
            entryPoint: native ? "Main.swift" : "main.js", permissions: permissions,
            commands: [.init(identifier: "greet", title: "Greet", trigger: selection ? "selection" : companion == nil ? "manual" : "companion")],
            settingsSchema: localized ? "settings.schema.json" : nil,
            localizations: localized ? "localizations.json" : nil, companion: companion)
        try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent("extension.json"))
        let source = native
            ? "@main struct NativeListFixture { static func main() { MacHelperNative.run(commands: [\"greet\": { input in [\"text\": input.text] }]) } }\n"
            : "MacHelper.define({commands:{greet(input){return {text:input.text};}}});\n"
        try Data((script ?? source).utf8).write(to: folder.appendingPathComponent(manifest.entryPoint))
        if localized {
            let schema = """
            {"schemaVersion":1,"fields":[
              {"key":"choice","label":"Fixture setting","type":"select","default":"one","options":[
                {"value":"one","label":"First option"},{"value":"two","label":"Second option"}]},
              {"key":"sourcePrompt","label":"Fixture prompt","type":"prompt","path":"prompts/fixture.txt"}
            ]}
            """
            try Data(schema.utf8).write(to: folder.appendingPathComponent("settings.schema.json"))
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("prompts"), withIntermediateDirectories: true)
            try Data("Keep this exact prompt.\nDo not translate this source file.\n".utf8)
                .write(to: folder.appendingPathComponent("prompts/fixture.txt"))
            try writeLocalizations(to: folder, updated: false)
        }
    }

    private static func verifyEditableCompanion(in root: URL, worker: URL, helper: URL) async throws {
        let user = root.appendingPathComponent("workspace-user")
        let projects = user.appendingPathComponent("Projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let toolID = "org.example.local-companion"
        let source = root.appendingPathComponent("workspace-sources")
        let state = root.appendingPathComponent("workspace-state")
        func manager() -> SourceExtensionManager {
            SourceExtensionManager(workerExecutableURL: worker, helperExecutableURL: helper, stateDirectory: state,
                                   sourceDirectory: source, headless: true, browserHomeDirectory: user)
        }
        let key = Data("editable fixture".utf8)
        let digits = Array("abcdefghijklmnop")
        let identifier = String(SourcePackageRules.digest(key).prefix(32).map { digits[$0.hexDigitValue!] })
        let manifest = try JSONSerialization.data(withJSONObject: ["manifest_version": 3, "key": key.base64EncodedString(),
                                                                   "permissions": ["nativeMessaging"]])
        let archive = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "files": ["manifest.json": manifest.base64EncodedString()]])
        let chrome = SourceBrowserCompanion(browser: .chrome, identifier: identifier,
            packageURL: "https://raw.githubusercontent.com/example/editable/" + String(repeating: "d", count: 40) + "/chrome.json",
            packageSHA256: SourcePackageRules.digest(archive))
        try writePackage(id: toolID, name: "Workspace fixture", native: false, companion: SourceCompanion(browsers: [chrome]),
                         to: source.appendingPathComponent(toolID + ".macsource"))
        let first = manager()
        await first.start()
        _ = try first.companionInstaller.stageDevelopmentPackage(archive, for: chrome, toolID: toolID)
        let workspace = try await first.prepareEditableCompanionSource(for: chrome, toolID: toolID, in: projects)
        let changes = Data("user's browser edit".utf8)
        let edited = workspace.appendingPathComponent("companion.js")
        try changes.write(to: edited)
        await first.stopAll()

        let second = manager()
        await second.start()
        try check(second.editableCompanionSource(for: chrome, toolID: toolID)?.path == workspace.path &&
                  second.workerPID(for: toolID) == nil && second.approvedBrowserCompanions(for: toolID).isEmpty,
                  "Reopening a working copy lost the folder or changed execution permissions.")
        _ = try await second.remove(toolID)
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: state.appendingPathComponent("source-extensions.json"))) as? [String: Any]
        try check((saved?["chromeSourceParents"] as? [String: String])?[toolID] == nil && (try Data(contentsOf: edited)) == changes,
                  "Remove retained the editor preference or deleted the user’s source changes.")
        await second.stopAll()
    }

    private static func writeUpdate(_ identifier: String, version: String, root: URL, catalog: URL,
                                    script: String? = nil) throws {
        let directory = "updates/" + version
        let folder = root.appendingPathComponent(directory)
        try writePackage(id: identifier, name: "B fixture", native: false, localized: true,
                         version: version, script: script, to: folder)
        let package = try SourcePackageInspector.snapshot(at: folder)
        let files = try package.fileHashes.sorted(by: { $0.key < $1.key }).map { path, hash in
            let size = try Data(contentsOf: folder.appendingPathComponent(path)).count
            return SourceCatalogFile(path: path, url: directory + "/" + path, sha256: hash, size: size)
        }
        let manifest = package.manifest
        let entry = SourceCatalogEntry(identifier: identifier, displayName: manifest.displayName,
                                       version: version, summary: manifest.summary, files: files)
        try JSONEncoder().encode(SourceCatalog(extensions: [entry])).write(to: catalog, options: [.atomic])
    }

    private static func writeLocalizations(to folder: URL, updated: Bool) throws {
        let table = SourceTextLocalizations(translations: ["en": [
            "Fixture setting": updated ? "Updated localized setting" : "Initial localized setting",
            "Fixture prompt": updated ? "Updated localized prompt" : "Initial localized prompt",
            "First option": updated ? "Updated first option" : "Initial first option",
            "Second option": updated ? "Updated second option" : "Initial second option"
        ]])
        try JSONEncoder().encode(table).write(to: folder.appendingPathComponent("localizations.json"), options: [.atomic])
    }

    private static func select(_ ids: Set<String>, manager: SourceExtensionManager, controller: ExtensionsViewController) async throws {
        for tool in manager.tools where tool.sourceURL != nil {
            let checkbox = try button("select-extension-" + tool.id, in: controller)
            if (checkbox.state == .on) != ids.contains(tool.id) { try await click("select-extension-" + tool.id, in: controller) }
        }
        try check(try field("batch-selection-count", in: controller).stringValue == "\(ids.count) selected",
                  "The list selection count is incorrect.")
    }

    private static func click(_ id: String, in controller: ExtensionsViewController) async throws {
        let control = try button(id, in: controller)
        try check(control.isEnabled, "The expected list action is disabled: " + id)
        control.performClick(nil)
        try await drain(controller)
    }

    private static func drain(_ controller: ExtensionsViewController) async throws {
        try await eventually("The list operation queue did not finish.") { !controller.hasPendingOperations }
        controller.refreshDisplay()
    }

    private static func button(_ id: String, in controller: ExtensionsViewController) throws -> NSButton {
        guard let value = find(id, in: controller.view) as? NSButton else { throw Failure(message: "Missing list button: " + id) }
        return value
    }

    private static func field(_ id: String, in controller: ExtensionsViewController) throws -> NSTextField {
        guard let value = find(id, in: controller.view) as? NSTextField else { throw Failure(message: "Missing list label: " + id) }
        return value
    }

    private static func find(_ id: String, in view: NSView) -> NSView? {
        if view.identifier?.rawValue == id { return view }
        for child in view.subviews { if let value = find(id, in: child) { return value } }
        return nil
    }

    private static func popup(label: String, in view: NSView) -> NSPopUpButton? {
        if let popup = view as? NSPopUpButton, popup.accessibilityLabel() == label { return popup }
        for child in view.subviews { if let value = popup(label: label, in: child) { return value } }
        return nil
    }

    private static func labelValues(in view: NSView) -> [String] {
        ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap { labelValues(in: $0) }
    }

    private static func pid(_ manager: SourceExtensionManager, _ id: String) throws -> Int32 {
        guard let value = manager.workerPID(for: id), value > 1, value != getpid() else { throw Failure(message: "No independent worker for: " + id) }
        return value
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }

    private static func eventually(_ message: String, timeout: TimeInterval = 30, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return }
            try await Task.sleep(nanoseconds: 30_000_000)
        } while Date() < deadline
        throw Failure(message: message)
    }

    private static func processExists(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno != ESRCH }

    private static func emit(_ report: [String: Any]) {
        let bytes = (try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])) ?? Data("{}".utf8)
        print(String(decoding: bytes, as: UTF8.self))
    }
}

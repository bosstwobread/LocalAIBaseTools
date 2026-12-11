import AppKit
import MacHelper

/// Compiled against the production AppKit views by ai-connection-smoke.py.
/// The wrapper provides a disposable home and a loopback response fixture.
@main @MainActor struct AIConnectionAppKitSmoke {
    enum Failure: Error { case check(String) }
    static func check(_ condition: Bool, _ message: String) throws { if !condition { throw Failure.check(message) } }

    static func main() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let e = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        guard let marker = e["MACHELPER_SMOKE_HOME"], home.resolvingSymlinksInPath().path == URL(fileURLWithPath: marker).standardizedFileURL.resolvingSymlinksInPath().path,
              FileManager.default.fileExists(atPath: home.appendingPathComponent("isolated-ui-test").path),
              let addr = e["MACHELPER_SMOKE_ADDRESS"], URL(string: addr)?.host == "127.0.0.1" else {
            throw Failure.check("Must run via the fixture wrapper with a disposable home.")
        }
        let store = HelperSettingsStore()
        try check(store.fileURL.standardizedFileURL.path.hasPrefix(home.path + "/"), "Settings must be isolated")
        try store.save(.init(provider: .ollama, model: "fixture-model", baseURL: addr))
        let original = try Data(contentsOf: store.fileURL)
        let controller = AISettingsViewController()
        controller.hasPoeGrant = { false }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 699, height: 650),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = controller.view
        let root = controller.view
        func layout() { root.layoutSubtreeIfNeeded() }
        func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
        func find<T: NSView>(_ type: T.Type, _ predicate: (T) -> Bool = { _ in true }) throws -> T {
            guard let view = views(root).compactMap({ $0 as? T }).first(where: predicate) else {
                throw Failure.check("Missing " + String(describing: type))
            }
            return view
        }
        func visibleText(_ s: String) -> Bool {
            views(root).compactMap { $0 as? NSTextField }.contains { !$0.isHiddenOrHasHiddenAncestor && $0.stringValue == s }
        }
        func button(_ key: String) throws -> NSButton { try find(NSButton.self) { $0.title == L(key) } }
        func edit(_ key: String, _ value: String) throws {
            let field = try find(NSTextField.self) { $0.accessibilityLabel() == L(key) && !$0.isHiddenOrHasHiddenAncestor }
            try check(field.delegate === controller, "Missing field editing callback")
            field.stringValue = value
            field.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
            layout()
        }
        let table = try find(NSTableView.self)
        let list = try find(AssistantListView.self)
        let search = try find(NSSearchField.self)
        func filter(_ term: String) {
            search.stringValue = term
            list.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: search))
            layout()
        }
        func choose(_ name: String) throws {
            filter("")
            guard let idx = (0..<table.numberOfRows).first(where: { row in
                guard let display = table.delegate?.tableView?(table, viewFor: table.tableColumns[0], row: row),
                      display is NSStackView else { return false }
                return views(display).compactMap { $0 as? NSTextField }.contains { $0.stringValue == L(name) }
            }) else { throw Failure.check("Missing assistant " + name) }
            table.selectRowIndexes(.init(integer: idx), byExtendingSelection: false)
            layout()
            try check(visibleText(L(name)), "Failed selection: " + name)
        }
        func switchMethod(_ segment: Int) throws {
            let picker = try find(NSSegmentedControl.self)
            try check(picker.segmentCount == 2 && !picker.isHiddenOrHasHiddenAncestor, "Connection methods")
            picker.selectedSegment = segment
            _ = picker.sendAction(picker.action, to: picker.target)
            layout()
        }
        func checkBounds() throws {
            for view in views(root) where !view.isHiddenOrHasHiddenAncestor {
                guard (view is NSButton || view is NSSegmentedControl || view is NSSecureTextField || view is NSSearchField),
                      !view.isDescendant(of: table), view.window != nil else { continue }
                let bounds = view.convert(view.bounds, to: root)
                if bounds.width > 0 {
                    try check(bounds.maxX <= root.bounds.width + 2 && bounds.minX >= -2,
                              "Control outside panel: " + String(describing: type(of: view)) + " " + NSStringFromRect(bounds))
                }
            }
        }
        layout()
        var sections: [Int] = []
        for row in 0..<table.numberOfRows {
            if table.delegate?.tableView?(table, isGroupRow: row) == true { sections.append(0) }
            else if !sections.isEmpty { sections[sections.count - 1] += 1 }
        }
        try check(sections == [10, 5, 2], "Counts for international, China and local sections")
        filter("月之暗面"); try check(table.numberOfRows == 2, "Chinese alias filter")
        filter("does-not-match-a-service"); try check(table.numberOfRows == 0 && visibleText(L("No matching assistants")), "Empty state")
        filter("")
        try choose("ChatGPT"); try switchMethod(1)
        let key = try find(NSSecureTextField.self) { !$0.isHiddenOrHasHiddenAncestor }
        key.stringValue = "ui-fixture-never-save"
        try choose("Kimi")
        let kimiKey = try find(NSSecureTextField.self) { !$0.isHiddenOrHasHiddenAncestor }
        try check(kimiKey.stringValue.isEmpty, "A key was carried into another provider")
        try choose("ChatGPT"); try switchMethod(1)
        let restored = try find(NSSecureTextField.self) { !$0.isHiddenOrHasHiddenAncestor }
        try check(restored.stringValue == "ui-fixture-never-save", "Missing same-provider draft")
        try check(!views(root).compactMap { $0 as? NSTextField }.contains { !($0 is NSSecureTextField) && $0.stringValue.contains("ui-fixture-never-save") }, "Exposed credential")
        restored.stringValue = ""
        try choose("Microsoft Copilot")
        try check(visibleText(L("No MacHelper connection")), "Unavailable row must explain its state")
        try check(!views(root).compactMap { $0 as? NSButton }.contains { $0.title == L("Save") && !$0.isHiddenOrHasHiddenAncestor }, "Unavailable row exposes Save")
        for entry in AssistantDirectory.entries {
            try choose(entry.name); try checkBounds()
            try check(!controller.hasPendingChanges, "Browsing must not leave a draft for " + entry.name)
        }
        for assistant in ["Claude", "Gemini", "Mistral Vibe"] {
            try choose(assistant)
            try check(!(try button("How to use plan credits")).isHiddenOrHasHiddenAncestor, "Missing credit guide: " + assistant)
        }
        try choose("GitHub Copilot")
        try check(!(try button("Sign in with GitHub")).isHiddenOrHasHiddenAncestor, "Missing Copilot account sign-in")
        try check((try button("How to use plan credits")).isHiddenOrHasHiddenAncestor, "Unrelated credit guide")
        try check((try find(NSSecureTextField.self)).isHiddenOrHasHiddenAncestor, "Copilot subscription offering API key")
        try choose("Poe")
        try check(!(try button("Sign in with Poe")).isHiddenOrHasHiddenAncestor, "Missing Poe sign-in")
        try check((try find(NSSecureTextField.self)).isHiddenOrHasHiddenAncestor, "Poe account offering API key")
        try switchMethod(1)
        try check((try button("Sign in with Poe")).isHiddenOrHasHiddenAncestor, "Sign-in button shown for manual Poe key")
        try check(!(try find(NSSecureTextField.self)).isHiddenOrHasHiddenAncestor, "Manual Poe key field hidden")
        try choose("Kimi"); try edit("Model ID", "fixture-edited-model")
        try check(controller.hasPendingChanges, "A model-only edit did not set pending changes")
        try choose("DeepSeek")
        try check(controller.hasPendingChanges, "Switching assistants lost another model-only edit")
        try button("Revert").performClick(nil)
        try check(!controller.hasPendingChanges && visibleText(L("Ollama")), "Revert did not restore saved selection")
        try choose("Kimi")
        let resetModel = try find(NSTextField.self) { $0.accessibilityLabel() == L("Model ID") && !$0.isHiddenOrHasHiddenAncestor }
        try check(resetModel.stringValue.isEmpty, "Revert kept an old model draft")
        try choose("DeepSeek"); try switchMethod(1); try checkBounds(); try switchMethod(0); try checkBounds()
        try choose("Ollama")
        try button("Test Connection").performClick(nil)
        let clock = ContinuousClock(), deadline = clock.now + .seconds(10)
        while !visibleText(L("Test passed. The provider returned a text answer.")), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        try check(visibleText(L("Test passed. The provider returned a text answer.")), "The explicit fixture connection test did not pass")
        try check(try Data(contentsOf: store.fileURL) == original, "Test or selection saved real changes")
        try edit("Local service address", addr + "/different")
        try check(!visibleText(L("Test passed. The provider returned a text answer.")) && controller.hasPendingChanges,
                  "Editing a tested route left its success badge visible")
        try button("Revert").performClick(nil)
        try check(!controller.hasPendingChanges, "Revert did not restore the local address")
        try choose("ChatGPT")
        try button("Save").performClick(nil)
        try check(try store.load().provider == .chatGPT, "Save did not select ChatGPT in disposable store")
        print("PASS \(AppLocalization.shared.resolvedLanguage): 10 international, 5 China, 2 local, alias search, unavailable row, isolated credential drafts, min-width controls, Test/Save")
    }
}

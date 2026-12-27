# LocalAIBaseTools

**MacHelper** is the macOS app for your AI connection, extensions, and extension settings. Click its Dock icon to open Settings, or use its menu-bar shortcut. Install [Translation](https://github.com/bosstwobread/Translation-MacHelper) and [Polish-input](https://github.com/bosstwobread/Polish-input-MacHelper) from the **Extension Market**. Select text in a supported Mac app and choose Translate or Polish from the shared toolbar. Polish-input shows a preview and offers **Apply** in supported editors or **Copy**. Both are independent JavaScript source extensions that use MacHelper's AI Connection and Accessibility access. The marketplace offers keyword search and optional AI matching. The current MacHelper source build is **6.12.1** (build **6121**). MessageHelper — Upwork is retired from current distribution; its compatibility source and published downloads are preserved.

Before making changes, read the short [development checklist](DEVELOPMENT.md). Check it again before finishing so related functionality, documentation, and website content stay consistent.

The separate [WindowsHelper preview](docs/WindowsHelper.md) runs the JavaScript source tools on Windows 11. The guide covers the ARM64 and x64 builds, AI setup, the automatic selection toolbar and current limits.

Both hosts generate Swift and C# services, request and response types, and extension metadata from [one shared IDL](Shared/host-services.json). The [selection example and development instructions](Shared/README.md) show which values are shared and which checks stay with the operating system.

## Install MacHelper

[Download MacHelper from the Extension Market](https://local-ai-extension.nelson007.com/#get-machelper). Quit MacHelper if it’s running, open the signed and notarized `.pkg`, and follow the prompts. macOS may ask for administrator approval. Open **MacHelper** from **Applications** when installation finishes.

For a manual installation, download the ZIP, open it, and move `MacHelper.app` to Applications before launching it. Both downloads contain the same Universal app.

## Structure

```text
LocalAIBaseTools/
├── Shared/                       Host service definitions, common fields, limits and AI policy
├── WindowsHelper/                Windows 11 host, WPF, UI Automation, Jint and browser messaging
├── MacHelper/
│   ├── App/                      Dock/menu-bar app, AI/Extensions/General settings, login startup
│   ├── Assets/                   App icon artwork and native macOS icon resource
│   ├── Runtime/                  AI providers, local website service, public discovery index/search, source validation/download/watchers
│   ├── Capabilities/             Shared selection detection, floating panels, and AI client
│   ├── ScriptWorker/             Independent JavaScriptCore process for each source generation
│   ├── Host/                     Browser/native-client stdin/stdout executable
│   ├── NativeExtensionSDK/       Standalone Swift source-worker SDK
│   ├── ExtensionSDK/             Legacy Objective-C/AppKit migration fixture
│   └── Tests/                    Runtime, source packages/workers, and native capabilities
├── legacy/MessageHelper-Upwork/  Retired browser package and safe test fixture
├── ExtensionMarket-website/      Searchable tool marketplace, GitHub registry, Docker deployment
├── examples/NativeGreeting/      Independent native Swift source-worker example
├── examples/ExternalGreeting/    Legacy in-process SDK migration fixture
├── scripts/                      Build/install and integration checks
└── test/                         Browser and installer tests with synthetic fixtures
```

JavaScript and native Swift source extensions share one Extensions interface. Their manifest runtime chooses execution and reload automatically. Source extensions use MacHelper's capability interface for selected text, nearby panels, shared AI, and schema-based settings. They can be authored outside this repository and installed without rebuilding MacHelper. JavaScript workers do not expose Node.js, shell, arbitrary file, or network APIs. Translation and Polish-input use MacHelper’s shared selection toolbar, without browser installation. Retired browser clients can still use the compatibility AI host. Marketplace search also connects directly to MacHelper without a browser extension.

## Create or customize your own extension

All source tools are editable. Choose a tool under **Extensions → Edit Source** to change its local scripts, prompts, or settings schema; saving reloads an enabled tool without restarting MacHelper. Disabled tools read the changes when enabled. Native Swift code edits compile and replace only its worker; an invalid build keeps the last working version. Translation and Polish-input also offer direct prompt editors in their detail pages. To create a separate tool, build a source folder in your own repository and import it with **Install Source…**. No additional Mac app is needed.

Give your AI coding assistant [AI_EXTENSION_GUIDE.md](AI_EXTENSION_GUIDE.md), the tool source (when modifying one), and the behavior you want. The guide contains a complete independent example, supported APIs, testing, and distribution steps. Use [Extension Development](docs/Extension-Development.md) for the human walkthrough and [Project Design](PROJECT_DESIGN.md) for the architecture. Private deployment notes stay local and are excluded from Git.

## Requirements

- macOS 14 or later. One Universal MacHelper app runs natively on Apple silicon and Intel Macs. macOS chooses the appropriate executable automatically. Translation, Polish-input, and OnlineSubtitle use the same JavaScript packages on both. MacHelper runs JavaScript tools and verified prebuilt native workers using the installed app. Local Swift builds require Apple’s command-line tools. Building MacHelper itself requires Swift 6 or later and Python 3.
- One configured AI service. Choose a ChatGPT account through Codex, a supported DeepSeek Harness account, GitHub Copilot through its CLI, Poe, a developer API key, or a local model. The [English and Chinese setup guide](docs/AI-Service-Setup.html) explains each connection and its prerequisites.
- On Intel, [Ollama](https://docs.ollama.com/macos) uses the CPU. Local caption translation speed depends on the model and hardware. [LM Studio](https://lmstudio.ai/docs/app/system-requirements) for Mac requires Apple silicon.
- A Mac app that exposes selected text through Accessibility or supports MacHelper’s automatic Copy fallback. Browser fields can use Translation and Polish-input without a Chrome/Edge extension. Website AI search needs a running MacHelper 6.5 or later and browser approval for the website’s local connection when requested. Node.js/npm is needed for JavaScript development tests.
- Accessibility approval for **MacHelper** to read selected text in other apps and apply approved replacements in supported editable fields.

GitHub Copilot uses the signed-in GitHub account’s Copilot allowance. The marketplace build includes MacHelper’s public Poe registration. Choose **Sign in with Poe** to authorize MacHelper to use your Poe account points. Under Claude, Gemini or Mistral Vibe, **How to use plan credits** opens the provider’s official instructions for applying an eligible plan’s credits to API usage. The bundled **Setup Guide** includes the steps in English and Simplified Chinese. MacHelper stores saved API credentials in macOS Keychain. MacHelper sends text only to the chosen service, with no automatic fallback.

## Build and install

For a local build from source, run these commands at the repository root.

```sh
python3 scripts/build-apps.py
python3 scripts/install-apps.py
```

The build includes the shared AI host, JavaScript worker executable, standalone native Swift SDK, and public discovery metadata from the Marketplace registry. The local install script places `MacHelper.app` at `~/Applications/LocalAIBaseTools/`. It also registers an AI host copy under `~/Library/Application Support/LocalAIBaseTools/MacHelper/mac-helper-host` for Chrome and Edge native messaging.

A fresh MacHelper installation starts with an empty Extensions list. Open **Marketplace…** to install Translation or Polish-input. MacHelper downloads their complete, verified source into `~/Library/Application Support/LocalAIBaseTools/Extensions/<identifier>.macsource/` after you approve the install. Translation keeps `com.localaibasetools.translation` and Polish-input keeps `com.localaibasetools.polish-input`, so existing copies and preferences carry over. Explicit updates retain a backup of the previous source. On upgrade, the local install script retires our earlier standalone Translation app to Trash and preserves its preferences. When updating a running MacHelper, the script asks it to quit before swapping the app bundle, then opens the installed copy in the background. If MacHelper was closed, open it when you want to start using it.

The local build prefers an available Developer ID Application or Apple Development signing identity and falls back to ad-hoc signing. Use `--signing-identity` to choose explicitly. A consistent Apple identity gives macOS a stable app requirement across updates. The [marketplace release workflow](ExtensionMarket-website/README.md#notarized-machelper-releases) handles Developer ID signing, Apple notarization and verification of the app ZIP and installer package.

## MacHelper settings

Settings uses a left sidebar for **General**, **AI Connection**, and **Extensions**, with the selected section on the right. **Extensions** lists tools installed on this Mac. Choose a tool to open its detail page, or return to the list to choose another. Use **Marketplace…** to discover and install tools from the website.

The settings window and floating panels use frosted backgrounds that follow the macOS appearance and Reduce Transparency preference.

Double-click the MacHelper title bar to maximize the window on the current display. Double-click again to restore its previous size and position. Switching between settings pages keeps the window size.

In the **Installed** list, check individual tools or use **Select All**, then choose **Reload**, **Edit Source**, **Enable**, **Disable**, or **Remove**. Reload applies only to selected enabled tools; disabled tools stay disabled. Edit Source opens every selected source folder in VS Code, or Finder when VS Code is unavailable. Enable/Disable skip tools already in the requested state. Checked tools stay selected across refreshes and detail-page navigation. A failed action or cancelled native approval does not stop the remaining tools; the list reports the result and marks errors on the affected tool.

**Remove** asks you to confirm the selected tools. It stops their workers and deletes the installed source (including local edits), update backups, settings, approvals, and per-tool caches. It also removes prepared browser companion folders and releases their MacHelper bridge registrations. From MacHelper 6.9.3, leave open the Chrome, Edge, and Firefox profiles where you use the companion. When you confirm, MacHelper asks each connected, compatible companion to uninstall itself. OnlineSubtitle supports this starting with its managed 0.7.3 browser packages. Choose **Help** in the confirmation dialog for manual removal steps for Safari or any profile where the companion stays installed. You can reinstall the tool from the Marketplace or its original authoring folder.

Choose **Check for Updates** to refresh catalog metadata. If a newer release is available for an installed tool, an update icon appears in the top-right corner of its card. You can also choose **Update…** on the tool’s detail page. Review the versions, catalog, and permissions before installing. MacHelper keeps a backup of the previous source, including local edits, and preserves the tool’s settings and enabled state. **Reload** continues to read the local working copy. [Update behavior](docs/Source-Extensions.md#updating-an-installed-extension)

- **AI Connection** groups ten international assistants, five Chinese assistants, and two local engines. Search by product name, Chinese name or provider, choose a supported connection method and click **Test Connection** to check a real text response. Click **Save** to change the active service. Entries with no MacHelper connection explain why. See the [setup guide](docs/AI-Service-Setup.html).
- **Extensions** opens the tool website with **Marketplace…** and imports local source folders with **Install Source…**. **Add Catalog…** registers a source of updates for installed extensions. **Edit Source** and **Reload** manage installed tools. A selected tool's fields, labels, choices, and defaults come from the settings schema in its own `extension.json`. MacHelper supplies the generic native controls. Installed disabled tools can be configured without starting their worker or enabling them. Marketplace installs show a native permissions review before downloading and enabling a complete source package. Existing local copies retain their edits, preferences, and enabled state. JavaScript and native Swift tools share this list and the same controls.
- **General** includes **Enable MacHelper**, the global keyboard shortcut, and login settings. Press **Control–Option–Command–M** by default to pause or resume the selected-text toolbar, website AI search, and approved local companion commands while MacHelper is running. Choose **Change Shortcut…** and press a key with at least two modifiers to personalize it. Press **Esc** to cancel or choose **Use Default** to restore the original shortcut. MacHelper remembers the shortcut and enabled state. Each change to the enabled state briefly shows an on-screen notice. Pausing closes the selection toolbar and result panel, cancels active selection work, website searches, and local companion requests, and keeps Settings available. MacHelper registers its login item on the first explicit installed-app launch and respects later changes to it. Click the Dock icon to reopen Settings.

MacHelper honors Electron compatibility preferences saved in earlier versions. With a saved opt-in, MacHelper can ask a supporting editor to expose an unreadable selection. If the toolbar misses the first gesture in a new VS Code window, wait a few seconds and select the text again. VS Code may enter Screen Reader Optimized mode, which can affect folding and the minimap. [Selection compatibility](docs/Source-Extensions.md#shared-toolbar-and-guarded-replacement-machelper-66)

Extension cards use the PNG declared in the owning extension’s manifest and show the standard puzzle icon when the installed package lacks usable artwork.

Shared AI preferences are stored in the MacHelper support folder's `settings.json`; source-tool enablement, permissions, and catalog addresses are in `source-extensions.json`. Source-tool settings live separately under `ExtensionSettings/<identifier>/settings.json`. Any old native registry file remains legacy data; new native source tools use the shared source-tool state. These files contain configuration, not selected text or translations.

### Interface languages

The marketplace and MacHelper support English, Simplified Chinese, Traditional Chinese, Spanish, French, German, Japanese, Korean, Portuguese, Arabic, Hindi, Russian, and Italian. Choose a language in the website header or **MacHelper → General → Interface language**. The website initially follows browser preferences; MacHelper's **System language** follows macOS. Each remembers its own explicit choice. Arabic uses right-to-left layout. Language changes use bundled translations and make no AI requests.

The marketplace shows examples of Translation, Polish-input, and OnlineSubtitle. OnlineSubtitle’s demo keeps the original caption in English and shows the translation and word explanation in the website language. Visitors can move the captions and try the lookup without contacting MacHelper or an AI service. Each tool keeps its artwork and `marketplace/preview.json` with its source on GitHub. The website renders the shared layouts and selects localized text or a still illustration using the visitor’s language preference.

MacHelper updates its interface without restarting workers. Finish unsaved prompt/AI settings edits and pending operations before switching. Interface language is separate from Translation's target language, AI provider, and model. Source prompts, user text, model IDs, and code stay unchanged. The technical AI guide and provider/system diagnostics may remain in their original language.

Extensions own their translated descriptions and settings labels through an optional `localizations` JSON resource in the manifest. Translation and Polish-input include all 13 interface languages. Unknown or older tools retain their original labels until their source provides translations; existing editable installations are never overwritten automatically. See the [source contract](docs/Source-Extensions.md) for the format.

### Translation

When you install Translation, MacHelper opens **System Settings → Privacy & Security → Accessibility** if it still needs access. Turn on **MacHelper** there. You can check the status or reopen **Accessibility Settings…** directly below the title in **MacHelper → Extensions → Translation**. Enable Translation if needed and choose **Translate to** to set your target language.

Translation requires MacHelper 4.5 or later for translation and 6.2 or later for localized interface labels. Its **Translation prompt** and **Word and phrase lookup prompt** boxes show the actual source prompt files. Edit a prompt and save it to change the extension's behavior. Saved prompts are sent unchanged as provider instructions; input text, target language, and optional sentence context are separate data. MacHelper adds no translation/style instructions to these explicit-prompt requests. Permission granted to the old Translation app does not grant it to MacHelper.

Select text in another app. A shared toolbar appears above or below the selection, with icons from enabled selection tools. With a mouse, it stays near the end of the gesture and moves only vertically to clear the selected lines when there is room. With the keyboard, it follows the selected text or the focused editor window when macOS supplies its position. Choose the **Translate** icon for a nearby translation panel that fills with text as the model responds. The panel opens on the toolbar’s side of the selection when there is room and aligns its nearest edge with the toolbar’s visible edge when it fits. Drag its header to move it; streaming and completion keep your chosen position. The panel shows the actual model name; Copy becomes available after the completed answer is validated. Esc, deselecting, clicking elsewhere, and switching apps dismiss/invalidate the result. Changing selections prevents an older answer from replacing the current result.

MacHelper owns one toolbar and one active result panel, so enabled tools do not place separate icons on top of each other. MacHelper displays separate icon cells in one compact horizontal row, with space between them. Hover for the localized command name; accessibility labels retain the same name. The toolbar stays within the available screen space and shows at most five cells: all actions when there are five or fewer, otherwise four actions plus an ellipsis icon. The ellipsis opens **More…**, a native scrolling menu with the remaining command names, so every enabled selection command stays accessible. Each tool still has its own source, worker, prompts, and settings. Reloading, enabling, or disabling an unrelated tool preserves the current operation/result while its owning extension activation and command stay unchanged; replacing or disabling that activation invalidates the operation. Each validated source/settings activation has its own identity; an internal worker recovery during that activation does not turn an unrelated toolbar update into cancellation.

The toolbar requires a nonempty selection, proved through Accessibility or the guarded Copy fallback below. An ordinary click or a browser's cached selected-text value cannot reopen it after dismissal. Select text again by dragging, double-clicking, Shift-clicking, or using keyboard selection to show it again. Double/triple-click and Shift-click selections retain the intent recorded when the mouse went down, then wait briefly for the app to finish selecting. The completed gesture gets a fresh read context, and background polling cannot start its capture early.

MacHelper checks the selected location, application/system focus, and focused/main window or application selection providers through bounded Accessibility routes. It can read only a control's verified selected span, including numeric ranges or opaque text markers; it never reads an entire document to find a selection. MacHelper 6.7 adds an automatic Copy fallback when these routes cannot read the selection after a recognized selection gesture. MacHelper 6.7.2 checks the Command modifier on the next mouse gesture, so a missed key release cannot keep the toolbar hidden on later double-clicks or triple-clicks. It briefly lets the original selection, Copy menu, and clipboard settle before saving a bounded, stable snapshot of every readable clipboard item and format in memory, copies once, reads only newly copied text, then restores that snapshot only while it still owns the observed clipboard state. If Accessibility times out while confirming that a captured selection still belongs to the same source, MacHelper can briefly recheck the source without copying again. There is no compatibility switch to enable. Ordinary clicks, background polling, and app activation do not trigger Copy. Protected fields, editable insertion carets, invalid evidence, stale contexts, and unreadable or oversized clipboards skip the fallback. No full-document capture, macOS Services, OCR, or screen-reading permission is added. Some apps remain unsupported; restoration cannot guarantee every deferred clipboard format or make intermediate changes invisible to clipboard-history tools.

Pressing **Command** hides the waiting toolbar and suppresses it while the key is held. Releasing Command alone keeps it hidden; select text again to show it. Keyboard selections such as ⌘A can show the toolbar after both A and Command are released, whichever is released first. Pressing Command by itself keeps an already working or completed result panel open.

With MacHelper 6.10.1 and Translation 4.5.11, select a word or a phrase of up to five words and click **Translate**. If the app exposes the enclosing sentence through Accessibility, the panel shows the selection’s meaning in context and translates the whole sentence. For example, selecting “come with” in “Does the app come with a manual?” also translates the question. If the app supplies only the selection, Translation translates the phrase on its own or gives a standalone definition for a single word. Selecting a whole sentence or a longer passage translates the selection once.

In read-only views such as message bubbles, MacHelper can use the app’s standard Edit > Copy when a pointer selection only exposes an empty Accessibility range. It verifies the source window and offers a preview without Apply.

MacHelper 4.3.1 also reads sentence context from supported read-only browser text. It orders opaque text-marker endpoints, reads a complete paragraph of at most 2,000 UTF-16 units, and extracts the selected word's sentence locally. This handles backwards selections and inline text split by links or formatting. Unsupported apps or oversized paragraphs keep the context-unavailable fallback.

Protected/password fields and text inside images remain unsupported. Text obtained only through the automatic Copy fallback supports translation or polishing previews and the result's explicit Copy button; by itself, it does not supply sentence context or authorize Apply. When you choose a tool, MacHelper can recover editing support if a fresh Accessibility read independently proves the same text and original selected control with its own numeric range, while the original context remains current. For a clipboard-captured selection, **Apply** can use the original editor’s standard Paste command when MacHelper can verify the window and its editing commands. Keep the text selected while reviewing the preview. This method leaves the result on the clipboard. **Copy** remains available. Existing Accessibility-backed selections retain their normal context and editing paths. The result's Copy button still requires a click. The extension settings page contains source editing and reload controls; demo and clipboard input buttons are not offered there.

Use **Edit Source** to open Translation's installed working folder. Change `main.js`, `prompts/translate.txt`, or its settings schema and save. The watcher debounces saves, validates a candidate, and replaces only that extension's worker. Invalid edits show an error while the last working generation remains active. Settings stay separate, and re-enabling does not overwrite local edits. **Reload** performs the same validation on demand.

### Polish-input

Open **MacHelper → Extensions → Polish-input**, enable it, and review its `selection.read`, `selection.replace`, `selection.paste`, `ai.transform`, and `ui.panel` access. MacHelper 6.6 or later is required. Its editable source prompt defines the polishing instructions; MacHelper forwards that prompt unchanged and uses the shared provider/model.

Select a draft in a supported app and choose the **Polish** icon from the shared toolbar. Read the streamed preview, then choose **Apply** to update the selection. When the editor provides an exact range, MacHelper rechecks the original app/PID, focused Accessibility element, exact numeric selection range and selected text, and enabled/nonprotected editable state. MacHelper checks whether the selected field belongs to a web editor or a native control. Supported web editors, including those embedded in desktop apps, use approved **Clipboard-assisted Apply** (`selection.paste`) before any write because an advertised writable selection may still ignore a direct edit. Verified native controls prefer direct selected-text replacement and can use approved paste when direct editing is unavailable. If the bounded check cannot determine the editor type, only approved paste is eligible, with the same strict editable-field and selection checks. That route requires numeric selection evidence. The host puts the completed result on the clipboard and sends only Command-V to the verified source app after another target and clipboard-ownership check. Without paste approval or sufficient editable-field evidence, a web selection keeps Copy. Both partial and full selections can work when the editor exposes the required evidence; there is no select-all requirement.

Clipboard-assisted Apply has a separate permission review explaining that it replaces the clipboard and leaves the result there, like Copy. This Apply path never reads, saves, or restores your previous clipboard; the automatic selection-capture fallback is a separate host operation. Apply does not activate another app, force a selection, send Enter, or click Send. If target or clipboard ownership changes, it refuses the paste. A dispatched paste is reported as requested unless the inserted text can be confirmed; check the original app before continuing. There is no automatic retry or rollback. A completed preview remains available through **Copy** for read-only or unsupported fields, and sending remains your action.

Apply preserves spaces and line breaks at the edges of the original selection, including a selected paragraph break. After an Apply attempt, the button keeps its label and becomes disabled. The status reports the outcome, and the completed preview remains available to copy. Explicit dismissal or an outside click, a new selection gesture, switching apps, or replacing/disabling the owning activation clears that retained preview.

In WPS Writer, double-click a word or triple-click a paragraph, choose **Polish**, then click **Apply** in the preview. MacHelper uses WPS’s Edit menu and preserves boundary whitespace, including a selected paragraph break. This works without a WPS add-in.

In VS Code, keep the selection in the editor while reviewing the preview. Apply can use the focused editor’s own selection when it also appears in a read-only accessibility element. Exact-range Apply depends on the editor’s Accessibility support and, where needed, approved clipboard-assisted Apply. Browser fields can support partial or full selections; unsupported fields keep manual Copy. Replacement is plain text; rich formatting and the editor’s Undo behavior are not guaranteed. Protected fields and text inside images are unsupported. Editing Polish-input’s prompt, script, or settings schema uses the same validated hot-reload workflow as Translation.

### Adding extensions developed elsewhere

Create a source folder containing `extension.json`, its JavaScript or Swift entry, and the editable resources it needs. New tools also provide a root `discovery.json` with a useful description, capabilities, example queries, keywords, limitations, and platforms. Marketplace publication requires that file. Older installed tools still run without it. Include it in the complete source inventory. See the [discovery metadata contract](docs/Source-Extensions.md#public-discovery-metadata-machelper-63). Choose **MacHelper → Extensions → Install Source…** to import the source folder. Published tools install through **Marketplace…**. MacHelper validates each declared source file’s hash and size before installing the complete folder in one operation.

Browse the [Extension Market](https://local-ai-extension.nelson007.com/) or use **Marketplace…** in MacHelper. To list an independent tool, publish it in a public GitHub repository and submit the link to its release commit and source folder for review. The publisher reads the manifests and optional preview, then generates the listing, search index, and installation inventory. MacHelper downloads source files from that GitHub commit after the user approves installation. [Publishing guide](ExtensionMarket-website/README.md#publish-a-tool) · [Source package contract](docs/Source-Extensions.md#download-contract-for-a-marketplace)

Native Swift tools use `runtime: "native"`, a `.swift` entry, and `native.execute` permission. MacHelper 6.9.1 runs a verified prebuilt worker for Marketplace native tools and reads prompts and settings separately. Local Swift changes use the fixed build pipeline and require Xcode Command Line Tools. Compile or startup errors preserve the last working generation. See [Native source extensions](docs/Native-Extensions.md) for the SDK and packaging workflow, and [Native Greeting](examples/NativeGreeting/README.md) for an independent example.

To migrate the same tool between runtimes, keep its identifier/settings keys, rewrite its command for the target SDK, and update `runtime` plus `entryPoint`. JavaScript-to-native changes need explicit approval for `native.execute` before compilation/execution; native-to-JavaScript changes remove it. Old schema-1 `.machextension` bundles and their in-process settings controllers require migration to this new source interface.

### Browser companions

**Browser Companions** appears near the top of the tool’s detail page. For a new marketplace installation with an official Chrome Web Store listing, **Install & Enable** offers to request the Chrome companion. Leave the box checked and approve the browser connection. MacHelper opens the official listing in Chrome. Select **Add to Chrome** and confirm to install the companion in the current profile. This also works if you removed the companion from Chrome before. You can reopen the listing with **Set Up…**.

To customize a tool that provides a Chrome development package, choose **Edit Source → Create Chrome Source Copy…**. Choose a folder and load the new subfolder once through Chrome’s **Developer mode → Load unpacked**. After edits, reload the extension and refresh the page. If you also use the store version, use a separate Chrome profile for development. **MacHelper Source** opens the tool’s scripts, settings and prompts.

Tools with browser companions declare supported browsers and setup sources in their manifest. MacHelper detects Chrome, Edge, Firefox, and Safari when Settings opens or a browser launches. Choose **Set Up…** in the tool’s browser section to prepare the approved companion. The browser asks for its own permissions. [OnlineSubtitle](https://github.com/bosstwobread/OnlineSubtitle-MacHelper) publishes its companion source and packages in its own repository and uses the saved **AI Connection** through its installed worker. Managed setup requires MacHelper 6.9.0 and a companion approval. See the [companion contract](docs/Source-Extensions.md#local-browser-companions-machelper-680).

### Finding extensions

Open the [Extension Market](https://local-ai-extension.nelson007.com/). **Keywords** searches names, descriptions, capabilities, example queries, and keywords without AI. For **Describe your need**, keep MacHelper 6.5 or later running, enter a task, and choose **Find with AI**. That one click validates the need, checks/creates the local connection when necessary, and searches using the provider/model saved in MacHelper’s **AI Connection**. Approve the browser’s local connection prompt if it appears. Blank or invalid input makes no local request. There is no separate Connect or Reconnect button.

The website connects directly to MacHelper at `http://127.0.0.1:43827`. Only the official HTTPS marketplace origin is accepted. The service exposes status, session creation, bounded search, and cancellation; it does not expose arbitrary AI prompts, settings, files, or installation. Its session token stays in page memory and expires after 30 minutes. A new page, expired session, or app restart is handled by the next **Find with AI** click. If an old token is rejected with HTTP 401 before inference, the website renews the session and retries that search once; provider failures and other AI errors are not retried automatically. If the connection fails, **Open MacHelper** uses `machelper://open` to launch/focus the app without starting AI, and **Get MacHelper** offers the download. An unreachable service cannot tell the website whether the app is closed or missing, so it offers both actions without assuming the app is uninstalled. Keyword search remains available.

MacHelper starts the local service when the app starts, including background login startup. Closing Settings keeps it available. Chrome or Edge can be installed before or after MacHelper; no browser-profile files or extension installation are needed for website search. A new profile or browser reinstall may require local-access approval and a new connection session, while the MacHelper installation and shared AI settings remain usable. If local access was denied, allow it in that browser’s site settings and choose **Find with AI** again. The former MacHelper Connector is retired from current listings; existing published downloads remain available for compatibility.

For website AI requests, MacHelper downloads a small revision manifest and a separate, verified public description index, caching it with a bundled seed for unavailable networks. The search only uses metadata. New or changed descriptions can be published without shipping a new MacHelper. With more than 40 indexed tools, AI expands the query into keywords, local retrieval selects up to 40 candidates, then AI ranks a bounded subset. This is useful discovery rather than guaranteed exhaustive semantic search of every tool. The service response retains the model and whether cached metadata is stale; these details are not shown in the search form. Search returns up to five suggested tools with a reason and a good/partial fit; it never installs or executes extension code. Review details and permissions before separately choosing installation.

### Retired MessageHelper — Upwork

Translation and Polish-input replace the main translation and polishing workflows through text selection in supported Mac apps, including browser fields. MessageHelper — Upwork is no longer a current marketplace tool. Its source is retained under `legacy/MessageHelper-Upwork/`, and immutable published downloads remain available for compatibility. The old inline per-message controls are specific to that retired browser package; the current tools use the floating selection toolbar.

The framed host remains compatible with existing browser and standalone clients. Its canonical name is `com.localaibasetools.mac_helper`; `com.messagehelper.gpt` is a compatibility alias. Existing browser registrations are preserved. Additional legacy browser clients still require explicit IDs, with no wildcard origins:

```sh
python3 scripts/install-helper.py --extension-id ADDITIONAL_32_CHARACTER_EXTENSION_ID
```

## Data

Selection alone does not send text for inference. Translation and Polish-input use the configured AI only when you choose their toolbar actions. Discovery sends the entered task and public metadata after an explicit search. A separately approved browser companion command can send its data automatically through the saved AI Connection. Source text, search queries, and extension descriptions are treated as data. The ChatGPT client uses isolated answer-only requests with tools disabled, and local HTTP providers receive no tool definitions. These tools never send Upwork messages automatically.

The helper does not save selected text or results in settings or project logs. Downloaded extension code and a last-working source cache contain tool files, not conversation history. AI providers may retain their own diagnostic or service records; an ephemeral ChatGPT thread is not a guarantee that no records exist anywhere. Extensions must follow the same data-handling rules.

## Verification

```sh
npm ci --ignore-scripts
npm test
python3 scripts/generate-host-services.py --check
swift test --package-path MacHelper
python3 scripts/tests/ai-connection-smoke.py en zh-Hans de
python3 -m unittest discover -s test -p '*_test.py'
python3 scripts/build-apps.py
python3 scripts/test-source-extensions.py
python3 scripts/test-native-extensions.py
python3 scripts/test-extension-list.py
python3 scripts/test-discovery.py
python3 scripts/test-marketplace-service.py
python3 scripts/test-source-extensions.py --live
python3 scripts/test-native.py
python3 scripts/test-native.py --catalog
python3 scripts/test-native.py --live
python3 scripts/test-extension-plugin.py --host dist/MacHelper.app/Contents/MacOS/MacHelperApp
```

The source-extension integration check uses temporary preferences/source folders, a loopback catalog, and real worker processes. It verifies metadata-only discovery, complete source download on enable, script/prompt/schema reload, invalid-edit recovery, persisted settings/local edits, cancellation, ordered partial streaming before completion, and worker cleanup. `--live` additionally sends one synthetic public sentence through the real configured AI provider and consumes its usage. It does not access Upwork, clipboard contents, user extension folders, or permissions.

To check fresh installs of all three independent packages with the packaged app, build the Marketplace catalog and run the installer acceptance check. It verifies the exact GitHub inventories and runs the bundled JavaScript workers in isolated profiles with developer tools excluded from the test environment.

```sh
python3 ExtensionMarket-website/build.py
python3 scripts/test-source-extensions.py --app dist/MacHelper.app \
  --marketplace-catalog ExtensionMarket-website/dist/catalog.json \
  --extension-id com.localaibasetools.translation \
  --extension-id com.localaibasetools.polish-input \
  --extension-id com.nelson007.online-subtitle
```

The extension-list check drives the actual offscreen list controls with temporary tools. It verifies multi-selection, batch actions, selection persistence, partial failures, and cancelled native approval without opening a source editor or calling AI.

The discovery script checks the compatibility framed-host discovery contract with synthetic input; its optional live mode uses the saved provider and consumes usage. With MacHelper running, `python3 scripts/test-marketplace-service.py` checks the extension-free HTTP connection and rejects invalid/unauthorized requests without calling AI. Add `--live` to rank one synthetic public need through the saved provider; this consumes usage. Local-service tests use bounded HTTP/socket fixtures and mocked inference to check origin/host validation, session ownership, cancellation, and rejection of unrelated operations. Website tests mock the local HTTP API and verify that opening a page, changing language, and playing demonstrations make no connection or AI request.

The optional live AI-host check (`scripts/test-native.py --live`) also uses synthetic text only. Add `--model MODEL_ID_FROM_CATALOG` to test an explicit model. Browser tests use synthetic messages/feedback and zero-send/zero-submit sentinels. Swift tests cover the providers, framing, source validation/downloads/watchers, JavaScript and native source workers/settings, shared-toolbar routing, selected-text replacement validation, selection lifecycle/geometry, preferences, and startup decisions. Native worker integration checks build outside the editable package, exercise invalid-build recovery and runtime migration, and use isolated extension state. Legacy SDK checks remain separate development fixtures.

See [MacHelper Protocol](docs/MacHelper-Protocol.md) for browser and native AI requests.

## License

MIT. See [LICENSE](LICENSE).

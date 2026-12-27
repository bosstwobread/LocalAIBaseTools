using System.IO;
using System.Text.Json.Nodes;

namespace LocalAIBaseTools;

// Only synthetic input. Emit test names and failure types, never AI or source content.
internal static class GuestChecks
{
    static void Check(bool pass) { if (!pass) throw new InvalidDataException(); }
    static async Task Reject(Func<Task> run)
    {
        try { await run(); }
        catch (InvalidOperationException) { return; }
        catch (InvalidDataException) { return; }
        throw new Exception("accepted invalid input");
    }
    public static async Task<int> RunAsync(bool online)
    {
        var failures = 0;
        async Task Test(string name, Func<Task> run)
        {
            try { await run(); Console.WriteLine($"PASS {name}"); }
            catch (Exception ex)
            {
                Console.WriteLine($"FAIL {name} {ex.GetType().Name} {ex.TargetSite?.Name}");
                failures++;
            }
        }
        Console.WriteLine("Guest runtime " + System.Runtime.InteropServices.RuntimeInformation.ProcessArchitecture);
        await Test("native-edit-guard", async () => Check(await WindowsSelection.SelfTestAsync()));
        await Test("uia-sentence", async () => Check(await WindowsSelection.SelfTestUiaAsync()));
        await Test("answer-only-provider-fixtures", AIProviderChecks.RunAsync);
        await Test("native-messaging-pipe", async () => Check(await BrowserBridge.SelfTestAsync()));
        await Test("isolated-worker", async () => Check(await ScriptWorker.SelfTestAsync()));
        var folder = Directory.CreateTempSubdirectory("helper-check-");
        try
        {
            var fixtures = Path.Combine(AppContext.BaseDirectory, "..", "TestPackages");
            IWindowsExtensionLibrary library = new Library(folder.FullName);
            async Task<Package> Install(string name)
            {
                var original = Library.FromFolder(Path.Combine(fixtures, name));
                var entry = Catalog.Parse(File.ReadAllBytes(Path.Combine(fixtures, "catalog.json"))).Single(e => e.Id == original.Id);
                Task<byte[]> Fetch(string url, CancellationToken ct) => Task.FromResult(original.Files[url.Split("/MacHelperExtension/")[1]]);
                var verified = await Catalog.DownloadAsync(entry, default, Fetch);
                Check(verified.Digest == original.Digest);
                await Reject(() => Catalog.DownloadAsync(entry, default, (_, _) => Task.FromResult(new byte[] { 1 })));
                Check(await library.InstallReviewedMarketplaceToolAsync(verified, default));
                var tool = library.Tools.Single(p => p.Id == verified.Id);
                Check(library.Grant(tool) == null);
                await library.SetEnabledAsync(true, tool.Id, default);
                return tool;
            }
            static Task<JsonObject> Fake(JsonObject request, CancellationToken ct)
            {
                var data = JsonNode.Parse((string)request["text"]!)!;
                Check(!string.IsNullOrWhiteSpace((string?)request["systemPrompt"]));
                var answer = data["cues"] != null ? """{"translations":[{"id":1,"text":"OK"}]}""" :
                    data["word"] != null ? """{"meaning":"OK"}""" :
                    data["surroundingSentence"] != null && (string?)data["selectedWord"] == "come with" ? "phrase" :
                    (string?)request["action"] == "polish" ? "polished" : "plain";
                return Task.FromResult(new JsonObject { ["text"] = answer, ["model"] = "fixture" });
            }
            await Test("extension-lifecycle-review-cancellation-and-identity", async () =>
            {
                var source = Path.Combine(fixtures, "Translation-MacHelper");
                var original = Library.FromFolder(source);
                Check(await library.ImportSourceAsync(new(source, _ => false), default) == null);
                using var cancel = new CancellationTokenSource();
                try
                {
                    await library.ImportSourceAsync(new(source, _ => { cancel.Cancel(); return true; }), cancel.Token);
                    throw new InvalidDataException();
                }
                catch (OperationCanceledException) when (cancel.IsCancellationRequested) { }
                Check(library.SourceURL(original.Id) == null);
                Check(await library.ImportSourceAsync(new(source, p => p.Digest == original.Digest), default) == original.Id);
                var tool = library.Tools.Single(p => p.Id == original.Id);
                Check(library.Grant(tool) == null);
                await Reject(() => library.UpdateSettingAsync("targetLanguage", "ja", tool.Id, default));
                Check(!await library.InstallReviewedMarketplaceToolAsync(original, default));
                var path = library.SourceURL(tool.Id)!;
                Check(await library.ImportSourceAsync(new(path, _ => throw new InvalidOperationException()), default) == null);
                await Reject(() => library.ImportSourceAsync(new(source, _ => true), default));
                File.AppendAllText(Path.Combine(path, "main.js"), "\n// changed after review");
                await Reject(() => library.SetEnabledAsync(true, tool.Id, default));
                Check(library.Grant(tool) == null);
                Check((await library.RemoveAsync(tool.Id, default)).Count == 0);
                Check(!Directory.Exists(path) && library.SourceURL(tool.Id) == null);
            });
            await Test("translation-phrase-whole-sentence-and-no-context", async () =>
            {
                var p = await Install("Translation-MacHelper");
                Check(!p.Has("selection.replace"));
                var result = await library.PerformCommandAsync(new(p, "selection", "translate", "come with", "Does this come with tea?", Fake), null, default);
                Check((string?)result["text"] == "phrase");
                result = await library.PerformCommandAsync(new(p, "selection", "translate", "come with", null, Fake), null, default);
                Check((string?)result["text"] == "plain");
                await library.UpdateSettingAsync("targetLanguage", "ja", p.Id, default);
                var restored = new Library(folder.FullName);
                Check(restored.Settings(p.Id)["targetLanguage"] == "ja");
                await Reject(() => library.PerformCommandAsync(new(p, "manual", "translate", "", null, Fake), null, default));
                await Reject(() => library.PerformCommandAsync(new(p, "selection", "translate", "sample", "different data", Fake), null, default));
                await library.SetEnabledAsync(false, p.Id, default);
                await Reject(() => library.PerformCommandAsync(new(p, "selection", "translate", "test", null, Fake), null, default));
                await library.SetEnabledAsync(true, p.Id, default);
                Check(library.Settings(p.Id)["targetLanguage"] == "ja");
                var path = library.SourceURL(p.Id)!;
                File.AppendAllText(Path.Combine(path, "main.js"), "\n// test revision");
                await library.ReloadAsync(p.Id, default);
                Check(library.Grant(library.Tools.Single(t => t.Id == p.Id)) == null);
                await library.RemoveAsync(p.Id, default);
                Check(!Directory.Exists(path));
            });
            await Test("polish-preview", async () =>
            {
                var p = await Install("Polish-input-MacHelper");
                Check(p.Has("selection.replace"));
                var result = await library.PerformCommandAsync(new(p, "selection", "polish", "test", null, Fake), null, default);
                Check((string?)result["text"] == "polished");
                await library.RemoveAsync(p.Id, default);
            });
            await Test("subtitle-permission-settings-captions-word", async () =>
            {
                var p = await Install("OnlineSubtitle-MacHelper");
                async Task<JsonObject> Call(string cmd, string data)
                {
                    var result = await library.PerformCompanionCommandAsync(new(p, cmd, data, Fake), default);
                    var reply = JsonNode.Parse(result)!.AsObject();
                    Check((bool?)reply["ok"] == true);
                    return reply;
                }
                const string settings = """{"type":"getSettings"}""";
                await Reject(() => Call("caption-settings", settings));
                library.AllowBrowser(p, true);
                await Reject(() => library.PerformCommandAsync(new(p, "companion", "caption-settings", settings, null, Fake), null, default));
                Check((string?)(await Call("caption-settings", settings))["targetLanguage"] == "zh-CN");
                Check((string?)(await Call("translate-captions", """{"type":"translate","cues":[{"id":1,"text":"sample"}]}"""))["translations"]![0]!["text"] == "OK");
                Check((string?)(await Call("explain-word", """{"type":"explainWord","word":"tea","sentence":"Try tea."}"""))["meaning"] == "OK");
                await library.RemoveAsync(p.Id, default);
            });
            await Test("WPF-settings-and-host-routing", async () =>
            {
                Check(Design.Read("zh-Hans").ContainsKey("Extensions") && Design.Read("en").ContainsKey("General"));
                var p = await Install("OnlineSubtitle-MacHelper");
                library.AllowBrowser(p, true);
                var win = new MainWindow(library, true);
                try
                {
                    win.Measure(new System.Windows.Size(960, 718));
                    win.Arrange(new System.Windows.Rect(0, 0, 960, 718));
                    var status = new JsonObject { ["type"] = "getStatus", ["extension"] = p.Id };
                    var browser = p.Browsers.First();
                    Check((bool?)(await win.Receive(browser, status, default))["enabled"] == true);
                    Check((bool?)(await win.Receive(new("other", browser.Identifier), status, default))["enabled"] == false);
                    await library.SetEnabledAsync(false, p.Id, default);
                    Check((bool?)(await win.Receive(browser, status, default))["enabled"] == false);
                }
                finally { win.Close(); await library.RemoveAsync(p.Id, default); }
            });
            await Test("automatic-toolbar-click-only-preview-apply-and-stale-guard", async () =>
            {
                var a = await Install("Translation-MacHelper");
                var b = await Install("Polish-input-MacHelper");
                var win = new MainWindow(library, true);
                try { await win.CheckEditorAsync(); }
                finally { win.Close(); await library.RemoveAsync(a.Id, default); await library.RemoveAsync(b.Id, default); }
            });
            if (online) await Test("marketplace-live-hashes", async () =>
            {
                using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(140));
                var token = timeout.Token;
                var published = await library.FetchCatalogAsync(token);
                foreach (var item in Catalog.Parse(File.ReadAllBytes(Path.Combine(fixtures, "catalog.json"))))
                {
                    var entry = published.Single(x => x.Id == item.Id && x.Version == item.Version);
                    var downloaded = await library.PreviewMarketplaceInstallAsync(entry, token);
                    var project = new Uri((string)item.Files[0]!["url"]!).Segments[2].TrimEnd('/');
                    Check(downloaded.Digest == Library.FromFolder(Path.Combine(fixtures, project)).Digest);
                }
            });
            await Test("source-boundaries", async () =>
            {
                Check(!Package.SafePath("../x") && !Package.SafePath(@"C:\x") && !Package.SafePath("a/CON.txt"));
                var p = Library.FromFolder(Path.Combine(fixtures, "Translation-MacHelper"));
                var files = p.Files.ToDictionary();
                var manifest = JsonNode.Parse(files["extension.json"])!;
                manifest["runtime"] = "native";
                files["extension.json"] = Package.Utf8.GetBytes(manifest.ToJsonString());
                await Reject(() => Task.FromResult(new Package(files)));
            });
        }
        finally { folder.Delete(true); }
        Console.WriteLine($"Failures {failures}");
        return failures == 0 ? 0 : 1;
    }
}

using System.Diagnostics;
using System.IO;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Windows;
using System.Windows.Controls;
using Microsoft.Win32;
using static LocalAIBaseTools.Design;

namespace LocalAIBaseTools;

internal sealed partial class MainWindow
{
    StackPanel Extensions()
    {
        var panel = new StackPanel();
        panel.Add(Label(L("Extensions"), 26, true));
        var bar = panel.Add(new WrapPanel { Margin = new(0, 5, 0, 10) });
        bar.Add(ActionButton(L("Marketplace"), () => Run(LoadMarketplace), true));
        bar.Add(ActionButton(L("Install Source…"), () => Run(async () =>
        {
            var dialog = new OpenFolderDialog { Title = L("Install Source…") };
            if (dialog.ShowDialog(this) != true) return;
            var request = new ExtensionImportRequest(dialog.FolderName, ReviewInstall);
            if (await library.ImportSourceAsync(request, lifetime.Token) != null) DidInstall();
        })));
        panel.Add(available);
        panel.Add(extensionList);
        return panel;
    }
    async Task LoadMarketplace()
    {
        available.Children.Clear();
        Report(L("Loading catalog…"));
        var entries = await library.FetchCatalogAsync(lifetime.Token);
        Report("");
        var card = available.Card();
        card.Add(Label(L("Marketplace"), 16, true));
        card.Add(Label(Catalog.Address, 12));
        foreach (var e in entries)
        {
            var row = card.Add(new WrapPanel());
            var found = library.Tools.Any(x => x.Id == e.Identifier);
            var btn = row.Add(ActionButton(e.DisplayName + "   " + e.Version + (found ? "   ✓" : ""), () => Run(async () =>
            {
                Report(L("Validating source…"));
                var candidate = await library.PreviewMarketplaceInstallAsync(MarketplaceInstallRequest.From(e), lifetime.Token);
                Report("");
                if (ReviewInstall(candidate.Context.Package) && await library.InstallReviewedMarketplaceToolAsync(candidate, lifetime.Token))
                    DidInstall();
            })));
            btn.IsEnabled = !found;
        }
    }
    bool ReviewInstall(Package p) => Confirm(L("Install Source…"), Review(p) + "\n\n" +
        Hint("Install this source disabled? Enable it separately after review.", "是否安装此源代码并保持停用？审核后可单独启用。"));
    void DidInstall()
    {
        available.Children.Clear();
        RefreshTools();
    }
    static string Review(Package p) => $"{p.Name}   {p.Version}\n{p.Id}\n\n{L("Requested permissions")}\n" +
        string.Join("\n", p.Permissions.Select(x => x switch
        {
            "ai.transform" => L("Send tool requests through your configured AI connection"),
            "selection.read" => L("Read selected text across apps"),
            "selection.replace" => L("Replace selected text only when you click Apply"),
            "selection.paste" => Hint("Paste is unavailable in this build.", "此版本不支持粘贴替换。"),
            "companion.message" => Hint("Separate browser approval required.", "浏览器连接需要单独授权。"),
            "ui.panel" => L("Show tool result panels"),
            _ => x
        }));
    void RefreshTools()
    {
        Presentation.DismissToolbar();
        tools.Children.Clear(); extensionList.Children.Clear();
        foreach (var id in library.Unavailable.ToArray())
        {
            var row = extensionList.Card();
            row.Add(Label(id + " · " + L("Needs attention")));
            row.Add(ActionButton(L("Reload"), () => Run(async () => { await library.ReloadAsync(id, lifetime.Token); RefreshTools(); })));
        }
        var installed = library.Tools;
        if (installed.Length == 0) extensionList.Add(Label(L("Browse the marketplace or install a source folder to add your first tool.")));
        var packages = library.Packages.ToDictionary(p => p.Id);
        foreach (var item in installed)
        {
            if (!packages.TryGetValue(item.Id, out var p)) continue;
            bool enabled = item.IsEnabled;
            var card = extensionList.Card();
            card.Add(Label(item.DisplayName + "   " + item.Version, 17, true));
            card.Add(Label(p.Localize(item.Summary, Design.Language)));
            var row = card.Add(new WrapPanel());
            void Edit(Func<Task> operation) => Run(async () =>
            {
                bool browser = library.Grant(p)?.Browser == true;
                try
                {
                    await operation();
                    if (browser) Register();
                }
                finally { RefreshTools(); available.Children.Clear(); }
            });
            row.Add(ActionButton(L(enabled ? "Disable" : "Enable"), () => Edit(async () =>
            {
                if (!enabled && !Confirm(L("Enable"), Review(p))) return;
                // A modal review can run a nested event loop. Approve only the exact package shown.
                Package.Require(library.Packages.Contains(p));
                await library.SetEnabledAsync(!enabled, p.Id, lifetime.Token);
            }), !enabled));
            row.Add(ActionButton(L("Reload"), () => Edit(() => library.ReloadAsync(p.Id, lifetime.Token))));
            row.Add(ActionButton(L("Edit Source"), () => Run(() =>
            {
                var directory = library.SourceURL(p.Id) ?? throw new DirectoryNotFoundException();
                Package.Require((File.GetAttributes(directory) & (FileAttributes.Directory | FileAttributes.ReparsePoint)) == FileAttributes.Directory);
                Process.Start(new ProcessStartInfo(directory) { UseShellExecute = true });
                return Task.CompletedTask;
            })));
            row.Add(ActionButton(L("Remove"), () => Edit(async () =>
            {
                if (Confirm(L("Remove"), p.Name + "\n" + Hint("Remove the tool and keep a backup of its source?", "移除工具并保留源代码备份？")))
                {
                    Package.Require(library.Packages.Contains(p));
                    await library.RemoveAsync(p.Id, lifetime.Token);
                }
            })));
            if (!enabled) continue;
            var settings = library.Settings(p.Id);
            foreach (var field in library.SettingsSchema(p.Id)?.Fields ?? [])
            {
                card.Add(Label(p.Localize(field.Label, Design.Language)));
                var choices = card.Add(new ComboBox
                {
                    ItemsSource = field.Options.Select(o => new Option(o.Value, p.Localize(o.Label, Design.Language))),
                    DisplayMemberPath = nameof(Option.Label),
                    SelectedValuePath = nameof(Option.Value),
                    SelectedValue = settings.GetValueOrDefault(field.Key, field.DefaultValue)
                });
                choices.SelectionChanged += (_, _) => Run(async () =>
                {
                    if (choices.SelectedValue is not string value) return;
                    Package.Require(library.Grant(p) != null);
                    await library.UpdateSettingAsync(field.Key, value, p.Id, lifetime.Token);
                });
            }
            if (p.Browsers.Count > 0)
            {
                bool approved = library.Grant(p)!.Browser;
                card.Add(ActionButton(L(approved ? "Disable" : "Allow Browser Companion") + (approved ? "  ·  " + L("Browser Companions") : ""),
                    () => Edit(() =>
                    {
                        if (!approved && !Confirm(L("Allow Browser Companion"), Review(p) + "\n\n" +
                            string.Join("\n", p.Browsers.Select(g => g.Browser.ToString().ToLowerInvariant() + "  " + g.Identifier)) + "\n\n" +
                            Hint("Register the native host for this Windows user? These extensions can send requests to your AI service.",
                                 "为当前 Windows 用户注册本机通信程序？这些浏览器扩展将能发送 AI 请求。"))) return Task.CompletedTask;
                        library.AllowBrowser(p, !approved);
                        try { Register(); }
                        catch { library.AllowBrowser(p, false); Register(); throw; }
                        return Task.CompletedTask;
                    }))).HorizontalAlignment = HorizontalAlignment.Left;
            }
            foreach (var c in p.Commands.Where(cmd => cmd.Trigger == "manual" && p.Has("ui.panel")))
                card.Add(ActionButton(p.Localize(c.Title, Design.Language), () => Presentation.ShowPreview(new(null, p, c))));
        }
        var actions = tools.Add(new WrapPanel());
        foreach (var (p, c) in SelectionTools())
            actions.Add(ActionButton(p.Localize(c.Title, Design.Language), () => TryLocal(p, c), true));
        hasSelectionTools = actions.Children.Count > 0;
        if (!hasSelectionTools) actions.Add(ActionButton(L("Extensions…"), () => Navigate(2), true));
    }
    IEnumerable<(Package, Command)> SelectionTools() =>
        from p in library.Packages
        where library.Grant(p) != null && p.Has("ui.panel")
        from c in p.Commands
        where c.Trigger == "selection"
        select (p, c);
    void Register() => BrowserBridge.Register(library.Root, library.Packages.Where(p => library.Grant(p)?.Browser == true).SelectMany(p => p.Browsers));

    private static readonly JsonSerializerOptions CompanionWire = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull
    };

    internal async Task<JsonObject> Receive(BrowserGrant caller, JsonObject request, CancellationToken token)
    {
        static JsonObject Wire<T>(T value) => JsonSerializer.SerializeToNode(value, CompanionWire)!.AsObject();
        static JsonObject Error(HostCompanionFailure code) =>
            Wire(new HostCompanionReply(Ok: false, Error: JsonNamingPolicy.CamelCase.ConvertName(code.ToString())));
        // Only the authenticated native bridge supplies the browser and companion identity.
        var route = new HostCompanionRoute((string?)request["extension"] ?? "", caller.Identifier, caller.Browser);
        var p = library.Packages.SingleOrDefault(p => p.Id == route.ExtensionID && p.Browsers.Contains(caller)
            && library.Grant(p)?.Browser == true);
        if ((string?)request["type"] is "watchStatus" or "getStatus")
            return Wire(new HostCompanionStatus(Type: HostCompanionStatus.DefaultType, Enabled: p != null));
        if (p == null || service == null) return Error(HostCompanionFailure.Unavailable);
        string? command = (string?)request["command"];
        if ((string?)request["type"] != "invoke" || command == null || request["payload"] is not JsonValue payload ||
            !p.Commands.Any(c => c.Trigger == "companion" && c.Identifier == command)) return Error(HostCompanionFailure.Invalid);
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token, token);
        deadline.CancelAfter(TimeSpan.FromSeconds(55));
        try
        {
            var invocation = new CompanionCommandRequest(route, command, payload.GetValue<string>(), new(p, service.TransformWorkerPayloadAsync));
            string text = await library.PerformCompanionCommandAsync(invocation, deadline.Token);
            return Wire(new HostCompanionReply(Ok: true, Payload: text));
        }
        catch (BusyException) { return Error(HostCompanionFailure.Busy); }
        catch { return Error(HostCompanionFailure.Failed); }
    }
}

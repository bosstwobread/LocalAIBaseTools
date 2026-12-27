using System.IO;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using static LocalAIBaseTools.Design;

namespace LocalAIBaseTools;

internal sealed partial class MainWindow : Window
{
    readonly IWindowsExtensionLibrary library;
    readonly bool testMode;
    readonly ISelectionService selection;
    readonly TextBlock status = Label("", 14, true);
    readonly StackPanel tools = new(), available = new(), extensionList = new();
    readonly TextBox input = new() { AcceptsReturn = true, Height = 132, MaxLength = 16000 };
    readonly ComboBox providers = new();
    readonly TextBox model = new() { MaxLength = 200, TextWrapping = TextWrapping.NoWrap };
    readonly PasswordBox key = new() { Padding = new(12, 8, 12, 8), MaxLength = 4096, Margin = new(0, 4, 0, 12) };
    readonly CancellationTokenSource lifetime = new();
    readonly Button[] navigation = new Button[3];
    readonly ContentControl content = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch };
    readonly List<UIElement> pages = [];
    readonly TextBlock active = Label("");
    IAnswerService? service;
    BrowserBridge? bridge;
    Window? preview;
    int page;

    public MainWindow(IWindowsExtensionLibrary library, bool testing = false)
    {
        this.library = library;
        testMode = testing;
        var platform = new WindowsSelection();
        selection = platform;
        Title = "WindowsHelper  •  LocalAI BaseTools";
        Width = 960; Height = 718; MinWidth = 760; MinHeight = 560;
        FontFamily = new("Segoe UI"); FontSize = 14; Foreground = Ink; Background = Design.Canvas;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        var frame = new DockPanel { Background = Design.Canvas };
        Content = frame;
        var side = frame.Add(new DockPanel { Width = 218, Background = Brushes.White });
        DockPanel.SetDock(side, Dock.Left);
        var foot = side.Add(new StackPanel { Margin = new(20) });
        DockPanel.SetDock(foot, Dock.Bottom);
        foot.Add(Label("LocalAI BaseTools", 13, true));
        foot.Add(Label("0.2.0  ·  Preview", 12));
        var nav = side.Add(new StackPanel { Margin = new(16, 25, 10, 0) });
        nav.Add(Label("WindowsHelper", 22, true));
        nav.Add(Label(L("Settings"), 13)).Margin = new(1, 0, 0, 22);
        var labels = new[] { L("General"), L("AI Connection"), L("Extensions") };
        for (int i = 0; i < labels.Length; i++)
        {
            var index = i;
            var item = nav.Add(ActionButton(labels[i], () => Navigate(index)));
            item.HorizontalContentAlignment = HorizontalAlignment.Left;
            item.Padding = new(10, 12, 10, 12);
            navigation[i] = item;
        }
        var right = frame.Add(new DockPanel { Margin = new(28, 16, 20, 12) });
        right.Add(status); DockPanel.SetDock(status, Dock.Bottom);
        right.Add(content);
        var home = new StackPanel();
        home.Add(Label(Hint("Text tools", "文本工具"), 26, true));
        home.Add(Label(ToolbarHint())).Margin = new(0, 2, 0, 16);
        var work = home.Card();
        work.Add(Label(Hint("Try a selection here", "在这里试用划词功能"), 17, true));
        work.Add(Label(Hint("Paste text and select the part you want to process.", "粘贴文本，再选中需要处理的部分。")));
        work.Add(input);
        work.Add(tools);
        var connection = home.Card();
        connection.Add(Label(L("AI Connection"), 16, true));
        connection.Add(active);
        connection.Add(ActionButton(L("Settings"), () => Navigate(1))).HorizontalAlignment = HorizontalAlignment.Left;
        pages.Add(Scroll(home));
        pages.Add(Scroll(Connections()));
        pages.Add(Scroll(Extensions()));
        Navigate(0);
        RefreshTools();
        if (!testing)
        {
            WatchSample();
            SourceInitialized += (_, _) =>
            {
                selection.StartAutomatic(new(() => hasSelectionTools && !lifetime.IsCancellationRequested, ShowTools, Presentation.DismissToolbar));
                platform.RegisterHotKey(this, Capture);
                bridge = new BrowserBridge((caller, request, token) => Dispatcher.InvokeAsync(() => Receive(caller, request, token)).Task.Unwrap());
            };
        }
        Closed += (_, _) => { lifetime.Cancel(); Presentation.DismissToolbar(); preview?.Close(); selection.Dispose(); bridge?.Dispose(); };
    }

    void Navigate(int index)
    {
        Presentation.DismissToolbar();
        page = index;
        for (int i = 0; i < navigation.Length; i++)
        {
            navigation[i].Foreground = i == page ? Blue : Slate;
            navigation[i].Background = i == page ? Design.Canvas : Brushes.Transparent;
        }
        content.Content = pages[index];
        Report("");
    }
    void Report(string value) => status.Text = value;
    static string Failure(Exception e) => e switch
    {
        AIProviderClient.ProviderError => e.Message,
        BusyException => L("This extension is already processing an action."),
        OperationCanceledException => L("Cancel"),
        _ => Hint("Unable to complete this action. Check permissions, the package and AI settings.",
            "操作未完成，请检查权限、扩展包和 AI 设置。")
    };
    async void Run(Func<Task> operation)
    {
        try { Report(""); await operation(); }
        catch (Exception e) { Report(Failure(e)); }
    }
    bool Confirm(string title, string details) =>
        MessageBox.Show(this, details, title, MessageBoxButton.OKCancel, MessageBoxImage.Question, MessageBoxResult.Cancel) == MessageBoxResult.OK;

    sealed record Preference(string Id, string Model);
    string PreferencePath => Path.Combine(library.Root, "connection.json");
    StackPanel Connections()
    {
        var panel = new StackPanel();
        panel.Add(Label(L("AI Connection"), 26, true));
        var card = panel.Card();
        card.Add(Label(L("AI service"), 15, true));
        card.Add(providers);
        var help = card.Add(Label(""));
        Button login = null!;
        login = card.Add(ActionButton(LoginLabel(), () => Run(async () =>
        {
            if (!login.IsEnabled) return;
            login.IsEnabled = false;
            Report(Hint("Complete sign-in in the Windows browser.", "请在 Windows 浏览器中完成登录。"));
            try
            {
                await CodexExecutable.SignInAsync(lifetime.Token);
                Report(Hint("Signed in. Test the connection and save.", "已登录，请测试连接并保存。"));
            }
            finally { login.IsEnabled = true; }
        })));
        login.HorizontalAlignment = HorizontalAlignment.Left;
        card.Add(Label(L("Model ID"), 15, true));
        card.Add(model);
        var keyLabel = card.Add(Label(L("API key"), 15, true));
        card.Add(key);
        providers.ItemsSource = AIProviderClient.Providers;
        providers.SelectionChanged += (_, _) =>
        {
            var p = (ProviderInfo)providers.SelectedItem;
            key.Clear();
            login.Visibility = p.Id == "chatgpt" ? Visibility.Visible : Visibility.Collapsed;
            key.Visibility = keyLabel.Visibility = p.RequiresKey ? Visibility.Visible : Visibility.Collapsed;
            model.Text = p.DefaultModel;
            help.Text = p.RequiresKey ? p.BaseUrl + "\n" + Hint("Keys stay in memory until you close the app. API calls may incur charges.",
                    "密钥仅在本次运行期间保留在内存中。API 请求可能产生费用。") :
                p.Local ? p.BaseUrl + "\n" + Hint("Start the local server and enter the installed model ID.", "请先启动本地服务并填写已安装的模型 ID。") :
                Hint("Uses the signed Windows Codex CLI. If you have already signed in, test the connection. Leave Model ID blank for the default.",
                    "使用已签名的 Windows 版 Codex CLI。已登录可直接测试连接，模型 ID 留空使用默认值。");
        };
        Preference? pref = null;
        if (File.Exists(PreferencePath))
            try { pref = JsonSerializer.Deserialize<Preference>(File.ReadAllBytes(PreferencePath)); } catch (JsonException) { }
        var chosen = AIProviderClient.Providers.FirstOrDefault(p => p.Id == pref?.Id) ?? AIProviderClient.Providers[0];
        providers.SelectedItem = chosen;
        if (pref != null && pref.Id == chosen.Id) model.Text = pref.Model;
        if (!chosen.RequiresKey) service = new AIProviderClient(chosen.Id, model.Text);
        active.Text = service == null ? L("Set Up…") :
            Hint("Selected provider · ", "已选择服务 · ") + chosen.Name;
        IAnswerService Draft()
        {
            var p = (ProviderInfo)providers.SelectedItem;
            var candidate = new AIProviderClient(p.Id, model.Text.Trim(), key.Password);
            try { candidate.Preflight(); }
            catch (InvalidOperationException ex) { throw new AIProviderClient.ProviderError(ex.Message); }
            return candidate;
        }
        var buttons = card.Add(new WrapPanel());
        buttons.Add(ActionButton(L("Test Connection"), () => Run(async () =>
        {
            var draft = Draft();
            Report(L("Checking connection…"));
            await draft.TestConnectionAsync(lifetime.Token);
            Report(L("Test passed. The provider returned a text answer."));
        })));
        buttons.Add(ActionButton(L("Save"), () => Run(() =>
        {
            var draft = Draft();
            var p = (ProviderInfo)providers.SelectedItem;
            File.WriteAllBytes(PreferencePath, JsonSerializer.SerializeToUtf8Bytes(new Preference(p.Id, model.Text.Trim())));
            preview?.Close();
            service = draft;
            active.Text = Hint("Selected provider · ", "已选择服务 · ") + p.Name;
            Report(L("In use") + "  ·  " + p.Name);
            return Task.CompletedTask;
        }), true));
        card.Add(Label(Hint("Test Connection sends a short sample. Save selects this provider for enabled tools.",
            "测试连接会发送一条简短示例。保存后，已启用的工具将使用此服务。"), 13));
        return panel;
    }
}

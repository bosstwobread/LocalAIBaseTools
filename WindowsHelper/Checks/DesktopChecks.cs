using System.Net;
using System.Net.Http;
using System.Text.Json.Nodes;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Automation;
using System.Windows.Interop;
using static LocalAIBaseTools.Design;

namespace LocalAIBaseTools;

internal sealed partial class MainWindow
{
    // Exercise the actual panel actions against a disposable editor owned by
    // this window. No global events, live AI, system clipboard or user files.
    internal async Task CheckEditorAsync()
    {
        if (!testMode) throw new InvalidOperationException();
        new WindowInteropHelper(this).EnsureHandle();
        // The installed app may already own the optional global shortcut.
        // Automatic detection must work independently of shortcut ownership.
        using (ISelectionService monitor = new WindowsSelection())
        {
            bool Start() => monitor.StartAutomatic(new(() => false, ShowTools, Presentation.DismissToolbar));
            Package.Require(Start() && !Start());
            monitor.StopAutomatic();
            Package.Require(Start());
        }
        foreach (var index in new[] { 1, 2, 0 })
        {
            Navigate(index);
            content.Measure(new Size(540, 440));
            content.Arrange(new Rect(0, 0, 540, 440));
            content.UpdateLayout();
        }
        var transport = new ExampleTransport();
        using var http = new HttpClient(transport);
        service = new AIProviderClient("ollama", "fixture", "", http);
        var editor = SelectionTools().Single(x => x.Item1.Has("selection.replace"));
        var reader = SelectionTools().Single(x => !x.Item1.Has("selection.replace"));
        Button SelectPhrase()
        {
            input.Text = "Does this come with tea?";
            input.Select(10, 9);
            ShowTools(new LocalSpan(input), new Point(120, 240));
            var buttons = (WrapPanel)((Border)idle!.Content).Child;
            Package.Require(preview == null && transport.Calls == 0 && buttons.Children.Count == 3);
            return buttons.Children.OfType<Button>().Single(b =>
                AutomationProperties.GetAutomationId(b) == "tool-" + reader.Item2.Identifier);
        }
        var staleTool = SelectPhrase();
        // A snapshot from the sample editor has no UIA proof. Even a valid
        // local selection cannot authorize a cross-process read or write.
        var localOnly = new LocalSpan(input);
        Package.Require(localOnly.Input == new CapabilitySelectionInput("come with", input.Text) &&
            localOnly.Text == localOnly.Input.Text && localOnly.Sentence == localOnly.Input.Sentence);
        Package.Require(localOnly.CanApply &&
            await selection.RevalidateAsync(new(localOnly), lifetime.Token) == null &&
            await selection.ApplyAsync(new(localOnly, "test"), lifetime.Token) == SelectionReplacementOutcome.Rejected &&
            input.Text == "Does this come with tea?");
        input.Select(0, 4);
        Package.Require(!localOnly.CanApply && localOnly.Input.Text == "come with");
        staleTool.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Package.Require(transport.Calls == 0 && preview == null && idle == null);
        var translate = SelectPhrase();
        translate.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        // A transport call happens before the worker finishes. Wait until the
        // result is committed before closing it and asking the same tool again.
        async Task<Button[]> Completed()
        {
            var panel = (DockPanel)preview!.Content;
            var buttons = (WrapPanel)panel.Children[2];
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(25));
            while (!buttons.Children.OfType<Button>().Any(b => AutomationProperties.GetAutomationId(b) == "copy-result"))
                await Task.Delay(20, timeout.Token);
            Package.Require(((TextBox)panel.Children[3]).Text == "TWO");
            return buttons.Children.OfType<Button>().ToArray();
        }
        await Completed();
        Package.Require(transport.Calls == 1 && idle == null && input.SelectedText == "come with");
        preview?.Close();
        async Task<Button[]> Open((Package, Command) tool)
        {
            input.Text = "One two three.";
            input.Select(4, 3);
            TryLocal(tool.Item1, tool.Item2);
            var buttons = await Completed();
            Package.Require(input.Text == "One two three.");
            return buttons;
        }
        static bool ApplyButton(Button b) => Equals(b.Content, L("Apply"));
        Package.Require(!(await Open(reader)).Any(ApplyButton));
        var stale = (await Open(editor)).Single(ApplyButton);
        input.Select(0, 3);
        stale.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Package.Require(input.Text == "One two three.");
        var approved = (await Open(editor)).Single(ApplyButton);
        approved.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Package.Require(input.Text == "One TWO three." && !approved.IsEnabled);
        preview?.Close();
    }

    sealed class ExampleTransport : HttpMessageHandler
    {
        public int Calls;
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            if (request.Method == HttpMethod.Post) Interlocked.Increment(ref Calls);
            string body = request.RequestUri!.AbsolutePath switch
            {
                "/api/tags" => """{"models":[{"name":"fixture"}]}""",
                "/api/chat" => """{"model":"fixture","done":true,"message":{"role":"assistant","content":"TWO"}}""",
                _ => throw new InvalidOperationException()
            };
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { RequestMessage = request, Content = new StringContent(body) });
        }
    }
}

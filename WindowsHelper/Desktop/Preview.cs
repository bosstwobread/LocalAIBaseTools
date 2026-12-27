using System.Windows.Automation;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using static LocalAIBaseTools.Design;

namespace LocalAIBaseTools;

internal sealed record SelectionPreviewRequest(SelectionSnapshot? Span, Package Chosen, Command Command, Point? Anchor = null);

internal sealed partial class MainWindow
{
    sealed class LocalSpan(TextBox editor) : SelectionSnapshot(editor.SelectedText, Context(editor))
    {
        readonly int start = editor.SelectionStart;
        readonly string before = editor.Text;
        static string? Context(TextBox editor)
        {
            int start = editor.SelectionStart, end = start + editor.SelectionLength;
            string value = editor.Text;
            while (start > 0 && editor.SelectionStart - start < 250 && !".!?。！？\r\n".Contains(value[start - 1])) start--;
            while (end < value.Length && end - editor.SelectionStart - editor.SelectionLength < 250)
                if (".!?。！？\r\n".Contains(value[end++])) break;
            if ((start > 0 && !".!?。！？\r\n".Contains(value[start - 1])) ||
                (end < value.Length && !".!?。！？\r\n".Contains(value[end - 1]))) return null;
            return end - start <= HostLimits.SentenceUTF16 && editor.SelectionLength <= HostLimits.PhraseUTF16 ? value[start..end] : null;
        }
        public override bool CanApply => editor.IsEnabled && !editor.IsReadOnly && editor.Text == before &&
            editor.SelectionStart == start && editor.SelectedText == Text;
        public bool Replace(string result)
        {
            if (!CanApply || editor.Text.Length - Text.Length + result.Length > editor.MaxLength) return false;
            editor.SelectedText = result;
            return true;
        }
    }
    void TryLocal(Package p, Command c)
    {
        if (input.SelectionLength == 0) { Report(Hint("Select some text first.", "请先选中文字。")); return; }
        Presentation.ShowPreview(new(new LocalSpan(input), p, c));
    }
    async void Capture()
    {
        Presentation.DismissToolbar();
        preview?.Close();
        var span = await selection.CaptureAsync(new SelectionCaptureRequest.HotKey(), lifetime.Token);
        if (lifetime.IsCancellationRequested) return;
        if (span == null) { Report(Hint("No readable selection. Try selecting text in the main window.", "无法读取选区，请在主窗口内选中文字。")); return; }
        if (hasSelectionTools) ShowTools(span, PointToScreen(new Point(ActualWidth / 2, ActualHeight / 2)));
        else Report(Hint("Enable a selection tool in Extensions.", "请先在扩展中启用划词工具。"));
    }

    void ISelectionPresentation.ShowPreview(SelectionPreviewRequest request)
    {
        var (span, chosen, command, anchor) = request;
        Presentation.DismissToolbar();
        preview?.Close();
        var window = new Window
        {
            Title = "WindowsHelper Result",
            Width = 475,
            Height = 326,
            MinWidth = 360,
            MinHeight = 225,
            ShowActivated = false,
            Topmost = true,
            ShowInTaskbar = false,
            Background = Design.Canvas,
            FontFamily = FontFamily,
            FontSize = 14,
            WindowStartupLocation = WindowStartupLocation.CenterScreen
        };
        preview = window;
        var cancel = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        window.SourceInitialized += (_, _) => KeepSourceFocus(window);
        window.Closed += (_, _) => { cancel.Cancel(); if (preview == window) preview = null; };
        var panel = new DockPanel { Margin = new(18) };
        window.Content = panel;
        var actions = panel.Add(new WrapPanel());
        DockPanel.SetDock(actions, Dock.Top);
        var feedback = panel.Add(Label(active.Text, 13));
        AutomationProperties.SetAutomationId(feedback, "result-status");
        DockPanel.SetDock(feedback, Dock.Bottom);
        var controls = panel.Add(new WrapPanel());
        DockPanel.SetDock(controls, Dock.Bottom);
        var output = panel.Add(new TextBox
        {
            IsReadOnly = true,
            IsReadOnlyCaretVisible = false,
            Background = Brushes.White,
            Text = span?.Text ?? "",
            FontSize = 16,
            Padding = new(14),
            Margin = new(0, 8, 0, 8)
        });
        AutomationProperties.SetAutomationId(output, "result-text");
        AutomationProperties.SetAutomationId(controls.Add(ActionButton(L("Cancel"), window.Close)), "close-result");
        async void Start(Package p, Command c)
        {
            actions.IsEnabled = false;
            var grant = library.Grant(p);
            try
            {
                if (service == null || grant == null) { feedback.Text = L("AI Connection") + " · " + L("Set Up…"); return; }
                feedback.Text = L("Working…");
                var invocation = new ExtensionCommandRequest(p, c.Trigger, c.Identifier,
                    span?.Text ?? "", span?.Sentence, service.TransformAsync);
                var result = await library.PerformCommandAsync(invocation,
                    partial => Dispatcher.InvokeAsync(() =>
                    {
                        if (!cancel.IsCancellationRequested && controls.Children.Count == 1 &&
                            ReferenceEquals(grant, library.Grant(p))) output.Text = (string)partial["text"]!;
                    }), cancel.Token);
                if (cancel.IsCancellationRequested) return;
                var text = result["text"]!.GetValue<string>();
                Package.Require(!string.IsNullOrWhiteSpace(text) && !text.Contains('\0') &&
                    Package.Utf8.GetByteCount(text) <= HostLimits.PanelBytes);
                output.Text = text;
                controls.Children.Clear();
                AutomationProperties.SetAutomationId(controls.Add(ActionButton(L("Copy"), () =>
                {
                    try { Clipboard.SetText(text); feedback.Text = L("Copied"); }
                    catch { feedback.Text = L("Retry"); }
                })), "copy-result");
                feedback.Text = p.Name;
                if (p.Has("selection.replace") && span != null)
                {
                    if (span.CanApply)
                    {
                        Button? apply = null;
                        apply = controls.Add(ActionButton(L("Apply"), async () =>
                        {
                            apply!.IsEnabled = false;
                            try
                            {
                                bool ok = ReferenceEquals(grant, library.Grant(p)) && span.CanApply &&
                                    (span is LocalSpan local ? local.Replace(text) :
                                        await selection.ApplyAsync(new(span, text), cancel.Token) == SelectionReplacementOutcome.Requested);
                                feedback.Text = ok ? Hint("Replacement requested. Check the original text.", "已请求替换，请检查原文。") :
                                    L("This app could not replace the selected text. Use Copy instead.");
                            }
                            catch { feedback.Text = L("This app could not replace the selected text. Use Copy instead."); }
                        }, true));
                        AutomationProperties.SetAutomationId(apply, "apply-result");
                    }
                    else feedback.Text = L("This app could not replace the selected text. Use Copy instead.");
                }
                AutomationProperties.SetAutomationId(controls.Add(ActionButton(L("OK"), window.Close)), "close-result");
            }
            catch (Exception e) { feedback.Text = Failure(e); }
        }
        actions.Add(Label(chosen.Name, 17, true));
        if (!testMode)
        {
            if (anchor.HasValue) PlaceNear(window, anchor.Value);
            else window.Show();
        }
        Start(chosen, command);
    }
}

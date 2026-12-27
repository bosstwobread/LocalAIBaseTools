// Disposable external editor fixture. No test hooks in WindowsHelper. This executable
// and its synthetic samples are never part of the product or its installer.
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Windows.Automation;
using System.Windows.Threading;

internal static class Program
{
    const string Toolbar = "WindowsHelper Toolbar", Result = "WindowsHelper Result";
    const string TranslationSample = "Does this laptop come with a keyboard?";
    const string Phrase = "come with";
    const string PolishSample = "She go to school every day.";
    const string Sample = TranslationSample + " " + PolishSample + " End.";
    static string stage = "arguments";
    static Process helper = null!;
    static uint thread;
    static nint owner, edit;

    [STAThread]
    public static int Main(string[] args)
    {
        if (args is not [_, _, _] || !int.TryParse(args[0], out int pid) ||
            Path.GetFileName(args[1]) != "WindowsHelper.exe" ||
            args[2] is not ("toolbar" or "live")) return 2;
        int result = 2;
        // Use physical desktop pixels for both EDIT coordinates and WPF button bounds.
        SetProcessDpiAwarenessContext(-4);
        SetThreadDpiAwarenessContext(-4);
        var dispatcher = Dispatcher.CurrentDispatcher;
        dispatcher.InvokeAsync(new Action(async () =>
        {
            try
            {
                stage = "integrity";
                using var current = WindowsIdentity.GetCurrent();
                Check(!new WindowsPrincipal(current).IsInRole(WindowsBuiltInRole.Administrator));
                stage = "expected-process";
                using var process = Process.GetProcessById(pid);
                helper = process;
                Check(helper.MainModule?.FileName?.Equals(args[1], StringComparison.OrdinalIgnoreCase) == true);
                thread = GetWindowThreadProcessId(helper.MainWindowHandle, out uint id);
                Check(thread != 0 && id == pid && !helper.HasExited);
                Check(OurPanel(Toolbar) == 0 && OurPanel(Result) == 0);
                await Exercise(args[2] == "live");
                result = 0;
            }
            catch (Exception e)
            {
                // A UI Automation error may include text. Never include provider output,
                // stack data, selected text or user data in logs.
                Console.WriteLine($"FAIL {stage} {e.GetType().Name}");
            }
            finally
            {
                if (Owned(owner)) DestroyWindow(owner);
                dispatcher.InvokeShutdown();
            }
        }));
        Dispatcher.Run();
        return result;
    }

    static void Check(bool condition)
    {
        if (!condition) throw new InvalidOperationException();
    }

    static bool Owned(nint handle) => handle != 0 && GetWindowThreadProcessId(handle, out uint pid) != 0 &&
        pid == Environment.ProcessId;

    static void Guard()
    {
        Check(!helper.HasExited && Owned(owner) && Owned(edit) && GetForegroundWindow() == owner && GetFocus() == edit);
    }

    static string SampleText()
    {
        Check(Owned(edit));
        var b = new StringBuilder(256);
        GetWindowTextW(edit, b, b.Capacity);
        return b.ToString();
    }

    static void RequireSelection(string word)
    {
        Guard();
        int start = Sample.IndexOf(word, StringComparison.Ordinal);
        long packed = (long)SendMessageW(edit, 0xb0, 0, 0); // EM_GETSEL
        Check(start >= 0 && SampleText() == Sample && packed == ((start + word.Length) << 16 | start));
    }

    static async Task Exercise(bool clickTools)
    {
        stage = "create-disposable-editor";
        SetThreadDpiAwarenessContext(-4);
        int width = Math.Min(GetSystemMetrics(0) - 80, 1000);
        Check(width >= 720);
        // One topmost STATIC window, with an editable single-line native child.
        owner = CreateWindowExW(8, "STATIC", "WindowsHelper · synthetic test", 0x80C00000, 30, 70, width, 118, 0, 0, 0, 0);
        Check(Owned(owner));
        edit = CreateWindowExW(0, "EDIT", Sample, 0x50800180, 10, 20, width - 42, 36, owner, 1, 0, 0);
        Check(Owned(edit) && SampleText() == Sample);
        SendMessageW(edit, 0x30, GetStockObject(17), 1); // WM_SETFONT, DEFAULT_GUI_FONT
        ShowWindow(owner, 5);
        SetFocus(edit);
        await Task.Delay(500);
        stage = "fixture-activation";
        if (GetForegroundWindow() != owner)
        {
            var activate = At(1);
            Check(Owned(edit) && WindowFromPoint(activate) == edit && Idle());
            Check(SetCursorPos(activate.X, activate.Y));
            await Task.Delay(110);
            Check(Owned(edit) && WindowFromPoint(activate) == edit && GetCursorPos(out var hit) && hit == activate && Idle());
            mouse_event(2, 0, 0, 0, 0);
            try { await Task.Delay(78); } finally { mouse_event(4, 0, 0, 0, 0); }
            await Task.Delay(360);
        }
        stage = "fixture-focus";
        Guard();
        await Drag(Phrase);
        Console.WriteLine("PASS own-edit-phrase-drag");
        var bar = await WaitPanel(Toolbar);
        stage = "auto-toolbar";
        Check(await Find(bar, "tool-translate") != null && await Find(bar, "tool-polish") != null);
        RequireSelection(Phrase);
        Check(OurPanel(Result) == 0);
        Console.WriteLine("PASS auto-selection-tools-before-click");
        if (!clickTools) return;
        await Invoke(bar, "tool-translate", Phrase);
        string translation = await Answer(Phrase, false);
        stage = "translation-sentence";
        int split = translation.IndexOf("整句翻译", StringComparison.Ordinal);
        bool label = split > 0;
        string sentence = label ? translation[split..] : "";
        bool translated = sentence.Contains("键盘") && (sentence.Contains("电脑") || sentence.Contains("笔记本"));
        Console.WriteLine($"CHECK contextual-translation label={label} sentence={translated}");
        Check(label && translated);
        RequireSelection(Phrase);
        await CloseResult();
        Console.WriteLine("PASS translation-context-and-read-only");
        await Task.Delay(450);
        await Drag(PolishSample);
        Console.WriteLine("PASS own-edit-sentence-drag");
        bar = await WaitPanel(Toolbar);
        await Invoke(bar, "tool-polish", PolishSample);
        string polished = await Answer(PolishSample, true);
        stage = "polish-preview";
        Check(polished.Contains("goes", StringComparison.OrdinalIgnoreCase) &&
            polished.Contains("school", StringComparison.OrdinalIgnoreCase) && !polished.Contains('\n') &&
            !polished.Contains('\r') && polished.Length <= 100);
        RequireSelection(PolishSample);
        Console.WriteLine("PASS polish-preview-before-apply");
        await Invoke(OurPanel(Result), "apply-result", PolishSample);
        stage = "polish-apply";
        var expected = Sample.Replace(PolishSample, polished, StringComparison.Ordinal);
        for (int i = 0; i < 50 && SampleText() == Sample; i++) await Task.Delay(100);
        Check(SampleText() == expected);
        Console.WriteLine("PASS polish-exact-selection-and-preserved-boundaries");
        await CloseResult();
    }

    // All points stay in our own Win32 control. A change of foreground app,
    // pointer position, capture ownership or control aborts immediately.
    static Point At(int index)
    {
        SetThreadDpiAwarenessContext(-4);
        var pos = (int)SendMessageW(edit, 0xd6, index, 0); // EM_POSFROMCHAR
        Check(pos >= 0);
        var point = new Point((short)pos, (short)(pos >> 16) + 7);
        Check(ClientToScreen(edit, ref point) && WindowFromPoint(point) == edit);
        return point;
    }

    static bool Idle() => !Down(1) && !Down(2) && !Down(4) && !Down(16) && !Down(17) && !Down(18) && !Down(91) && !Down(92);
    static bool Down(int key) => GetAsyncKeyState(key) < 0;
    static void CursorAt(Point point)
    {
        SetThreadDpiAwarenessContext(-4);
        Guard();
        Check(WindowFromPoint(point) == edit && GetCursorPos(out var actual) && actual == point);
    }

    static async Task Drag(string text)
    {
        stage = "mouse-start-focus";
        Guard();
        stage = "mouse-modifiers";
        Check(Idle());
        int index = Sample.IndexOf(text, StringComparison.Ordinal);
        stage = "mouse-anchor";
        var from = At(index);
        stage = "mouse-endpoint";
        var to = At(index + text.Length);
        Check(to.X > from.X + 10 && to.Y == from.Y);
        stage = "mouse-position";
        Check(SetCursorPos(from.X, from.Y));
        await Task.Delay(130);
        stage = "mouse-cursor";
        CursorAt(from);
        stage = "mouse-down";
        Check(Idle());
        SetCapture(edit);
        Check(GetCapture() == edit);
        bool pressed = false;
        try
        {
            CursorAt(from);
            mouse_event(2, 0, 0, 0, 0);
            pressed = true;
            await Task.Delay(110);
            var prior = from;
            for (int i = 1; i <= 5; i++)
            {
                stage = "mouse-drag";
                CursorAt(prior);
                Check(GetCapture() == edit && Down(1));
                var next = new Point(from.X + (to.X - from.X) * i / 5, from.Y);
                Check(WindowFromPoint(next) == edit && SetCursorPos(next.X, next.Y));
                prior = next;
                await Task.Delay(44);
            }
            CursorAt(to);
        }
        finally
        {
            if (pressed)
            {
                mouse_event(4, 0, 0, 0, 0);
                await Task.Delay(32);
            }
            if (GetCapture() == edit) ReleaseCapture();
        }
        await Task.Delay(85);
        stage = "mouse-verified-range";
        RequireSelection(text);
    }

    // Query only the tested app's thread and exact titled tool panels.
    static nint OurPanel(string name)
    {
        Check(!helper.HasExited);
        nint found = 0;
        EnumThreadWindows(thread, (handle, _) =>
        {
            if (!IsWindowVisible(handle) || GetWindowThreadProcessId(handle, out uint pid) != thread ||
                pid != helper.Id) return true;
            var title = new StringBuilder(128);
            GetWindowTextW(handle, title, title.Capacity);
            if (title.ToString() == name) found = handle;
            return true;
        }, 0);
        return found;
    }

    static async Task<nint> WaitPanel(string title)
    {
        stage = title == Toolbar ? "automatic-toolbar" : "result-window";
        for (int i = 0; i < 100; i++)
        {
            Guard();
            var handle = OurPanel(title);
            if (handle != 0) { await Task.Delay(230); return handle; }
            await Task.Delay(100);
        }
        throw new TimeoutException();
    }

    static Task<AutomationElement?> Find(nint panel, string id) => Task.Run(() =>
    {
        Check(panel != 0 && GetWindowThreadProcessId(panel, out uint pid) == thread && pid == helper.Id);
        var window = AutomationElement.FromHandle(panel);
        var e = window.FindFirst(TreeScope.Children, new PropertyCondition(AutomationElement.AutomationIdProperty, id));
        Check(e == null || e.Current.ProcessId == helper.Id);
        return e;
    });

    // Click only the preview's tested buttons. Check the same top-level window, button,
    // cursor and original selection again after hovering, just before the actual click.
    static async Task Invoke(nint panel, string id, string? selection)
    {
        stage = "action-" + id;
        var e = await Find(panel, id);
        Check(e != null && e.Current.IsEnabled && e.Current.ControlType == ControlType.Button);
        Guard();
        if (selection != null) RequireSelection(selection);
        Check(OurPanel(id.StartsWith("tool-") ? Toolbar : Result) == panel);
        SetThreadDpiAwarenessContext(-4);
        var rect = e!.Current.BoundingRectangle;
        Check(!rect.IsEmpty && !e.Current.IsOffscreen && rect.Width > 10 && rect.Height > 10);
        var center = new Point((int)(rect.Left + rect.Width / 2), (int)(rect.Top + rect.Height / 2));
        Check(WindowFromPoint(center) == panel && Idle());
        Check(SetCursorPos(center.X, center.Y));
        await Task.Delay(130);
        SetThreadDpiAwarenessContext(-4);
        Guard();
        if (selection != null) RequireSelection(selection);
        Check(OurPanel(id.StartsWith("tool-") ? Toolbar : Result) == panel && GetCursorPos(out var actual) && actual == center &&
            WindowFromPoint(center) == panel && Idle() && e.Current.IsEnabled && e.Current.BoundingRectangle == rect);
        mouse_event(2, 0, 0, 0, 0);
        try { await Task.Delay(70); } finally { mouse_event(4, 0, 0, 0, 0); }
    }

    static async Task<string> Answer(string selection, bool allowApply)
    {
        var panel = await WaitPanel(Result);
        stage = "wait-for-completed-result";
        var expires = Environment.TickCount64 + 171000;
        while (Environment.TickCount64 < expires)
        {
            RequireSelection(selection);
            Check(OurPanel(Result) == panel);
            var done = await Find(panel, "copy-result");
            if (done != null && done.Current.IsEnabled)
            {
                stage = "apply-eligibility";
                Check((await Find(panel, "apply-result") != null) == allowApply);
                var box = await Find(panel, "result-text");
                Check(box != null);
                string value = await Task.Run(() => ((ValuePattern)box!.GetCurrentPattern(ValuePattern.Pattern)).Current.Value);
                Check(value.Length > 0);
                return value;
            }
            var status = await Find(panel, "result-status");
            if (status != null)
            {
                // Match known application-owned error classes, never print their text.
                string state = status.Current.Name;
                string? failure = state switch
                {
                    _ when state.Contains("codex login", StringComparison.OrdinalIgnoreCase) => "chatgpt-login",
                    _ when state.Contains("tools are disabled") => "codex-feature-policy",
                    _ when state.Contains("default OpenAI provider") => "codex-configuration",
                    _ when state.Contains("Check the AI service") => "provider-failure",
                    _ when state.Contains("AI request timed out") => "provider-timeout",
                    _ when state.Contains("Unable to complete this action") || state.Contains("操作未完成") => "worker-failure",
                    _ when state.StartsWith("AI Connection") || state.StartsWith("AI 连接") => "missing-connection",
                    _ => null
                };
                if (failure != null)
                {
                    await CloseResult();
                    stage = failure;
                    throw new InvalidOperationException();
                }
            }
            await Task.Delay(250);
        }
        throw new TimeoutException();
    }

    static async Task CloseResult()
    {
        await Invoke(OurPanel(Result), "close-result", null);
        await Task.Delay(350);
        Check(OurPanel(Result) == 0);
    }

    [StructLayout(LayoutKind.Sequential)]
    readonly record struct Point(int X, int Y);
    delegate bool WindowCallback(nint hwnd, nint param);
    [DllImport("user32")] static extern bool EnumThreadWindows(uint tid, WindowCallback callback, nint param);
    [DllImport("user32")] static extern bool SetProcessDpiAwarenessContext(nint context);
    [DllImport("user32")] static extern nint SetThreadDpiAwarenessContext(nint context);
    [DllImport("user32")] static extern nint GetForegroundWindow();
    [DllImport("user32")] static extern nint GetFocus();
    [DllImport("user32")] static extern nint GetCapture();
    [DllImport("user32")] static extern nint SetCapture(nint hwnd);
    [DllImport("user32")] static extern bool ReleaseCapture();
    [DllImport("user32")] static extern uint GetWindowThreadProcessId(nint hwnd, out uint pid);
    [DllImport("user32")] static extern nint SetFocus(nint hwnd);
    [DllImport("user32")] static extern bool ShowWindow(nint hwnd, int mode);
    [DllImport("user32")] static extern bool DestroyWindow(nint hwnd);
    [DllImport("user32")] static extern bool IsWindowVisible(nint hwnd);
    [DllImport("user32")] static extern int GetSystemMetrics(int index);
    [DllImport("user32")] static extern bool GetCursorPos(out Point pos);
    [DllImport("user32")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32")] static extern bool ClientToScreen(nint hwnd, ref Point point);
    [DllImport("user32")] static extern nint WindowFromPoint(Point pos);
    [DllImport("user32")] static extern short GetAsyncKeyState(int key);
    [DllImport("user32")] static extern void mouse_event(uint flags, uint x, uint y, uint data, nuint extra);
    [DllImport("gdi32")] static extern nint GetStockObject(int which);
    [DllImport("user32", CharSet = CharSet.Unicode, ExactSpelling = true)] static extern int GetWindowTextW(nint hwnd, StringBuilder text, int count);
    [DllImport("user32", ExactSpelling = true)] static extern nint SendMessageW(nint hwnd, uint msg, nint wParam, nint lParam);
    [DllImport("user32", CharSet = CharSet.Unicode, ExactSpelling = true)]
    static extern nint CreateWindowExW(uint exStyle, string className, string text, uint style,
        int x, int y, int width, int height, nint parent, nint menu, nint instance, nint param);
}

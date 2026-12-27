using System;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Threading;

namespace LocalAIBaseTools;

internal sealed partial class WindowsSelection
{
    // A UIA provider can synchronously send messages back to the edit's owner.
    // Use a separate thread with a dispatcher, never a real foreground field.
    public static async Task<bool> SelfTestUiaAsync()
    {
        var done = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            var loop = Dispatcher.CurrentDispatcher;
            loop.InvokeAsync(new Action(async () =>
            {
                try { done.TrySetResult(await Native.CheckUia()); }
                catch (Exception) { done.TrySetResult(false); }
                finally { loop.InvokeShutdown(); }
            }));
            Dispatcher.Run();
        })
        { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        try { return await done.Task.WaitAsync(TimeSpan.FromSeconds(7)); }
        catch (TimeoutException) { return false; }
    }

    // No foreground interaction. This test never reads or edits an existing window.
    public static Task<bool> SelfTestAsync() => Task.Run(() =>
        CheckGestures() && Phrase("come with") && !Phrase("come with?") &&
        ExtractSentence("Start. Does this ", "come with", " tea? End.") == "Does this come with tea?" &&
        ExtractSentence("你好。请", "翻译", "这句话。谢谢") == "请翻译这句话。" &&
        ExtractSentence(new string('x', Margin), "test", ".") == null &&
        ExtractSentence("please ", "test", new string('x', Margin)) == null &&
        ExtractSentence("", "come with", ".") == null &&
        Native.CheckDisposableEdit());

    private static bool CheckGestures()
    {
        var g = new Gestures(500, 3, 3, 4, 4);
        var focus = new Focus(1, 2, 3, 4, 5);
        var cursor = new Point(70, 80);
        int Click(nint target, long time, bool start = false, bool end = false)
        {
            g.Press(target, cursor, time, start);
            return g.Release(cursor, end);
        }

        // Ordinary clicks and a second click in a different control are inert.
        if (Click(1, 0) != 0 || Click(2, 100) != 0 || Click(2, 700) != 0 ||
            Click(2, 800) != 120 || Click(2, 900) != 120 || g.Release(cursor, false) != 0) return false;
        if (Click(1, 1000, start: true) != 120 || Click(1, 1800, end: true) != 120) return false;
        g.Press(1, cursor, 2500, false);
        if (g.Release(new Point(69, 82), false) != 0) return false;
        g.Press(1, cursor, 3100, false);
        if (g.Release(new Point(55, 80), false) != 140 || Click(1, 3200) != 0) return false;
        g.Press(1, cursor, 3400, false);
        g.Reset();
        if (g.Release(cursor, false) != 0 || g.FinishKey(false, false) != null) return false;

        foreach (bool ctrlFirst in new[] { true, false })
        {
            g.Latch('A', focus);
            if (g.FinishKey(true, true) != null || g.FinishKey(ctrlFirst, !ctrlFirst) != null ||
                g.FinishKey(false, false) != focus || g.FinishKey(false, false) != null) return false;
        }
        g.Latch(37, focus);
        if (g.FinishKey(true, false) != null || g.FinishKey(false, false) != focus) return false;
        g.Latch(39, focus);
        g.DetachKey();
        if (g.Key == 0 || g.FinishKey(true, false) != null ||
            g.FinishKey(false, false) != null || g.Key != 0) return false;
        g.Latch('A', focus);
        g.CancelKey();
        return g.FinishKey(false, false) == null;
    }

    private static partial class Native
    {
        [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern nint CreateWindowExW(uint exStyle, string className, string text, uint style, int x, int y,
            int width, int height, nint parent, nint menu, nint instance, nint param);
        [DllImport("user32.dll")] private static extern bool DestroyWindow(nint hwnd);
        [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern int GetWindowTextW(nint hwnd, StringBuilder text, int count);
        [DllImport("user32.dll")] private static extern nint SendMessageW(nint hwnd, uint msg, nint start, nint end);

        private static nint Fixture(string text, out nint parent)
        {
            const uint popup = 0x80000000, child = 0x40000000, visible = 0x10000000, keepSelection = 0x100;
            // The parent stays hidden. Its child is a regular Unicode EDIT.
            parent = CreateWindowExW(0, "STATIC", "", popup, 0, 0, 400, 60, 0, 0, 0, 0);
            if (parent == 0) return 0;
            var edit = CreateWindowExW(0, "EDIT", text, child | visible | keepSelection,
                0, 0, 360, 30, parent, 1, 0, 0);
            if (edit == 0) DestroyWindow(parent);
            return edit;
        }

        internal static async Task<bool> CheckUia()
        {
            const string sentence = "Does this come with tea?";
            var edit = Fixture(sentence, out var parent);
            if (edit == 0) return false;
            try
            {
                SendMessageW(edit, 0xb1, 10, 19);
                return await Task.Run(() =>
                {
                    var field = AutomationElement.FromHandle(edit);
                    return field.Current.ProcessId == Environment.ProcessId &&
                        field.Current.NativeWindowHandle == edit && field.Current.ControlType == ControlType.Edit &&
                        field.Current.IsEnabled && field.GetRuntimeId().Length > 0 &&
                        field.GetCurrentPropertyValue(AutomationElement.IsPasswordProperty, true) is false &&
                        field.TryGetCurrentPattern(TextPattern.Pattern, out var raw) && raw is TextPattern pattern &&
                        pattern.GetSelection() is [var span] && span.GetText(10) == "come with" &&
                        ReadSentence(span, "come with") == sentence &&
                        pattern.GetSelection() is [var repeated] && repeated.Compare(span) &&
                        AutomationElement.FromHandle(edit).GetCurrentPattern(TextPattern.Pattern)
                            is TextPattern current && current.GetSelection() is [var fresh] && fresh.Compare(span);
                });
            }
            finally { DestroyWindow(parent); }
        }

        internal static bool CheckDisposableEdit()
        {
            const uint setSelection = 0xb1;
            const string sample = "left word word right";
            var edit = Fixture(sample, out var parent);
            if (edit == 0) return false;
            try
            {
                bool Owned() => GetWindowThreadProcessId(edit, out var owner) != 0 && owner == Environment.ProcessId;
                bool Matches(string expected)
                {
                    var buffer = new StringBuilder(64);
                    return Owned() && GetWindowTextW(edit, buffer, buffer.Capacity) == expected.Length &&
                           buffer.ToString() == expected;
                }
                void Select(int start, int end) => SendMessageW(edit, setSelection, start, end);

                if (!Matches(sample) || !Writable(edit)) return false;
                Select(5, 9);
                var expected = new EditRange(5, 9);
                if (Selection(edit) != expected || Replace(edit, expected, "skipped", () => false)) return false;
                Select(10, 14);
                if (Replace(edit, expected, "skipped", Owned) || !Matches(sample)) return false;
                Select(5, 5);
                if (Selection(edit) != null || Replace(edit, expected, "skipped", Owned)) return false;
                Select(5, 9);
                SendMessageW(edit, 0xcf /* EM_SETREADONLY */, 1, 0);
                if (Writable(edit) || Replace(edit, expected, "skipped", Owned)) return false;
                SendMessageW(edit, 0xcf, 0, 0);
                SendMessageW(edit, 0xcc /* EM_SETPASSWORDCHAR */, '*', 0);
                if (Selection(edit) != null || Replace(edit, expected, "skipped", Owned)) return false;
                SendMessageW(edit, 0xcc, 0, 0);
                Select(5, 9);
                if (!Replace(edit, expected, "世界", Owned) || !Matches("left 世界 word right")) return false;
                Select(0, 18);
                return Replace(edit, new EditRange(0, 18), "done", Owned) && Matches("done");
            }
            finally { DestroyWindow(parent); }
        }
    }
}

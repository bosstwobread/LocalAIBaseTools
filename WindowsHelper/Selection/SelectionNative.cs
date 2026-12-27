using System;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace LocalAIBaseTools;

internal sealed partial class WindowsSelection
{
    private readonly record struct Focus(uint Pid, long Launch, uint Thread, nint Window, nint Control);
    private readonly record struct EditRange(int Start, int End)
    {
        public int Length => End - Start;
    }

    private static partial class Native
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct GuiThreadInfo
        {
            public int Size, Flags;
            public nint Active, Focus, Capture, MenuOwner, MoveSize, Caret;
            public int Left, Top, Right, Bottom;
        }

        [DllImport("user32.dll")] internal static extern bool RegisterHotKey(nint hwnd, int id, uint modifiers, uint key);
        [DllImport("user32.dll")] internal static extern bool UnregisterHotKey(nint hwnd, int id);
        [DllImport("user32.dll")] private static extern nint GetForegroundWindow();
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(nint hwnd, out uint pid);
        [DllImport("user32.dll")] private static extern bool GetGUIThreadInfo(uint id, ref GuiThreadInfo info);
        [DllImport("user32.dll")] private static extern nint GetAncestor(nint hwnd, uint flags);
        [DllImport("user32.dll")] private static extern bool IsChild(nint parent, nint child);
        [DllImport("user32.dll")] private static extern bool IsWindowEnabled(nint hwnd);
        [DllImport("user32.dll")] private static extern bool IsWindowUnicode(nint hwnd);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(nint hwnd, StringBuilder name, int count);
        [DllImport("user32.dll")] private static extern int GetWindowLongW(nint hwnd, int index);
        [DllImport("user32.dll")] private static extern int SetWindowLongW(nint hwnd, int index, int value);
        [DllImport("user32.dll")] private static extern nint SendMessageTimeoutW(nint hwnd, uint msg, nint wParam, nint lParam, uint flags, uint timeout, out nuint result);
        [DllImport("user32.dll", EntryPoint = "SendMessageTimeoutW", ExactSpelling = true, CharSet = CharSet.Unicode)]
        private static extern nint ReplaceSelection(nint hwnd, uint msg, nint wParam, string replacement, uint flags, uint timeout, out nuint result);
        [DllImport("kernel32.dll")] private static extern SafeProcessHandle OpenProcess(uint rights, bool inherit, uint pid);
        [DllImport("kernel32.dll")] private static extern bool GetProcessTimes(SafeProcessHandle process, out long start, out long exit, out long kernel, out long user);
        [DllImport("advapi32.dll")] private static extern bool OpenProcessToken(SafeProcessHandle process, uint rights, out SafeAccessTokenHandle token);
        [DllImport("advapi32.dll")] private static extern bool GetTokenInformation(SafeAccessTokenHandle token, int field, out uint value, uint size, out uint returned);

        // A PID can be reused. Require a live, non-elevated source and proof
        // of the same launch throughout. Query only, no privileged retries.
        private static long? ProcessLaunch(uint pid)
        {
            const uint queryLimitedInformation = 0x1000, queryToken = 0x8;
            const int tokenElevation = 20;
            using var process = OpenProcess(queryLimitedInformation, false, pid);
            if (process.IsInvalid || !GetProcessTimes(process, out long start, out _, out _, out _) ||
                start <= 0 || !OpenProcessToken(process, queryToken, out var token)) return null;
            using (token)
            {
                return GetTokenInformation(token, tokenElevation, out var elevated, sizeof(uint), out var size) &&
                    size == sizeof(uint) && elevated == 0 ? start : null;
            }
        }

        public static void PreventActivation(nint window)
        {
            const int extendedStyle = -20, noActivate = 0x08000000;
            SetWindowLongW(window, extendedStyle, GetWindowLongW(window, extendedStyle) | noActivate);
        }

        public static Focus? Focused()
        {
            var window = GetForegroundWindow();
            if (window == 0) return null;
            var thread = GetWindowThreadProcessId(window, out var pid);
            var gui = new GuiThreadInfo { Size = Marshal.SizeOf<GuiThreadInfo>() };
            if (pid == 0 || thread == 0 || !GetGUIThreadInfo(thread, ref gui) ||
                gui.Active != window || gui.Focus == 0 || gui.MenuOwner != 0 || gui.MoveSize != 0 ||
                GetAncestor(gui.Focus, 2 /* GA_ROOT */) != window ||
                GetWindowThreadProcessId(gui.Focus, out var owner) != thread || pid != owner ||
                !IsWindowEnabled(window) || !IsWindowEnabled(gui.Focus) || ProcessLaunch(pid) is not { } launch)
                return null;
            return new Focus(pid, launch, thread, window, gui.Focus);
        }

        public static bool IsEdit(nint control)
        {
            var name = new StringBuilder(64);
            return GetClassName(control, name, name.Capacity) > 0 &&
                name.ToString().Equals("Edit", StringComparison.OrdinalIgnoreCase);
        }

        public static bool MatchesFocus(nint handle, Focus origin) =>
            handle == origin.Control || (GetAncestor(handle, 2 /* GA_ROOT */) == origin.Window &&
                GetWindowThreadProcessId(handle, out var pid) == origin.Thread && pid == origin.Pid &&
                IsChild(handle, origin.Control));

        private const int Style = -16, Password = 0x20, ReadOnly = 0x800, Multiline = 0x4;
        private const uint TimeoutFlags = 0x01 | 0x02 | 0x20; // BLOCK | ABORTIFHUNG | ERRORONEXIT

        public static bool Writable(nint control)
        {
            var style = GetWindowLongW(control, Style);
            return style != 0 && (style & (Password | ReadOnly)) == 0 &&
                IsWindowUnicode(control) && IsWindowEnabled(control) && IsEdit(control);
        }

        public static EditRange? Selection(nint control)
        {
            const uint passwordCharacter = 0xd2, getSelection = 0xb0;
            var style = GetWindowLongW(control, Style);
            if (style == 0 || (style & Password) != 0 || !IsEdit(control) ||
                SendMessageTimeoutW(control, passwordCharacter, 0, 0, TimeoutFlags, 100, out var mask) == 0 ||
                mask != 0 || SendMessageTimeoutW(control, getSelection, 0, 0, TimeoutFlags, 100, out var packed) == 0 ||
                packed >= uint.MaxValue) return null;
            // EM_GETSEL returns -1 for positions over 65535. Reject those
            // instead of inferring offsets or reading the surrounding field.
            int start = (int)(packed & 0xffff), end = (int)(packed >> 16);
            return start < end && end - start <= SelectionLimit ? new EditRange(start, end) : null;
        }

        public static bool Replace(nint control, EditRange expected, string replacement, Func<bool> stillFocused)
        {
            const uint replaceSelection = 0xc2;
            if (!Writable(control) || ((GetWindowLongW(control, Style) & Multiline) == 0 &&
                (replacement.Contains('\n') || replacement.Contains('\r'))) ||
                Selection(control) != expected || !stillFocused()) return false;

            // This message has no success result. True means one request was
            // delivered. Never retry on timeout, even if the caret looks stale.
            return ReplaceSelection(control, replaceSelection, 1, replacement, TimeoutFlags, 350, out _) != 0;
        }
    }
}

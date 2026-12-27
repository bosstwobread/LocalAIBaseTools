using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Threading;

namespace LocalAIBaseTools;

internal sealed partial class WindowsSelection
{
    private AutomaticSelection? automatic;

    private sealed record GestureRequest(long Id, Focus Focus, Point? Pointer, long Due) : SelectionCaptureRequest;

    public bool StartAutomatic(SelectionObservationRequest request)
    {
        if (disposed || automatic != null) return false;
        automatic = new AutomaticSelection(this, request.Enabled, request.Show, request.HideIdle);
        return true;
    }

    public void StopAutomatic()
    {
        automatic?.Dispose();
        automatic = null;
    }

    // No global keyboard hook, raw keystrokes, clipboard access or UIA polling.
    // Sample only the gesture buttons/modifiers and the keys of a selection
    // chord. A completed gesture grants at most one bounded UIA capture.
    private sealed class AutomaticSelection : IDisposable
    {
        private readonly WindowsSelection owner;
        private readonly Func<bool> enabled;
        private readonly Action<SelectionSnapshot, Point> show;
        private readonly Action hideIdle;
        private readonly DispatcherTimer timer;
        private readonly Gestures gestures = new(Native.GetDoubleClickTime(),
            Native.GetSystemMetrics(36) / 2, Native.GetSystemMetrics(37) / 2,
            Native.GetSystemMetrics(68), Native.GetSystemMetrics(69));
        private readonly int primary = Native.GetSystemMetrics(23) == 0 ? 1 : 2;
        private GestureRequest? pending;
        private bool active, fetching, armed, wasPressed, wasCtrl, wasCancel;
        private Focus? origin, downOrigin;
        private nint downTarget;

        public AutomaticSelection(WindowsSelection owner, Func<bool> enabled,
            Action<SelectionSnapshot, Point> show, Action hideIdle)
        {
            this.owner = owner;
            this.enabled = enabled;
            this.show = show;
            this.hideIdle = hideIdle;
            timer = new DispatcherTimer(DispatcherPriority.Input) { Interval = TimeSpan.FromMilliseconds(16) };
            timer.Tick += Tick;
            timer.Start();
        }

        public void Dispose()
        {
            timer.Stop();
            timer.Tick -= Tick;
            Reset();
        }

        private void Reset()
        {
            gestures.Reset();
            downTarget = 0;
            downOrigin = null;
            Dismiss(invalidate: active);
            active = false;
        }

        private void Dismiss(bool invalidate)
        {
            if (invalidate) Interlocked.Increment(ref owner.generation);
            pending = null;
            origin = null;
            if (armed) hideIdle();
            armed = false;
        }

        private void Schedule(Focus source, Point? point, int delay)
        {
            if (source.Pid == Environment.ProcessId) return;
            origin = source;
            pending = new(Interlocked.Increment(ref owner.generation), source, point, Environment.TickCount64 + delay);
        }

        private void Tick(object? sender, EventArgs args)
        {
            if (owner.disposed || !enabled())
            {
                if (active) Reset();
                return;
            }
            bool pressed = Native.Down(primary);
            bool ctrl = Native.Down(17);
            bool shift = Native.Down(16);
            bool cancel = Native.Down(3 - primary) || Native.Down(4) || Native.Down(27) ||
                Native.Down(18) || Native.Down(91) || Native.Down(92);
            bool down = pressed && !wasPressed, up = !pressed && wasPressed;
            bool suppress = ctrl && !wasCtrl, dismiss = cancel && !wasCancel;
            wasPressed = pressed;
            wasCtrl = ctrl;
            wasCancel = cancel;
            if (!active)
            {
                active = true;
                return;
            }

            if (origin is { } prior && !Native.SameFocus(prior)) Dismiss(invalidate: true);
            if (suppress) Dismiss(invalidate: false);
            if (cancel)
            {
                if (dismiss) Dismiss(invalidate: false);
                gestures.Reset();
                downTarget = 0;
                downOrigin = null;
                return;
            }

            if (down)
            {
                gestures.CancelKey();
                downTarget = Native.PointerTarget(out var start);
                if (downTarget == 0 || Native.IsOurs(downTarget))
                {
                    // The nonactivating toolbar and preview must never invalidate
                    // the source when clicking a command, Copy, or Apply.
                    gestures.Reset();
                    downTarget = 0;
                    return;
                }
                Dismiss(invalidate: true);
                downOrigin = Native.Focused();
                gestures.Press(downTarget, start, Environment.TickCount64, shift);
            }
            if (pressed)
            {
                if (downOrigin is { } held && !Native.SameFocus(held))
                {
                    gestures.Reset();
                    downTarget = 0;
                }
                return;
            }
            if (up)
            {
                var target = downTarget;
                downTarget = 0;
                if (target == 0) return;
                var endTarget = Native.PointerTarget(out var end);
                var delay = gestures.Release(end, shift);
                if (!ctrl && delay > 0 && downOrigin is { } source && Native.Focused() == source &&
                    Native.AtSource(target, source) && Native.AtSource(endTarget, source))
                    Schedule(source, end, delay);
                return;
            }

            if (gestures.KeyFocus is { } latched && !Native.SameFocus(latched))
                gestures.DetachKey();
            int key = gestures.Key;
            if (key == 0)
            {
                if (ctrl && !shift && Native.Down('A')) key = 'A';
                else if (shift)
                    for (int nav = 33; nav <= 40; nav++) // Page Up/Down, End/Home and arrows
                        if (Native.Down(nav)) { key = nav; break; }
                if (key != 0)
                {
                    var focus = Native.Focused();
                    if (focus?.Pid == Environment.ProcessId) focus = null;
                    if (focus != null) Dismiss(invalidate: true);
                    gestures.Latch(key, focus);
                }
            }
            else if (gestures.FinishKey(Native.Down(key), ctrl) is { } keyboard && Native.Focused() == keyboard)
                Schedule(keyboard, null, 140);

            if (pending is not { } request || fetching || ctrl || Environment.TickCount64 < request.Due) return;
            if (!owner.Current(request.Id) || Native.Focused() != request.Focus)
            {
                Dismiss(invalidate: false);
                return;
            }
            _ = PublishAsync(owner, request);
        }

        private async Task PublishAsync(ISelectionService service, GestureRequest request)
        {
            fetching = true;
            try
            {
                var span = await service.CaptureAsync(request, CancellationToken.None);
                if (pending != request) return;
                pending = null;
                if (span is not Snapshot captured || !owner.Current(request.Id) || !enabled() ||
                    Native.Down(primary) || Native.Down(17) || Native.Focused() != request.Focus) return;
                var anchor = request.Pointer ?? captured.Anchor;
                if (!anchor.HasValue && Native.PointerTarget(out var point) != 0) anchor = point;
                if (!anchor.HasValue) return;
                armed = true;
                show(span, anchor.Value);
            }
            finally { fetching = false; }
        }
    }

    // Gesture state contains no text. A modifier release without a latched
    // selection chord can never produce a request.
    private sealed class Gestures(uint interval, int doubleWidth, int doubleHeight, int dragWidth, int dragHeight)
    {
        private nint target;
        private Point start;
        private long time;
        private int count;
        private bool extend, pressed;
        public int Key { get; private set; }
        public Focus? KeyFocus { get; private set; }

        public void Reset()
        {
            CancelKey();
            target = 0;
            pressed = false;
            count = 0;
        }

        public void Press(nint window, Point point, long now, bool shift)
        {
            count = target == window && count < 3 && now - time <= interval &&
                Math.Abs(point.X - start.X) <= doubleWidth && Math.Abs(point.Y - start.Y) <= doubleHeight
                ? count + 1 : 1;
            start = point;
            target = window;
            time = now;
            extend = shift;
            pressed = true;
        }

        public int Release(Point point, bool shift)
        {
            if (target == 0 || !pressed) return 0;
            pressed = false;
            if (Math.Abs(point.X - start.X) >= Math.Max(2, dragWidth) ||
                Math.Abs(point.Y - start.Y) >= Math.Max(2, dragHeight))
            {
                Reset();
                return 140;
            }
            return count > 1 || extend || shift ? 120 : 0;
        }

        public void CancelKey()
        {
            Key = 0;
            KeyFocus = null;
        }

        // Once focus has changed, consume the rest of this chord without
        // latching the held selection key again in a different window.
        public void DetachKey() => KeyFocus = null;

        public void Latch(int key, Focus? focus)
        {
            Reset();
            Key = key;
            KeyFocus = focus;
        }

        public Focus? FinishKey(bool held, bool ctrl)
        {
            if (Key == 0 || held || ctrl) return null;
            var focus = KeyFocus;
            CancelKey();
            return focus;
        }
    }

    private static partial class Native
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct Pixel { public int X, Y; }

        [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
        [DllImport("user32.dll")] private static extern bool GetCursorPos(out Pixel point);
        [DllImport("user32.dll")] private static extern nint WindowFromPoint(Pixel point);
        [DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);
        [DllImport("user32.dll")] public static extern uint GetDoubleClickTime();
        public static bool Down(int key) => GetAsyncKeyState(key) < 0;

        public static nint PointerTarget(out Point location)
        {
            bool ok = GetCursorPos(out var p);
            location = new Point(p.X, p.Y);
            return ok ? WindowFromPoint(p) : 0;
        }

        public static bool IsOurs(nint target) =>
            GetWindowThreadProcessId(target, out var pid) != 0 && pid == Environment.ProcessId;

        public static bool AtSource(nint target, Focus source) =>
            target != 0 && GetWindowThreadProcessId(target, out var pid) == source.Thread && pid == source.Pid &&
            (target == source.Control || IsChild(source.Control, target));

        // No text, process token or accessibility queries on idle ticks.
        public static bool SameFocus(Focus prior)
        {
            var gui = new GuiThreadInfo { Size = Marshal.SizeOf<GuiThreadInfo>() };
            return GetForegroundWindow() == prior.Window && GetGUIThreadInfo(prior.Thread, ref gui) &&
                gui.Active == prior.Window && gui.Focus == prior.Control;
        }
    }
}

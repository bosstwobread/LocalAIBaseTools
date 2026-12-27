using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using static LocalAIBaseTools.Design;

namespace LocalAIBaseTools;

internal sealed record SelectionToolbarRequest(SelectionSnapshot Span, Point Anchor);

internal sealed partial class MainWindow : ISelectionPresentation
{
    ISelectionPresentation Presentation => this;

    Window? idle;
    bool hasSelectionTools;
    long toolbarSequence;
    readonly DispatcherTimer localDelay = new() { Interval = TimeSpan.FromMilliseconds(140) };

    void ISelectionPresentation.DismissToolbar()
    {
        toolbarSequence++;
        localDelay.Stop();
        var previous = idle;
        idle = null;
        previous?.Close();
    }

    // Only react to the built-in sample field's own explicit mouse/keyboard selections.
    void WatchSample()
    {
        bool pressed = false, keyboard = false;
        Point start = default;
        bool multiple = false;
        input.PreviewMouseLeftButtonDown += (_, e) =>
        {
            Presentation.DismissToolbar();
            pressed = true;
            start = e.GetPosition(input);
            multiple = e.ClickCount >= 2 || Keyboard.Modifiers.HasFlag(ModifierKeys.Shift);
        };
        input.AddHandler(Mouse.PreviewMouseUpEvent, new MouseButtonEventHandler((_, e) =>
        {
            if (e.ChangedButton != MouseButton.Left || !pressed) return;
            pressed = false;
            if (multiple || (e.GetPosition(input) - start).Length >= 3) localDelay.Start();
        }), true);
        input.PreviewKeyDown += (_, e) =>
        {
            Presentation.DismissToolbar();
            keyboard = (e.Key == Key.A && Keyboard.Modifiers == ModifierKeys.Control) ||
                (Keyboard.Modifiers.HasFlag(ModifierKeys.Shift) &&
                 e.Key is Key.Left or Key.Right or Key.Up or Key.Down or Key.Home or Key.End or Key.PageUp or Key.PageDown);
        };
        input.PreviewKeyUp += (_, e) =>
        {
            if (keyboard && !Keyboard.Modifiers.HasFlag(ModifierKeys.Control) &&
                !Keyboard.IsKeyDown(Key.A) && !new[] { Key.Left, Key.Right, Key.Up, Key.Down, Key.Home, Key.End, Key.PageUp, Key.PageDown }.Any(Keyboard.IsKeyDown))
            {
                keyboard = false;
                localDelay.Start();
            }
        };
        input.LostKeyboardFocus += (_, _) => { pressed = keyboard = false; Presentation.DismissToolbar(); };
        input.SelectionChanged += (_, _) => { if (idle != null) Presentation.DismissToolbar(); };
        localDelay.Tick += (_, _) =>
        {
            localDelay.Stop();
            if (!hasSelectionTools || !input.IsKeyboardFocused || input.SelectionLength < 1 ||
                Keyboard.Modifiers.HasFlag(ModifierKeys.Control) || Mouse.LeftButton == MouseButtonState.Pressed) return;
            var rect = input.GetRectFromCharacterIndex(input.SelectionStart + input.SelectionLength - 1, true);
            if (!rect.IsEmpty) ShowTools(new LocalSpan(input), input.PointToScreen(rect.BottomRight));
        };
    }

    static void KeepSourceFocus(Window window)
    {
        WindowsSelection.MakeNonActivating(window);
        HwndSource.FromHwnd(new WindowInteropHelper(window).Handle)?.AddHook(DoNotActivate);
    }

    static nint DoNotActivate(nint hwnd, int message, nint wParam, nint lParam, ref bool handled)
    {
        if (message != 0x21) return 0; // WM_MOUSEACTIVATE
        handled = true;
        return 3; // MA_NOACTIVATE, deliver the click without stealing the editor's focus.
    }

    void ShowTools(SelectionSnapshot span, Point point) => Presentation.ShowToolbar(new(span, point));

    void ISelectionPresentation.ShowToolbar(SelectionToolbarRequest request)
    {
        var (span, point) = request;
        Presentation.DismissToolbar();
        if (!hasSelectionTools || lifetime.IsCancellationRequested) return;
        var sequence = toolbarSequence;
        var bar = new Window
        {
            Title = "WindowsHelper Toolbar", Topmost = true, ShowInTaskbar = false, ShowActivated = false,
            WindowStyle = WindowStyle.None, ResizeMode = ResizeMode.NoResize, AllowsTransparency = true,
            Background = Brushes.Transparent, SizeToContent = SizeToContent.WidthAndHeight,
            FontFamily = FontFamily, FontSize = 14, Focusable = false, UseLayoutRounding = true
        };
        idle = bar;
        var row = new WrapPanel { MaxWidth = 490, VerticalAlignment = VerticalAlignment.Center };
        bar.Content = new Border
        {
            CornerRadius = new CornerRadius(11), Background = Brushes.White, BorderBrush = Line,
            BorderThickness = new Thickness(1), Padding = new Thickness(6, 5, 6, 5), Child = row
        };
        foreach (var (p, command) in SelectionTools().OrderBy(pair => pair.Item1.Has("selection.replace")))
        {
            var label = p.Localize(command.Title, Design.Language);
            var grant = library.Grant(p);
            var button = row.Add(ActionButton(label, () => Run(async () =>
            {
                if (sequence != toolbarSequence || idle != bar || !row.IsEnabled) return;
                row.IsEnabled = false;
                SelectionSnapshot? current = span is LocalSpan local ? (local.CanApply ? local : null) :
                    await selection.RevalidateAsync(new(span), lifetime.Token);
                if (idle != bar || sequence != toolbarSequence) return;
                Presentation.DismissToolbar();
                if (current == null || grant == null || !ReferenceEquals(grant, library.Grant(p))) return;
                Presentation.ShowPreview(new(current, p, command, point));
            }), row.Children.Count == 0));
            button.Padding = new Thickness(13, 7, 13, 7);
            button.Margin = new Thickness(2, 0, 2, 0);
            button.Focusable = false;
            button.MaxWidth = 220;
            button.ToolTip = label;
            AutomationProperties.SetAutomationId(button, "tool-" + command.Identifier);
        }
        var close = row.Add(ActionButton("×", Presentation.DismissToolbar));
        close.FontSize = 18; close.Focusable = false; close.Background = Brushes.Transparent;
        close.Margin = new Thickness(2, 0, 0, 0); close.Padding = new Thickness(8, 4, 8, 4);
        AutomationProperties.SetName(close, L("Close"));
        bar.SourceInitialized += (_, _) => KeepSourceFocus(bar);
        bar.Closed += (_, _) => { if (idle == bar) idle = null; };
        if (!testMode) PlaceNear(bar, point);
    }

    [StructLayout(LayoutKind.Sequential)]
    struct MonitorDetails { public int Size; public NativeRect Bounds, Work; public uint Flags; }
    [StructLayout(LayoutKind.Sequential)]
    struct NativeRect { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)]
    struct ScreenPoint { public int X, Y; }
    [DllImport("user32.dll")] static extern nint MonitorFromPoint(ScreenPoint pt, uint flags);
    [DllImport("user32.dll")] static extern bool GetMonitorInfoW(nint monitor, ref MonitorDetails details);
    [DllImport("user32.dll")] static extern bool SetWindowPos(nint hwnd, nint after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] static extern bool GetWindowRect(nint window, out NativeRect rect);

    // Native coordinates support mixed DPI, the taskbar and monitors left of the primary display.
    static void PlaceNear(Window panel, Point anchor)
    {
        var pt = new ScreenPoint { X = (int)anchor.X, Y = (int)anchor.Y };
        var screen = new MonitorDetails { Size = Marshal.SizeOf<MonitorDetails>() };
        bool available = GetMonitorInfoW(MonitorFromPoint(pt, 2), ref screen);
        if (!available) { panel.WindowStartupLocation = WindowStartupLocation.CenterScreen; panel.Show(); return; }
        var work = screen.Work;
        panel.WindowStartupLocation = WindowStartupLocation.Manual;
        panel.Opacity = 0;
        panel.Show();
        var hwnd = new WindowInteropHelper(panel).Handle;
        for (int pass = 0; pass < 2 && GetWindowRect(hwnd, out var rect); pass++)
        {
            int width = rect.Right - rect.Left, height = rect.Bottom - rect.Top;
            int gap = (int)Math.Ceiling(10 * VisualTreeHelper.GetDpi(panel).DpiScaleY);
            int x = Math.Clamp(pt.X - width / 2, work.Left, Math.Max(work.Left, work.Right - width));
            int y = pt.Y + gap + height <= work.Bottom ? pt.Y + gap : Math.Max(work.Top, pt.Y - height - 2 * gap);
            SetWindowPos(hwnd, 0, x, y, 0, 0, 0x15); // retain size, z order and original focus
            panel.UpdateLayout();
        }
        panel.Opacity = 1;
    }
}

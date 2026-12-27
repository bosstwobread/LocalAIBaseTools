using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Text;
using System.Windows.Interop;

namespace LocalAIBaseTools;

// Host-private requests. The proof of origin never enters the extension payload.
internal sealed record SelectionObservationRequest(Func<bool> Enabled, Action<SelectionSnapshot, Point> Show, Action HideIdle);
internal abstract record SelectionCaptureRequest
{
    internal sealed record HotKey : SelectionCaptureRequest;
}
internal sealed record SelectionRevalidationRequest(SelectionSnapshot Original) : ISelectionRevalidationRequestFields;
internal sealed record SelectionApplyRequest(SelectionSnapshot Original, string Replacement) : ISelectionApplyRequestFields;
internal enum SelectionReplacementOutcome { Rejected, Requested }

internal sealed partial class WindowsSelection : ISelectionService
{
    private const int SelectionLimit = 16_000;
    private const int HotKeyId = 0x4d48;
    private const int WmHotKey = 0x0312;
    private HwndSource? source;
    private Action? onHotKey;
    private long generation;
    private int reading;
    private volatile bool disposed;

    // Optional manual trigger, independent of automatic selection gestures.
    public bool RegisterHotKey(Window window, Action callback)
    {
        var handle = new WindowInteropHelper(window).Handle;
        if (disposed || source != null || handle == 0 || HwndSource.FromHwnd(handle) is not { } hwnd)
            return false;
        const uint ctrlAltNoRepeat = 2 | 1 | 0x4000;
        if (!Native.RegisterHotKey(handle, HotKeyId, ctrlAltNoRepeat, 'T')) return false;
        source = hwnd;
        onHotKey = callback;
        hwnd.AddHook(Receive);
        return true;
    }

    private nint Receive(nint hwnd, int message, nint wParam, nint lParam, ref bool handled)
    {
        if (message == WmHotKey && wParam == HotKeyId && !disposed)
        {
            handled = true;
            onHotKey?.Invoke();
        }
        return 0;
    }

    public static void MakeNonActivating(Window preview)
    {
        var handle = new WindowInteropHelper(preview).Handle;
        if (handle != 0) Native.PreventActivation(handle);
    }

    public void Dispose()
    {
        StopAutomatic();
        disposed = true;
        Interlocked.Increment(ref generation);
        if (source is { IsDisposed: false } hwnd)
        {
            hwnd.RemoveHook(Receive);
            Native.UnregisterHotKey(hwnd.Handle, HotKeyId);
        }
        source = null;
        onHotKey = null;
    }

    private sealed class Snapshot(WindowsSelection owner, long id, Focus focus, int[] runtimeId,
                                  string text, string? sentence, EditRange? edit,
                                  TextPatternRange range, Point? anchor)
        : SelectionSnapshot(text, sentence)
    {
        public WindowsSelection Owner { get; } = owner;
        public long Id { get; } = id;
        public Focus Origin { get; } = focus;
        public int[] ElementId { get; } = runtimeId;
        public EditRange? Edit { get; } = edit;
        public TextPatternRange Range { get; } = range;
        public Point? Anchor { get; } = anchor;
        public override bool CanApply => Edit.HasValue && Owner.Current(Id);
    }

    private bool Current(long id) => !disposed && Interlocked.Read(ref generation) == id;

    public async Task<SelectionSnapshot?> CaptureAsync(SelectionCaptureRequest request, CancellationToken ct)
    {
        if (request is GestureRequest gesture)
        {
            // The pending gesture already owns a generation and a focus. Never
            // substitute whichever window is frontmost when the timer fires.
            if (!Current(gesture.Id) || ct.IsCancellationRequested) return null;
            var snapshot = await ReadAsync(gesture.Focus, gesture.Id, includeContext: true, ct);
            return Current(gesture.Id) ? snapshot : null;
        }
        if (request is not SelectionCaptureRequest.HotKey) return null;
        var id = Interlocked.Increment(ref generation);
        if (disposed || ct.IsCancellationRequested || Native.Focused() is not { } focus)
            return null;
        var result = await ReadAsync(focus, id, includeContext: true, ct);
        return Current(id) ? result : null;
    }

    // Before starting any request on an automatic toolbar, confirm that the exact
    // range and its optional context still belong to this gesture. Never turn a
    // read-only toolbar into an editable one based on a second read.
    public async Task<SelectionSnapshot?> RevalidateAsync(SelectionRevalidationRequest request, CancellationToken ct)
    {
        if (request.Original is not Snapshot prior || prior.Owner != this || !Current(prior.Id) ||
            ct.IsCancellationRequested || Native.Focused() != prior.Origin) return null;
        var fresh = await ReadAsync(prior.Origin, prior.Id, includeContext: true, ct, prior);
        return fresh != null && fresh.Sentence == prior.Sentence && Current(prior.Id) &&
            !ct.IsCancellationRequested && Native.Focused() == prior.Origin ? prior : null;
    }

    // Keep UIA off the UI thread. One outstanding provider call at most, even
    // when a hung provider outlives the caller's timeout. This path never edits.
    private async Task<Snapshot?> ReadAsync(Focus focus, long id, bool includeContext, CancellationToken ct, Snapshot? expected = null)
    {
        if (Interlocked.CompareExchange(ref reading, 1, 0) != 0) return null;
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
        deadline.CancelAfter(TimeSpan.FromSeconds(2));
        var token = deadline.Token;
        var query = Task.Run(() =>
        {
            try
            {
                var result = Read(focus, id, includeContext, token);
                if (expected != null && (result == null || result.Text != expected.Text ||
                    result.Edit != expected.Edit || !result.ElementId.SequenceEqual(expected.ElementId) ||
                    !result.Range.Compare(expected.Range))) return null;
                return result;
            }
            catch (Exception) { return null; } // Provider errors may contain private text.
            finally { Volatile.Write(ref reading, 0); }
        });
        try { return await query.WaitAsync(token); }
        catch (OperationCanceledException) { return null; }
    }

    private Snapshot? Read(Focus focus, long id, bool includeContext, CancellationToken ct)
    {
        if (!Current(id) || ct.IsCancellationRequested || Native.Focused() != focus) return null;
        var element = AutomationElement.FocusedElement;
        if (!Trusted(element, focus, ct)) return null;
        var runtime = element.GetRuntimeId();
        if (runtime is not { Length: > 0 and <= 128 }) return null;
        var nativeEdit = Native.IsEdit(focus.Control);
        EditRange? initial = null;
        if (nativeEdit)
        {
            initial = Native.Selection(focus.Control);
            if (initial == null || element.Current.NativeWindowHandle != focus.Control ||
                element.Current.ControlType != ControlType.Edit) return null;
        }
        if (PatternForSelection(element, focus, nativeEdit, ct) is not { } pattern ||
            pattern.GetSelection() is not [var range] ||
            range.CompareEndpoints(TextPatternRangeEndpoint.Start, range, TextPatternRangeEndpoint.End) >= 0 ||
            ct.IsCancellationRequested) return null;

        var text = range.GetText(SelectionLimit + 1);
        if (string.IsNullOrWhiteSpace(text) || text.Length > SelectionLimit || text.Contains('\0'))
            return null;
        var context = includeContext ? ReadSentence(range, text) : null;
        var anchor = includeContext ? EndPoint(range) : null;

        if (ct.IsCancellationRequested || !Current(id) || pattern.GetSelection() is not [var latest] ||
            !latest.Compare(range) || latest.GetText(SelectionLimit + 1) != text ||
            !Trusted(element, focus, ct) || !Automation.Compare(element, AutomationElement.FocusedElement) ||
            Native.Focused() != focus) return null;
        EditRange? writable = null;
        if (initial is { } start)
        {
            if (Native.Selection(focus.Control) != start) return null;
            if (start.Length == text.Length && Native.Writable(focus.Control))
                writable = start;
        }
        return new Snapshot(this, id, focus, runtime, text, context, writable, range, anchor);
    }

    // A static browser descendant can have keyboard focus while the containing
    // document exposes the selection. Only walk that same bounded ancestry when
    // the focus lacks TextPattern entirely. A caret or an editor is terminal.
    private static TextPattern? PatternForSelection(AutomationElement element, Focus focus, bool nativeEdit,
        CancellationToken ct)
    {
        var current = element;
        for (int depth = 0; current != null && depth < 12 && !ct.IsCancellationRequested; depth++)
        {
            if (current.Current.ProcessId != focus.Pid || !current.Current.IsEnabled || current.Current.IsPassword)
                return null;
            var handle = current.Current.NativeWindowHandle;
            if (handle != 0 && !Native.MatchesFocus(handle, focus)) return null;
            var kind = current.Current.ControlType;
            if (depth == 0 || kind == ControlType.Document)
            {
                if (current.TryGetCurrentPattern(TextPattern.Pattern, out var raw))
                    return raw as TextPattern;
            }
            if (nativeEdit || handle != 0 || kind == ControlType.Edit || kind == ControlType.Document ||
                current.TryGetCurrentPattern(ValuePattern.Pattern, out var value) &&
                    value is ValuePattern field && !field.Current.IsReadOnly) return null;
            current = TreeWalker.RawViewWalker.GetParent(current);
        }
        return null;
    }

    private static Point? EndPoint(TextPatternRange range)
    {
        try
        {
            // Only query the last character, even for very large selections.
            var tail = range.Clone();
            tail.MoveEndpointByRange(TextPatternRangeEndpoint.Start, range, TextPatternRangeEndpoint.End);
            if (tail.MoveEndpointByUnit(TextPatternRangeEndpoint.Start, TextUnit.Character, -1) != -1 ||
                tail.CompareEndpoints(TextPatternRangeEndpoint.Start, range, TextPatternRangeEndpoint.Start) < 0)
                return null;
            var rects = tail.GetBoundingRectangles();
            if (rects.Length != 0 && !rects[^1].IsEmpty && double.IsFinite(rects[^1].Right) &&
                double.IsFinite(rects[^1].Bottom)) return rects[^1].BottomRight;
        }
        catch (Exception) { /* Optional geometry is not supported by every provider. */ }
        return null;
    }

    private static bool Trusted(AutomationElement? element, Focus focus, CancellationToken ct)
    {
        if (element is null || !element.Current.IsEnabled || !element.Current.HasKeyboardFocus ||
            element.GetCurrentPropertyValue(AutomationElement.IsPasswordProperty, true) is not false)
            return false;
        // Virtual UIA nodes can lack a native handle. Only walk their own
        // parent chain to prove they are under the original focused window.
        for (int depth = 0; element != null && depth < 12 && !ct.IsCancellationRequested; depth++)
        {
            if (element.Current.ProcessId != focus.Pid || element.Current.IsPassword) return false;
            nint handle = element.Current.NativeWindowHandle;
            if (handle != 0) return Native.MatchesFocus(handle, focus);
            element = TreeWalker.RawViewWalker.GetParent(element);
        }
        return false;
    }

    // Called only by the host's explicit Apply action after checking the
    // command's selection.replace approval. Consume the proof even on failure.
    public async Task<SelectionReplacementOutcome> ApplyAsync(SelectionApplyRequest request, CancellationToken ct)
    {
        var replacement = request.Replacement;
        if (request.Original is not Snapshot prior || prior.Owner != this || prior.Edit is not { } edit ||
            !prior.CanApply || Interlocked.CompareExchange(ref generation, prior.Id + 1, prior.Id) != prior.Id)
            return SelectionReplacementOutcome.Rejected;
        var id = prior.Id + 1;
        if (ct.IsCancellationRequested || string.IsNullOrWhiteSpace(replacement) ||
            replacement.Length > 96_000 || replacement.Contains('\0') ||
            Native.Focused() != prior.Origin) return SelectionReplacementOutcome.Rejected;
        // All cross-process control messages, including the final edit, stay
        // off WPF's dispatcher, even when the recheck completes synchronously.
        var fresh = await ReadAsync(prior.Origin, id, includeContext: false, ct).ConfigureAwait(false);
        if (fresh?.Edit != edit || fresh.Text != prior.Text ||
            !fresh.ElementId.SequenceEqual(prior.ElementId) ||
            !Current(id) || ct.IsCancellationRequested || Native.Focused() != prior.Origin)
            return SelectionReplacementOutcome.Rejected;
        bool requested = await Task.Run(() => Native.Replace(prior.Origin.Control, edit, replacement,
            () => Current(id) && !ct.IsCancellationRequested && Native.Focused() == prior.Origin));
        return requested ? SelectionReplacementOutcome.Requested : SelectionReplacementOutcome.Rejected;
    }
}

using System;
using System.Linq;
using System.Windows.Automation.Text;

namespace LocalAIBaseTools;

internal sealed partial class WindowsSelection
{
    private const int Margin = 250;

    private static bool Phrase(string text)
    {
        if (text.Length > HostLimits.PhraseUTF16 || text.Contains('\n') || text.Contains('\r')) return false;
        var words = text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        return words.Length is > 0 and <= 5 && words.All(word =>
            word.Any(char.IsLetter) && word.All(c => char.IsLetterOrDigit(c) || "'’ʼ-‐‑".Contains(c)));
    }

    // Context is best effort. Only inspect two short ranges immediately
    // adjacent to this positive selection, never the field value or document.
    private static string? ReadSentence(TextPatternRange range, string selected)
    {
        if (!Phrase(selected)) return null;
        const TextPatternRangeEndpoint start = TextPatternRangeEndpoint.Start, end = TextPatternRangeEndpoint.End;
        try
        {
            var left = range.Clone();
            var right = range.Clone();
            left.MoveEndpointByRange(end, range, start);
            right.MoveEndpointByRange(start, range, end);
            var beforeCount = -left.MoveEndpointByUnit(start, TextUnit.Character, -Margin);
            var afterCount = right.MoveEndpointByUnit(end, TextUnit.Character, Margin);
            if (beforeCount is < 0 or > Margin || afterCount is < 0 or > Margin ||
                left.CompareEndpoints(end, range, start) != 0 || right.CompareEndpoints(start, range, end) != 0)
                return null;
            var before = left.GetText(Margin + 1);
            var after = right.GetText(Margin + 1);
            if (before.Length > Margin || after.Length > Margin) return null;
            // Win32 EDIT can report one extra unit when moving back to the
            // beginning. Movement counts aren't UTF-16 lengths. Prove short
            // sides end at a real boundary and verify the complete bounded span.
            if ((before.Length < Margin && !AtBoundary(left, start, -1)) ||
                (after.Length < Margin && !AtBoundary(right, end, 1))) return null;
            var joined = range.Clone();
            joined.MoveEndpointByRange(start, left, start);
            joined.MoveEndpointByRange(end, right, end);
            if (joined.GetText(Margin * 2 + selected.Length + 1) != before + selected + after) return null;
            return ExtractSentence(before, selected, after);
        }
        catch (Exception) { return null; }
    }

    private static bool AtBoundary(TextPatternRange range, TextPatternRangeEndpoint endpoint, int direction)
    {
        var probe = range.Clone();
        return probe.MoveEndpointByUnit(endpoint, TextUnit.Character, direction) == 0 &&
            probe.CompareEndpoints(endpoint, range, endpoint) == 0;
    }

    private static string? ExtractSentence(string before, string selected, string after)
    {
        const string boundaries = ".!?。！？\n\r";
        var left = before.AsSpan().LastIndexOfAny(boundaries);
        var right = after.AsSpan().IndexOfAny(boundaries);
        if ((left < 0 && before.Length == Margin) || (right < 0 && after.Length == Margin))
            return null;
        var prefix = before[(left + 1)..];
        var suffix = right >= 0 ? after[..(right + 1)] : after;
        if (!prefix.Any(char.IsLetterOrDigit) && !suffix.Any(char.IsLetterOrDigit)) return null;
        var sentence = (prefix + selected + suffix).Trim();
        return sentence.Contains('\0') ? null : sentence;
    }
}

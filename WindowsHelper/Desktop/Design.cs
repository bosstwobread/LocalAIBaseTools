using System.Globalization;
using System.Reflection;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace LocalAIBaseTools;

internal static class Design
{
    public static readonly Brush Ink = Color("#142441"), Blue = Color("#1859CE"), Slate = Color("#506380"),
        Canvas = Color("#F4F7FB"), Line = Color("#DBE4F0");
    static Brush Color(string code) => (SolidColorBrush)new BrushConverter().ConvertFromString(code)!;
    public static readonly string Language = CultureInfo.CurrentUICulture.TwoLetterISOLanguageName switch
    {
        "zh" => CultureInfo.CurrentUICulture.Name is "zh-TW" or "zh-HK" or "zh-Hant" ? "zh-Hant" : "zh-Hans",
        var name => name
    };
    static readonly Dictionary<string, string> Strings = Read(Language);
    public static Dictionary<string, string> Read(string language)
    {
        using var file = Assembly.GetExecutingAssembly().GetManifestResourceStream($"LocalAIBaseTools.Language.{language}.json");
        return file == null ? [] : JsonSerializer.Deserialize<Dictionary<string, string>>(file)!;
    }
    public static string L(string text) => Strings.GetValueOrDefault(text, text);
    public static string Hint(string en, string zh) => Language.StartsWith("zh") ? zh : en;
    public static TextBlock Label(string text, double size = 14, bool bold = false) => new()
    {
        Text = text,
        FontSize = size,
        TextWrapping = TextWrapping.Wrap,
        Foreground = bold ? Ink : Slate,
        Margin = new(0, 4, 0, 6),
        FontWeight = bold ? FontWeights.SemiBold : FontWeights.Normal
    };
    public static Button ActionButton(string text, Action click, bool primary = false)
    {
        var b = new Button { Content = text };
        if (primary) { b.Background = Blue; b.Foreground = Brushes.White; }
        b.Click += (_, _) => click();
        return b;
    }
    public static T Add<T>(this Panel parent, T item) where T : UIElement
    {
        parent.Children.Add(item);
        return item;
    }
    public static StackPanel Card(this Panel parent)
    {
        var body = new StackPanel();
        parent.Add(new Border
        {
            Background = Brushes.White,
            BorderBrush = Line,
            BorderThickness = new(1),
            CornerRadius = new(12),
            Padding = new(20, 15, 20, 15),
            Margin = new(0, 0, 0, 14),
            Child = body
        });
        return body;
    }
    public static UIElement Scroll(UIElement element) => new ScrollViewer
    { Content = element, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled };
}

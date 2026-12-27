using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace LocalAIBaseTools;

// Contract shared with SourceExtensionManifest and the MacHelper JavaScript worker.
internal sealed record Command(string Identifier, string Title, string Trigger);
internal sealed record BrowserGrant(string Browser, string Identifier);
internal sealed record Option(string Value, string Label);
internal sealed record Setting(string Key, string Label, string Default, Option[] Options);
internal sealed class Package
{
    internal static readonly UTF8Encoding Utf8 = new(false, true);
    public string Id { get; }
    public string Name { get; }
    public string Summary { get; }
    public string Version { get; }
    public string Digest { get; }
    public string[] Permissions { get; }
    public Command[] Commands { get; }
    public List<Setting> Settings { get; } = [];
    public List<BrowserGrant> Browsers { get; } = [];
    public IReadOnlyDictionary<string, byte[]> Files { get; }
    readonly JsonObject resources = new();
    readonly JsonObject? translations;
    readonly string entry;
    static readonly HashSet<string> Allowed = ["ai.transform", "selection.read", "selection.replace",
        "selection.paste", "ui.panel", "companion.message", "clipboard.read"];
    public bool Has(string permission) => Permissions.Contains(permission);
    public string Localize(string label, string language) =>
        translations?[language] is JsonObject dict && dict[label] is JsonValue value &&
        value.TryGetValue<string>(out var text) ? text : label;

    internal static void Require(bool valid)
    {
        if (!valid) throw new InvalidDataException("Invalid package or unsupported capability.");
    }
    internal static string Text(JsonNode? value, int limit = 256)
    {
        string s = value?.GetValue<string>() ?? "";
        Require(!string.IsNullOrWhiteSpace(s) && !s.Any(char.IsControl) && Utf8.GetByteCount(s) <= limit);
        return s;
    }
    internal static bool SafePath(string path)
    {
        // Reject drive letters, streams, aliases, device names and ambiguous components.
        return path.Length <= 180 && path.Split('/').All(p =>
            Regex.IsMatch(p, @"\A[A-Za-z0-9_-][A-Za-z0-9_.-]{0,79}\z") && !p.EndsWith('.') &&
            !Regex.IsMatch(p, @"^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\.|$)", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant));
    }
    internal static bool Identifier(string id) => id.Length <= 128 && SafePath(id) &&
        Regex.IsMatch(id, @"\A[a-z][a-z0-9-]*(?:\.[a-z][a-z0-9-]*){1,7}\z");
    static JsonObject Parse(byte[] bytes)
    {
        var json = JsonNode.Parse(bytes, documentOptions: new JsonDocumentOptions { MaxDepth = 24 })!.AsObject();
        _ = json.Count; // forces rejection of duplicate object keys
        return json;
    }
    public Package(Dictionary<string, byte[]> files)
    {
        Require(files.Count is > 0 and <= 128 && files.Keys.All(SafePath) &&
                files.Keys.Distinct(StringComparer.OrdinalIgnoreCase).Count() == files.Count &&
                files.Values.Sum(x => (long)x.Length) <= 4_194_304);
        Files = files;
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        foreach (var (name, bytes) in files.OrderBy(x => x.Key, StringComparer.Ordinal))
        {
            hash.AppendData(Utf8.GetBytes(name + "\0"));
            hash.AppendData(Utf8.GetBytes(Convert.ToHexStringLower(SHA256.HashData(bytes)) + "\n"));
        }
        Digest = Convert.ToHexStringLower(hash.GetHashAndReset());
        var manifest = Parse(files["extension.json"]);
        Require((int?)manifest["schemaVersion"] == 2 && (string?)manifest["runtime"] == "javascript" &&
                manifest["prebuiltWorker"] == null);
        Id = Text(manifest["identifier"], 128);
        Name = Text(manifest["displayName"]);
        Version = Text(manifest["version"], 48);
        Summary = Text(manifest["summary"], 2000);
        Require(Identifier(Id) && Regex.IsMatch(Version, @"^\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?$"));
        string file = Text(manifest["entryPoint"]);
        Require(file.EndsWith(".js", StringComparison.Ordinal) && files[file].Length <= 192 * 1024);
        entry = Utf8.GetString(files[file]);
        Permissions = manifest["permissions"]!.AsArray().Select(x => Text(x)).ToArray();
        Require(Permissions.All(Allowed.Contains) && Permissions.Distinct().Count() == Permissions.Length &&
            (!Has("selection.replace") || Has("selection.read")) &&
            (!Has("selection.paste") || Has("selection.replace")));
        Commands = manifest["commands"]!.AsArray().Select(x => new Command(
            Text(x!["identifier"], 48), Text(x["title"], 160), Text(x["trigger"]))).ToArray();
        Require(Commands.Length is > 0 and <= 16 && Commands.DistinctBy(c => c.Identifier).Count() == Commands.Length);
        foreach (var c in Commands)
        {
            Require(Regex.IsMatch(c.Identifier, @"^[a-z][a-z0-9-]{0,47}$") &&
                c.Trigger switch
                {
                    "manual" => true,
                    "selection" => Has("selection.read"),
                    "companion" => Has("companion.message"),
                    _ => false
                });
        }
        Require(Has("companion.message") == Commands.Any(c => c.Trigger == "companion") &&
                Has("companion.message") == (manifest["companion"] != null));
        if (Has("companion.message"))
        {
            foreach (var node in manifest["companion"]!["browsers"]!.AsArray())
            {
                var browser = Text(node!["browser"]);
                if (browser is not ("chrome" or "edge")) continue;
                var identifier = Text(node["identifier"]);
                Require(Regex.IsMatch(identifier, "^[a-p]{32}$") && !Browsers.Any(x => x.Browser == browser));
                Browsers.Add(new(browser, identifier));
            }
            Require(Browsers.Count > 0);
        }
        if (manifest["localizations"] is { } loc)
        {
            translations = Parse(files[Text(loc)])["translations"]!.AsObject();
            foreach (var (_, entries) in translations)
                foreach (var (_, value) in entries!.AsObject()) Require(value is JsonValue v && v.TryGetValue<string>(out _));
        }
        int runtimeBytes = 0;
        foreach (var (key, bytes) in files)
        {
            Require(bytes.Length <= 512 * 1024);
            if (key.StartsWith("readme", StringComparison.OrdinalIgnoreCase) || key == "discovery.json" ||
                Path.GetExtension(key).ToLowerInvariant() is not (".txt" or ".json" or ".md" or ".js" or ".prompt")) continue;
            runtimeBytes += bytes.Length;
            Require(runtimeBytes <= 96 * 1024);
            resources[key] = Utf8.GetString(bytes);
        }
        if (manifest["settingsSchema"] is { } schema)
        {
            var settings = Parse(files[Text(schema)]);
            Require((int?)settings["schemaVersion"] == 1);
            var keys = new HashSet<string>();
            foreach (var field in settings["fields"]!.AsArray())
            {
                var key = Text(field!["key"]);
                Require(Regex.IsMatch(key, "^[A-Za-z][A-Za-z0-9._-]*$") && keys.Add(key));
                if (Text(field["type"]) == "prompt")
                {
                    Require(resources.ContainsKey(Text(field["path"])));
                    continue;
                }
                Require(Text(field["type"]) == "select");
                var options = field["options"]!.AsArray().Select(x => new Option(Text(x!["value"]), Text(x["label"]))).ToArray();
                string initial = Text(field["default"]);
                Require(options.Any(x => x.Value == initial) && options.DistinctBy(o => o.Value).Count() == options.Length);
                Settings.Add(new(key, Text(field["label"]), initial, options));
            }
        }
    }

    public JsonObject Load(IReadOnlyDictionary<string, string> values)
    {
        var settings = new JsonObject();
        foreach (var field in Settings)
            settings[field.Key] = values.TryGetValue(field.Key, out var v) && field.Options.Any(o => o.Value == v)
                ? v : field.Default;
        return new JsonObject
        {
            ["entrySource"] = entry,
            ["resources"] = resources.DeepClone(),
            ["permissions"] = JsonSerializer.SerializeToNode(Permissions),
            ["settings"] = settings
        };
    }
}

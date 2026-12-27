using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace LocalAIBaseTools;

internal sealed class Package
{
    internal static readonly UTF8Encoding Utf8 = new(false, true);
    readonly SourceExtensionManifest manifest;
    public SourceExtensionManifest Manifest => manifest;
    public string Id => manifest.Identifier;
    public string Name => manifest.DisplayName;
    public string Summary => manifest.Summary;
    public string Version => manifest.Version;
    public string Digest { get; }
    public string[] Permissions => manifest.Permissions;
    public Command[] Commands => manifest.Commands;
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
    internal static string Text(JsonNode? value, int limit = 256) => CheckedText(value?.GetValue<string>() ?? "", limit);
    internal static string CheckedText(string s, int limit = 256)
    {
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
        if (JsonNode.Parse(bytes, documentOptions: new JsonDocumentOptions { MaxDepth = 24 }) is not JsonObject json)
            throw new InvalidDataException("Expected an extension metadata object.");
        _ = json.Count; // forces rejection of duplicate object keys
        return json;
    }
    sealed class BrowserNameConverter : JsonConverter<SourceCompanionBrowser>
    {
        static readonly Dictionary<string, SourceCompanionBrowser> Names = Enum.GetValues<SourceCompanionBrowser>()
            .ToDictionary(browser => JsonNamingPolicy.CamelCase.ConvertName(browser.ToString()), StringComparer.Ordinal);
        public override SourceCompanionBrowser Read(ref Utf8JsonReader reader, Type type, JsonSerializerOptions options) =>
            reader.TokenType == JsonTokenType.String && Names.TryGetValue(reader.GetString()!, out var value)
                ? value : throw new JsonException();
        public override void Write(Utf8JsonWriter writer, SourceCompanionBrowser value, JsonSerializerOptions options) =>
            writer.WriteStringValue(JsonNamingPolicy.CamelCase.ConvertName(value.ToString()));
    }
    // Match Codable on the shared wire format. Default constructor values are
    // only for building records locally, never for missing required wire fields.
    static readonly JsonSerializerOptions Metadata = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        MaxDepth = 24,
        RespectNullableAnnotations = true,
        RespectRequiredConstructorParameters = true,
        Converters = { new BrowserNameConverter() }
    };
    internal static T ReadMetadata<T>(byte[] bytes) where T : class
    {
        // JsonNode materialization rejects duplicate names. Check nested
        // commands and companion declarations before deserializing a record.
        static void CheckNames(JsonNode? node)
        {
            if (node is JsonObject obj)
                foreach (var pair in obj) CheckNames(pair.Value);
            else if (node is JsonArray array)
                foreach (var value in array) CheckNames(value);
        }
        try
        {
            var document = Parse(bytes);
            CheckNames(document);
            return document.Deserialize<T>(Metadata) ?? throw new InvalidDataException();
        }
        catch (Exception ex) when (ex is JsonException or ArgumentException or InvalidOperationException)
        {
            throw new InvalidDataException("Invalid extension metadata.", ex);
        }
    }
    public Package(Dictionary<string, byte[]> files)
    {
        Require(files.Count is > 0 and <= HostLimits.SourceFiles && files.Keys.All(SafePath) &&
                files.Keys.Distinct(StringComparer.OrdinalIgnoreCase).Count() == files.Count &&
                files.Values.All(x => x.Length <= HostLimits.SourceFileBytes) &&
                files.Values.Sum(x => (long)x.Length) <= HostLimits.SourcePackageBytes);
        Files = files;
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        foreach (var (name, bytes) in files.OrderBy(x => x.Key, StringComparer.Ordinal))
        {
            hash.AppendData(Utf8.GetBytes(name + "\0"));
            hash.AppendData(Utf8.GetBytes(Convert.ToHexStringLower(SHA256.HashData(bytes)) + "\n"));
        }
        Digest = Convert.ToHexStringLower(hash.GetHashAndReset());
        manifest = ReadMetadata<SourceExtensionManifest>(files["extension.json"]);
        Require(manifest.SchemaVersion == 2 && manifest.Runtime == "javascript" && manifest.PrebuiltWorker == null);
        CheckedText(Id, 128);
        CheckedText(Name);
        CheckedText(Version, 48);
        CheckedText(Summary, 2000);
        Require(Identifier(Id) && Regex.IsMatch(Version, @"^\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?$"));
        string file = CheckedText(manifest.EntryPoint);
        Require(file.EndsWith(".js", StringComparison.Ordinal) && files[file].Length <= 192 * 1024);
        entry = Utf8.GetString(files[file]);
        Require(Permissions.All(Allowed.Contains) && Permissions.Distinct().Count() == Permissions.Length &&
            (!Has("selection.replace") || Has("selection.read")) &&
            (!Has("selection.paste") || Has("selection.replace")));
        Require(Commands.Length is > 0 and <= HostLimits.SourceCommands && !Commands.Contains(null) &&
                Commands.DistinctBy(c => c.Identifier).Count() == Commands.Length);
        foreach (var c in Commands)
        {
            CheckedText(c.Title, 160);
            Require(Regex.IsMatch(c.Identifier, @"\A[a-z][a-z0-9-]{0,47}\z") &&
                c.Trigger switch
                {
                    "manual" => true,
                    "selection" => Has("selection.read"),
                    "companion" => Has("companion.message"),
                    _ => false
                });
        }
        Require(Has("companion.message") == Commands.Any(c => c.Trigger == "companion") &&
                Has("companion.message") == (manifest.Companion != null));
        if (manifest.Companion is { } companion)
        {
            Require(companion.ChromeExtensionID == null && companion.Browsers is { Length: > 0 } &&
                    !companion.Browsers.Contains(null));
            foreach (var node in companion.Browsers!)
            {
                if (node.Browser is not (SourceCompanionBrowser.Chrome or SourceCompanionBrowser.Edge)) continue;
                Require(Regex.IsMatch(node.Identifier, @"\A[a-p]{32}\z") && !Browsers.Any(x => x.Browser == node.Browser));
                // Only verified browser identity participates in permission checks.
                Browsers.Add(new(node.Browser, node.Identifier));
            }
            Require(Browsers.Count > 0);
        }
        if (manifest.Localizations is { } loc)
        {
            translations = Parse(files[CheckedText(loc)])["translations"]!.AsObject();
            foreach (var (_, entries) in translations)
                foreach (var (_, value) in entries!.AsObject()) Require(value is JsonValue v && v.TryGetValue<string>(out _));
        }
        int runtimeBytes = 0;
        foreach (var (key, bytes) in files)
        {
            if (key.StartsWith("readme", StringComparison.OrdinalIgnoreCase) || key == "discovery.json" ||
                Path.GetExtension(key).ToLowerInvariant() is not (".txt" or ".json" or ".md" or ".js" or ".prompt")) continue;
            runtimeBytes += bytes.Length;
            Require(runtimeBytes <= HostLimits.SourceRuntimeTextBytes);
            resources[key] = Utf8.GetString(bytes);
        }
        if (manifest.SettingsSchema is { } schema)
        {
            var settings = Parse(files[CheckedText(schema)]);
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
                Settings.Add(new(key, Text(field["label"]), "select", initial, options));
            }
        }
    }

    public JsonObject Load(IReadOnlyDictionary<string, string> values)
    {
        var settings = new JsonObject();
        foreach (var field in Settings)
            settings[field.Key] = values.TryGetValue(field.Key, out var v) && field.Options.Any(o => o.Value == v)
                ? v : field.DefaultValue;
        return new JsonObject
        {
            ["entrySource"] = entry,
            ["resources"] = resources.DeepClone(),
            ["permissions"] = JsonSerializer.SerializeToNode(Permissions),
            ["settings"] = settings
        };
    }
}

using System.IO;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using static LocalAIBaseTools.Package;

namespace LocalAIBaseTools;

internal sealed record Approval(string Digest, Dictionary<string, string> Settings, bool Browser, bool Enabled);
internal sealed class BusyException : InvalidOperationException { }
// The local review callback, package identity and transform capability never enter worker JSON.
internal delegate bool ExtensionImportContext(Package candidate);
internal sealed record ExtensionCommandContext(Package Tool,
    Func<JsonObject, CancellationToken, Task<JsonObject>> Transform);
internal sealed record CompanionCommandContext(Package Tool,
    Func<JsonObject, CancellationToken, Task<JsonObject>> Transform);

// Windows downloads the pinned package before native review. Keep the original
// verified object so the UI cannot substitute other files at installation.
internal sealed record MarketplaceInstallContext(CatalogItem Entry);
internal sealed record MarketplaceInstallPreviewContext(Package Package);

internal sealed partial record MarketplaceInstallRequest
{
    public static MarketplaceInstallRequest From(CatalogItem item) =>
        new(Catalog.Address, item.Identifier, new(item));
}

// Windows stages disabled packages and separately approves the per-user browser registration.
internal interface IWindowsExtensionLibrary : IExtensionLibrary
{
    Package[] Packages { get; }
    string Root { get; }
    IReadOnlyList<string> Unavailable { get; }
    Approval? Grant(Package p);
    void AllowBrowser(Package p, bool approved);
    Task<CatalogItem[]> FetchCatalogAsync(CancellationToken ct);
}

internal sealed class Library : IWindowsExtensionLibrary
{
    public string Root { get; }
    readonly System.Collections.Concurrent.ConcurrentDictionary<string, byte> busy = new();
    readonly string sources;
    readonly string state;
    volatile Dictionary<string, Approval> grants;
    readonly System.Collections.Concurrent.ConcurrentDictionary<string, Package> packages = new();
    readonly List<string> unavailable = [];
    public Package[] Packages => packages.Values.OrderBy(p => p.Name).ToArray();
    public SourceToolInfo[] Tools => Packages.Select(p =>
        new SourceToolInfo(p.Id, p.Name, p.Summary, p.Version, p.Manifest.Runtime, Grant(p) != null)).ToArray();
    public IReadOnlyList<string> Unavailable => unavailable;
    public Library(string root)
    {
        Root = root;
        sources = Path.Combine(root, "Extensions");
        state = Path.Combine(root, "approvals.json");
        Directory.CreateDirectory(sources);
        RejectLink(root);
        RejectLink(sources);
        grants = [];
        if (File.Exists(state))
        {
            RejectLink(state);
            try
            {
                var previous = JsonSerializer.Deserialize<Dictionary<string, Approval>>(File.ReadAllBytes(state));
                if (previous == null || previous.Any(x => x.Value?.Settings == null || !Identifier(x.Key)))
                    throw new JsonException();
                grants = previous;
            }
            catch (JsonException)
            {
                File.Move(state, state + "." + Guid.NewGuid().ToString("N") + ".bad");
            }
        }
        foreach (var dir in Directory.EnumerateDirectories(sources))
        {
            var name = Path.GetFileName(dir);
            if (!Identifier(name)) continue;
            try { Reload(name); }
            catch { unavailable.Add(name); }
        }
    }
    static void RejectLink(string path) => Require(!File.GetAttributes(path).HasFlag(FileAttributes.ReparsePoint));
    string Location(string id)
    {
        Require(Identifier(id));
        return Path.Combine(sources, id);
    }
    public string? SourceURL(string id)
    {
        var path = Location(id);
        if (!Directory.Exists(path)) return null;
        RejectLink(path);
        return path;
    }

    public static Package FromFolder(string dir, CancellationToken ct = default)
    {
        var files = new Dictionary<string, byte[]>(StringComparer.OrdinalIgnoreCase);
        int total = 0, entries = 0;
        void Walk(string current)
        {
            RejectLink(current);
            foreach (string path in Directory.EnumerateFileSystemEntries(current))
            {
                ct.ThrowIfCancellationRequested();
                Require(++entries <= 256);
                string local = Path.GetRelativePath(dir, path).Replace('\\', '/');
                if (Path.GetFileName(local) is ".DS_Store" or ".macsource-receipt.json") continue;
                Require(SafePath(local) && local.Count(c => c == '/') < 12);
                RejectLink(path);
                if (Directory.Exists(path)) { Walk(path); continue; }
                using var input = File.OpenRead(path);
                Require(input.Length <= HostLimits.SourceFileBytes && (total += (int)input.Length) <= HostLimits.SourcePackageBytes);
                var data = new byte[(int)input.Length];
                input.ReadExactly(data);
                files.Add(local, data);
            }
        }
        Walk(Path.GetFullPath(dir));
        return new Package(new(files, StringComparer.Ordinal));
    }

    public Task<CatalogItem[]> FetchCatalogAsync(CancellationToken ct) => Catalog.FetchAsync(ct);
    public async Task<MarketplaceInstallPreview> PreviewMarketplaceInstallAsync(MarketplaceInstallRequest request, CancellationToken ct)
    {
        var entry = request.Context.Entry;
        Require(request.CatalogURL == Catalog.Address && request.ExtensionID == entry.Identifier);
        var package = await Catalog.DownloadAsync(entry, ct);
        return new(request, entry, package.Manifest, new(package));
    }

    public Task<bool> InstallReviewedMarketplaceToolAsync(MarketplaceInstallPreview preview, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var package = preview.Context.Package;
        Require(preview.Request.CatalogURL == Catalog.Address && preview.Request.ExtensionID == package.Id &&
            ReferenceEquals(preview.Entry, preview.Request.Context.Entry) && package.Id == preview.Entry.Identifier &&
            ReferenceEquals(preview.Manifest, package.Manifest));
        if (SourceURL(package.Id) != null) return Task.FromResult(false);
        Install(package, ct);
        return Task.FromResult(true);
    }

    public Task<string?> ImportSourceAsync(ExtensionImportRequest request, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var candidate = FromFolder(request.Source, ct);
        ct.ThrowIfCancellationRequested();
        if (SourceURL(candidate.Id) is { } installed)
        {
            Require(string.Equals(Path.TrimEndingDirectorySeparator(Path.GetFullPath(request.Source)),
                Path.GetFullPath(installed), StringComparison.OrdinalIgnoreCase));
            return Task.FromResult<string?>(null);
        }
        if (!request.Context(candidate)) return Task.FromResult<string?>(null);
        ct.ThrowIfCancellationRequested();
        Install(candidate, ct);
        return Task.FromResult<string?>(candidate.Id);
    }

    void Install(Package candidate, CancellationToken ct)
    {
        // Do not overwrite any user-edited folder. Replacement requires explicit removal.
        string final = Location(candidate.Id);
        Require(!Directory.Exists(final));
        var stage = Directory.CreateTempSubdirectory("windowshelper-").FullName;
        try
        {
            foreach (var (key, bytes) in candidate.Files)
            {
                ct.ThrowIfCancellationRequested();
                string file = Path.Combine(stage, key);
                Directory.CreateDirectory(Path.GetDirectoryName(file)!);
                File.WriteAllBytes(file, bytes);
            }
            var verified = FromFolder(stage, ct);
            Require(verified.Digest == candidate.Digest);
            // Finish the approval reset and directory move together once publishing begins.
            ct.ThrowIfCancellationRequested();
            Commit(candidate.Id, null);
            Directory.Move(stage, final);
            packages[candidate.Id] = verified;
        }
        finally { if (Directory.Exists(stage)) Directory.Delete(stage, true); }
    }
    public Task<IReadOnlyList<string>> RemoveAsync(string id, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        string folder = Location(id);
        RejectLink(folder);
        Commit(id, null);
        // Preserve source, including local edits, outside the active search path.
        Directory.Move(folder, Path.Combine(Root, $"Removed-{id}-{Guid.NewGuid():N}"));
        packages.TryRemove(id, out _);
        unavailable.Remove(id);
        return Task.FromResult<IReadOnlyList<string>>([]);
    }
    public Task ReloadAsync(string id, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        Reload(id, ct);
        return Task.CompletedTask;
    }
    void Reload(string id, CancellationToken ct = default)
    {
        var p = FromFolder(Location(id), ct);
        Require(p.Id == id);
        ct.ThrowIfCancellationRequested();
        if (grants.TryGetValue(id, out var prior) && prior.Digest != p.Digest) Commit(id, null);
        unavailable.Remove(id);
        packages[id] = p;
    }
    void Commit(string id, Approval? value)
    {
        var next = new Dictionary<string, Approval>(grants);
        if (value == null) next.Remove(id); else next[id] = value;
        var temp = state + "." + Guid.NewGuid().ToString("N");
        try
        {
            File.WriteAllBytes(temp, JsonSerializer.SerializeToUtf8Bytes(next));
            File.Move(temp, state, true);
        }
        finally { File.Delete(temp); }
        grants = next;
    }
    public Approval? Grant(Package p) => packages.GetValueOrDefault(p.Id) == p &&
        grants.TryGetValue(p.Id, out var g) && g.Enabled && p.Digest == g.Digest ? g : null;
    public Task SetEnabledAsync(bool enabled, string id, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var p = packages[id];
        if (enabled)
        {
            Require(FromFolder(Location(id), ct).Digest == p.Digest && packages.GetValueOrDefault(id) == p);
            ct.ThrowIfCancellationRequested();
            var existing = grants.GetValueOrDefault(id);
            Commit(id, new(p.Digest, existing?.Digest == p.Digest ? existing.Settings : [], false, true));
        }
        else if (Grant(p) is { } current) Commit(id, current with { Enabled = false, Browser = false });
        return Task.CompletedTask;
    }
    public void AllowBrowser(Package p, bool approved)
    {
        Require(p.Browsers.Count > 0 && Grant(p) != null);
        Commit(p.Id, Grant(p)! with { Browser = approved });
    }
    public ScriptSettingsSchema? SettingsSchema(string id) =>
        packages.TryGetValue(id, out var p) ? new(p.Settings.ToArray()) : null;
    public IReadOnlyDictionary<string, string> Settings(string id) =>
        (Grant(packages[id]) ?? throw new InvalidOperationException()).Settings.AsReadOnly();
    public Task UpdateSettingAsync(string key, string value, string id, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var p = packages[id];
        Require(p.Settings.Any(s => s.Key == key && s.Options.Any(o => o.Value == value)));
        var current = Grant(p) ?? throw new InvalidOperationException();
        Commit(p.Id, current with { Settings = new(current.Settings) { [key] = value } });
        return Task.CompletedTask;
    }

    public string[] Permissions(string id) => [.. packages[id].Permissions];

    public async Task<CapabilityTranslationResult> PerformCommandAsync(ExtensionCommandRequest request,
        Action<CapabilityTranslationResult>? onProgress, CancellationToken ct)
    {
        var context = request.Context;
        Require(request.Id == context.Tool.Id);
        var command = context.Tool.Commands.FirstOrDefault(c =>
            c.Trigger is "manual" or "selection" &&
            (request.Trigger == null || request.Trigger == c.Trigger) &&
            (request.CommandIdentifier == null || request.CommandIdentifier == c.Identifier))
            ?? throw new InvalidDataException("Missing command.");
        var output = await InvokeAsync(context.Tool, command.Trigger, command.Identifier, request.Text, request.Sentence,
            context.Transform, ct, onProgress == null ? null : part => onProgress(new(part.Text, Title: part.Title)));
        return new(output.Text, Title: output.Title);
    }
    public async Task<string> PerformCompanionCommandAsync(CompanionCommandRequest request, CancellationToken ct)
    {
        var context = request.Context;
        Require(context.Tool.Id == request.Route.ExtensionID &&
            context.Tool.Browsers.Contains(new BrowserGrant(request.Route.Browser, request.Route.CompanionID)));
        var reply = await InvokeAsync(context.Tool, "companion", request.Command, request.Payload, null, context.Transform, ct);
        Require(Utf8.GetByteCount(reply.Text) <= HostLimits.CompanionBytes);
        return reply.Text;
    }

    // No platform type crosses this boundary. Worker-visible objects mirror the Mac input contract.
    async Task<WorkerOutput> InvokeAsync(Package p, string trigger, string command, string text,
        string? sentence, Func<JsonObject, CancellationToken, Task<JsonObject>> transform, CancellationToken ct,
        Action<WorkerOutput>? progress = null)
    {
        ct.ThrowIfCancellationRequested();
        var grant = Grant(p) ?? throw new InvalidOperationException();
        Require(p.Commands.Any(c => c.Trigger == trigger && c.Identifier == command));
        Require(trigger switch
        {
            "selection" => p.Has("selection.read") && p.Has("ui.panel") && !string.IsNullOrWhiteSpace(text),
            "companion" => grant.Browser && sentence == null && Utf8.GetByteCount(text) <= HostLimits.CompanionBytes,
            "manual" => text.Length == 0 && sentence == null,
            _ => false
        });
        Require(!text.Contains('\0') && Utf8.GetByteCount(text) <= 64000 &&
                (sentence == null || sentence.Contains(text.Trim(), StringComparison.Ordinal) && sentence.Length <= HostLimits.SentenceUTF16 && Utf8.GetByteCount(sentence) <= HostLimits.SentenceUTF8 && !sentence.Contains('\0')));
        var load = p.Load(grant.Settings);
        var input = new WorkerInput(text, load["settings"]!.AsObject(), sentence);
        if (!busy.TryAdd(p.Id, 0)) throw new BusyException();
        try
        {
            int calls = 0;
            IWorkerService worker = new WindowsWorkerSession(load, (payload, token) =>
            {
                token.ThrowIfCancellationRequested();
                Require(p.Has("ai.transform") && ReferenceEquals(Grant(p), grant));
                Require(Interlocked.Increment(ref calls) <= (trigger == "companion" ? HostLimits.CompanionAICalls : HostLimits.CommandAICalls));
                if (trigger == "companion") payload.Remove("model");
                return transform(payload, token);
            });
            var result = await worker.InvokeAsync(command, input, progress, ct);
            ct.ThrowIfCancellationRequested();
            Require(ReferenceEquals(Grant(p), grant));
            return result;
        }
        finally { busy.TryRemove(p.Id, out _); }
    }
}

internal static class Catalog
{
    public const string Address = "https://local-ai-extension.nelson007.com/catalog.json";
    static readonly HttpClient Client = new(new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false })
    { Timeout = TimeSpan.FromSeconds(35), MaxResponseContentBufferSize = HostLimits.CatalogBytes };
    public static async Task<CatalogItem[]> FetchAsync(CancellationToken ct) =>
        Parse(await Client.GetByteArrayAsync(Address, ct));
    public static CatalogItem[] Parse(byte[] bytes)
    {
        Require(bytes.Length <= HostLimits.CatalogBytes);
        var catalog = ReadMetadata<SourceCatalog>(bytes);
        Require(catalog.SchemaVersion == 1 && catalog.Extensions.Length <= 100);
        var identifiers = new HashSet<string>(StringComparer.Ordinal);
        foreach (var item in catalog.Extensions)
        {
            Require(item != null && Identifier(item.Identifier) && identifiers.Add(item.Identifier));
            CheckedText(item!.DisplayName);
            CheckedText(item.Version, 48);
            CheckedText(item.Summary, 2000);
            Require(item.Files.Length is > 0 and <= HostLimits.SourceFiles && !item.Files.Contains(null));
        }
        return catalog.Extensions;
    }
    public static async Task<Package> DownloadAsync(CatalogItem item, CancellationToken ct,
        Func<string, CancellationToken, Task<byte[]>>? download = null)
    {
        Require(Identifier(item.Identifier) && item.Files.Length is > 0 and <= HostLimits.SourceFiles);
        var files = new Dictionary<string, byte[]>(StringComparer.OrdinalIgnoreCase);
        int total = 0;
        foreach (var f in item.Files)
        {
            ct.ThrowIfCancellationRequested();
            string path = CheckedText(f.Path), url = CheckedText(f.Url, 1024);
            Require(SafePath(path) && !files.ContainsKey(path) &&
                Regex.IsMatch(url, @"\Ahttps://raw\.githubusercontent\.com/[A-Za-z0-9_-]+/[A-Za-z0-9_.-]+/[0-9a-f]{40}/MacHelperExtension/" + Regex.Escape(path) + @"\z"));
            int size = f.Size ?? throw new InvalidDataException();
            Require(size is >= 0 and <= HostLimits.SourceFileBytes && (total += size) <= HostLimits.SourcePackageBytes);
            Require(Regex.IsMatch(f.Sha256, @"\A[a-fA-F0-9]{64}\z"));
            byte[] data = await (download ?? Client.GetByteArrayAsync)(url, ct);
            Require(size == data.Length && Convert.ToHexString(SHA256.HashData(data)).Equals(f.Sha256, StringComparison.OrdinalIgnoreCase));
            files.Add(path, data);
        }
        var p = new Package(new(files, StringComparer.Ordinal));
        Require(item.Identifier == p.Id && item.DisplayName == p.Name && item.Version == p.Version && item.Summary == p.Summary);
        ct.ThrowIfCancellationRequested();
        return p;
    }
}

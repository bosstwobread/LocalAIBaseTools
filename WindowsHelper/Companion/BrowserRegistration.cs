using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json.Nodes;
using Microsoft.Win32;

namespace LocalAIBaseTools;

internal sealed partial class BrowserBridge
{
    // Called by the settings UI after user approval or revocation. Only manage
    // this installation's exact HKCU default value and its own host manifest.
    public static void Register(string root, IEnumerable<BrowserGrant> grants)
    {
        string folder = Path.Combine(Path.GetFullPath(root), "NativeMessagingHosts");
        if (folder.StartsWith(@"\\") || Executable.StartsWith(@"\\"))
            throw new UnauthorizedAccessException();
        var all = grants.ToArray();
        foreach (var grant in all)
        {
            if (grant.Browser is not (SourceCompanionBrowser.Chrome or SourceCompanionBrowser.Edge)) throw new InvalidDataException();
            ExtensionId($"chrome-extension://{grant.Identifier}/");
        }
        foreach (var browser in new[] { SourceCompanionBrowser.Chrome, SourceCompanionBrowser.Edge })
        {
            string vendor = browser == SourceCompanionBrowser.Chrome ? @"Google\Chrome" : @"Microsoft\Edge";
            string key = $@"Software\{vendor}\NativeMessagingHosts\{Name}";
            string file = Path.Combine(folder, browser.ToString().ToLowerInvariant() + ".json");
            var ids = all.Where(g => g.Browser == browser).Select(g => $"chrome-extension://{g.Identifier}/")
                .Distinct().Order(StringComparer.Ordinal).ToArray();
            using var existing = Registry.CurrentUser.OpenSubKey(key, writable: true);
            object? value = existing?.GetValue("", null, RegistryValueOptions.DoNotExpandEnvironmentNames);
            bool ownsKey = value is string path && file.Equals(path, StringComparison.OrdinalIgnoreCase);
            if (ids.Length == 0 && !ownsKey) continue;
            if (value != null && !ownsKey) throw new IOException("Native messaging registration already exists.");
            Directory.CreateDirectory(folder);
            if ((File.GetAttributes(folder) & FileAttributes.ReparsePoint) != 0) throw new UnauthorizedAccessException();
            bool exists = File.Exists(file);
            if (exists)
            {
                var current = new FileInfo(file);
                if (current.Length > 64 * 1024 || current.Attributes.HasFlag(FileAttributes.ReparsePoint)
                    || JsonNode.Parse(File.ReadAllBytes(file)) is not JsonObject manifest ||
                    (string?)manifest["name"] != Name || (string?)manifest["path"] != Executable ||
                    (string?)manifest["type"] != "stdio" || (string?)manifest["description"] != Description ||
                    manifest.Count != 5 || manifest["allowed_origins"] is not JsonArray previous ||
                    previous.Count == 0)
                    throw new IOException("Native messaging host belongs to another installation.");
                foreach (var origin in previous) ExtensionId((string?)origin);
            }
            if (ids.Length == 0)
            {
                existing!.DeleteValue("", throwOnMissingValue: false);
                if (exists) File.Delete(file);
                continue;
            }
            var origins = new JsonArray();
            foreach (string origin in ids) origins.Add(origin);
            var next = new JsonObject
            {
                ["name"] = Name,
                ["type"] = "stdio",
                ["path"] = Executable,
                ["description"] = Description,
                ["allowed_origins"] = origins
            };
            string temporary = Path.Combine(folder, Guid.NewGuid().ToString("N") + ".tmp");
            try
            {
                using (var temp = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                    System.Text.Json.JsonSerializer.Serialize(temp, next, Wire);
                File.Move(temporary, file, overwrite: exists);
            }
            finally { File.Delete(temporary); }
            if (!ownsKey)
            {
                using var registration = Registry.CurrentUser.CreateSubKey(key);
                if (registration.GetValue("", null, RegistryValueOptions.DoNotExpandEnvironmentNames) != null)
                    throw new IOException("Native messaging registration changed.");
                registration.SetValue("", file, RegistryValueKind.String);
            }
        }
    }

    private const string Description = "WindowsHelper browser companion";
}

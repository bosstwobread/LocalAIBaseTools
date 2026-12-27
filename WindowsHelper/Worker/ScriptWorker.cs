using System;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;

namespace LocalAIBaseTools;

// The grant-checked callback is bound to this invocation. The worker receives
// neither the provider nor the host's approval store.
internal sealed class WindowsWorkerSession(JsonObject load,
    Func<JsonObject, CancellationToken, Task<JsonObject>> transform) : IWorkerService
{
    public async Task<WorkerOutput> InvokeAsync(string command, WorkerInput input, Action<WorkerOutput>? onProgress,
        CancellationToken ct)
    {
        var wire = new JsonObject { ["text"] = input.Text, ["settings"] = input.Settings.DeepClone() };
        if (input.Sentence != null) wire["sentence"] = input.Sentence;
        static WorkerOutput Decode(JsonObject panel) => new(panel["text"]!.GetValue<string>(), (string?)panel["title"]);
        var reply = await ScriptWorker.InvokeAsync(load, command, wire, transform, ct,
            onProgress == null ? null : panel => onProgress(Decode(panel)));
        return Decode(reply);
    }
}

// One generation per invocation. Only the host owns the provider, credentials and UI.
// As on macOS the pipes carry length-prefixed JSON, never command-line text or logs.
internal static partial class ScriptWorker
{
    private const int MaxFrame = HostLimits.WorkerFrameBytes;
    private static readonly JsonSerializerOptions Wire = new() { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };

    private static InvalidDataException Invalid() => new("Invalid extension worker response.");
    private static string Text(JsonNode? node, int bytes)
    {
        if (node is not JsonValue value || !value.TryGetValue<string>(out var text)
            || text.Contains('\0') || Encoding.UTF8.GetByteCount(text) > bytes) throw Invalid();
        return text;
    }

    private static async Task<JsonObject> ReadAsync(Stream pipe, CancellationToken ct)
    {
        byte[] header = new byte[4];
        await pipe.ReadExactlyAsync(header, ct).ConfigureAwait(false);
        int size = BinaryPrimitives.ReadInt32LittleEndian(header);
        if (size is <= 0 or > MaxFrame) throw Invalid();
        byte[] data = new byte[size];
        await pipe.ReadExactlyAsync(data, ct).ConfigureAwait(false);
        return JsonNode.Parse(data) as JsonObject ?? throw Invalid();
    }

    private static async Task SendAsync(Stream pipe, JsonObject frame, CancellationToken ct)
    {
        byte[] data = JsonSerializer.SerializeToUtf8Bytes(frame, Wire);
        if (data.Length is <= 0 or > MaxFrame) throw Invalid();
        byte[] header = new byte[4];
        BinaryPrimitives.WriteInt32LittleEndian(header, data.Length);
        await pipe.WriteAsync(header, ct).ConfigureAwait(false);
        await pipe.WriteAsync(data, ct).ConfigureAwait(false);
        await pipe.FlushAsync(ct).ConfigureAwait(false);
    }

    private static HashSet<string> Permissions(JsonObject request)
    {
        if (request["permissions"] is not JsonArray items || items.Count > 32) throw Invalid();
        return items.Select(node => Text(node, 128)).ToHashSet(StringComparer.Ordinal);
    }

    private static JsonObject Panel(JsonObject source)
    {
        var panel = new JsonObject { ["text"] = Text(source["text"], HostLimits.PanelBytes) };
        if (source.ContainsKey("title"))
        {
            string title = Text(source["title"], 480);
            if (title.Length > 120) throw Invalid();
            panel["title"] = title;
        }
        return panel;
    }

    public static Task<JsonObject> InvokeAsync(
        JsonObject load, string command, JsonObject input,
        Func<JsonObject, CancellationToken, Task<JsonObject>> transform, CancellationToken ct,
        Action<JsonObject>? progress = null) =>
        InvokeStreamingAsync(load, command, input, (payload, _, token) => transform(payload, token), ct, progress);

    public static async Task<JsonObject> InvokeStreamingAsync(
        JsonObject load, string command, JsonObject input,
        Func<JsonObject, Func<JsonObject, Task>, CancellationToken, Task<JsonObject>> transform,
        CancellationToken ct, Action<JsonObject>? progress = null)
    {
        ct.ThrowIfCancellationRequested();
        var request = (JsonObject)load.DeepClone();
        var permissions = Permissions(request);
        var info = new ProcessStartInfo(Environment.ProcessPath ?? throw Invalid())
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };
        info.ArgumentList.Add("--script-worker");
        // The worker needs the runtime and OS paths only. Do not inherit API keys.
        string[] paths = ["SystemRoot", "WINDIR", "TEMP", "TMP", "DOTNET_ROOT", "DOTNET_ROOT_ARM64", "DOTNET_ROOT_X64"];
        foreach (string key in info.Environment.Keys.ToArray())
            if (!paths.Contains(key, StringComparer.OrdinalIgnoreCase)) info.Environment.Remove(key);

        using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(ct);
        using var worker = Process.Start(info) ?? throw Invalid();
        void Terminate()
        {
            try { if (!worker.HasExited) worker.Kill(); }
            catch (InvalidOperationException) { }
            catch (System.ComponentModel.Win32Exception) { }
        }
        // Interrupt even synchronous redirected handles on Windows.
        using var cancellation = lifetime.Token.Register(Terminate);
        string generation = Guid.NewGuid().ToString("N");
        Stream reader = worker.StandardOutput.BaseStream, writer = worker.StandardInput.BaseStream;
        var token = lifetime.Token;

        async Task<JsonObject> Exchange(string method, JsonObject message, TimeSpan timeout)
        {
            lifetime.CancelAfter(timeout);
            string id = Guid.NewGuid().ToString("N");
            message["generation"] = generation;
            message["id"] = id;
            message["method"] = method;
            await SendAsync(writer, message, token).ConfigureAwait(false);
            var capabilities = new HashSet<string>(StringComparer.Ordinal);
            while (true)
            {
                var reply = await ReadAsync(reader, token).ConfigureAwait(false);
                if (Text(reply["generation"], 128) != generation) throw Invalid();
                var responseId = Text(reply["id"], 128);
                if (method == "invoke" && reply["type"]?.GetValue<string>() == "capability")
                {
                    if (!permissions.Contains("ai.transform") || Text(reply["capability"], 128) != "ai.transform"
                        || reply["payload"] is not JsonObject payload || !capabilities.Add(responseId)
                        || capabilities.Count > HostLimits.CommandAICalls) throw Invalid();
                    Task StreamProgress(JsonObject value)
                    {
                        var part = new JsonObject { ["text"] = Text(value["text"], HostLimits.PanelBytes), ["delta"] = Text(value["delta"], HostLimits.PanelBytes) };
                        if (value["model"] != null) part["model"] = Text(value["model"], 256);
                        return SendAsync(writer, new JsonObject
                        {
                            ["method"] = "capabilityProgress",
                            ["id"] = responseId,
                            ["generation"] = generation,
                            ["progress"] = part
                        }, token);
                    }
                    var result = await transform(payload, StreamProgress, token).WaitAsync(token).ConfigureAwait(false);
                    await SendAsync(writer, new JsonObject
                    {
                        ["method"] = "capabilityResult",
                        ["id"] = responseId,
                        ["generation"] = generation,
                        ["ok"] = true,
                        ["result"] = result.DeepClone()
                    }, token).ConfigureAwait(false);
                    continue;
                }
                if (responseId != id || reply["result"] is not JsonObject data) throw Invalid();
                if (method == "invoke" && reply["type"]?.GetValue<string>() == "progress" && permissions.Contains("ui.panel"))
                {
                    progress?.Invoke(Panel(data));
                    continue;
                }
                if (reply.ContainsKey("type") || reply["ok"]?.GetValue<bool>() != true) throw Invalid();
                return data;
            }
        }

        try
        {
            var loaded = await Exchange("load", request, TimeSpan.FromSeconds(10)).ConfigureAwait(false);
            if (loaded["__loaded"]?.GetValue<bool>() != true || loaded["commands"] is not JsonArray names
                || names.Count is < 1 or > 32 || !names.Any(name => Text(name, 64) == command)) throw Invalid();
            var result = await Exchange("invoke", new JsonObject
            {
                ["command"] = command,
                ["input"] = input.DeepClone()
            }, TimeSpan.FromSeconds(180)).ConfigureAwait(false);
            await Exchange("stop", new JsonObject(), TimeSpan.FromSeconds(2)).ConfigureAwait(false);
            return result;
        }
        catch (Exception) when (ct.IsCancellationRequested) { throw new OperationCanceledException(ct); }
        catch (Exception) when (token.IsCancellationRequested) { throw new TimeoutException("Extension timed out."); }
        catch (EndOfStreamException) { throw Invalid(); }
        finally { Terminate(); }
    }
}

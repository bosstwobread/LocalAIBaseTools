using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
using static LocalAIBaseTools.AIProviderClient;

namespace LocalAIBaseTools;

// Same answer-only app-server boundary as LocalGPTClient.swift. A fresh server
// owns one ephemeral turn. No prompt goes to argv, diagnostics, or the filesystem.
internal sealed class CodexSession(Stream input, Stream output, CancellationToken ct)
{
    internal static IReadOnlyList<string> Disabled => AIContract.DisabledFeatures;

    public static async Task<(string Text, string Model)> AnswerAsync(string model, string system, string prompt, CancellationToken ct)
    {
        // Both path and arguments are host controlled. Keep the verified image
        // open without write/delete sharing until process creation completes.
        var directory = Directory.CreateTempSubdirectory("LocalAI-");
        try
        {
            string[] servers = [];
            for (int pass = 0; pass < 2; pass++)
            {
                ct.ThrowIfCancellationRequested();
                using var process = new Process();
                using (var file = CodexExecutable.OpenVerified())
                {
                    var start = new ProcessStartInfo(file.Name)
                    {
                        UseShellExecute = false,
                        CreateNoWindow = true,
                        WorkingDirectory = directory.FullName,
                        RedirectStandardInput = true,
                        RedirectStandardOutput = true,
                        RedirectStandardError = true,
                        StandardInputEncoding = new UTF8Encoding(false)
                    };
                    // This route only uses an existing ChatGPT account. Inherited
                    // API credentials or URL overrides must not select a different route.
                    foreach (var key in new[] { "OPENAI_API_KEY", "CODEX_API_KEY", "OPENAI_BASE_URL", "OPENAI_API_BASE" })
                        start.Environment.Remove(key);
                    foreach (var arg in Arguments(servers)) start.ArgumentList.Add(arg);
                    process.StartInfo = start;
                    ct.ThrowIfCancellationRequested();
                    if (!process.Start()) throw InvalidAnswer();
                }

                static void Stop(Process child)
                {
                    try { if (!child.HasExited) child.Kill(true); }
                    catch (Exception e) when (e is InvalidOperationException or System.ComponentModel.Win32Exception) { }
                }
                using var cancellation = ct.Register(() => Stop(process));
                var drain = process.StandardError.BaseStream.CopyToAsync(Stream.Null, ct);
                try
                {
                    var session = new CodexSession(process.StandardInput.BaseStream, process.StandardOutput.BaseStream, ct);
                    var config = await session.InitializeAsync(directory.FullName).ConfigureAwait(false);
                    var enabled = ActiveServers(config);
                    // A restart may only happen before a thread receives any prompt.
                    if (enabled.Length != 0 && pass == 0) { servers = enabled; continue; }
                    return await session.AskAsync(config, directory.FullName, model, system, prompt).ConfigureAwait(false);
                }
                finally
                {
                    Stop(process);
                    try { await drain.WaitAsync(TimeSpan.FromSeconds(1)).ConfigureAwait(false); }
                    catch (Exception e) when (e is IOException or OperationCanceledException or TimeoutException) { }
                }
            }
            throw InvalidAnswer();
        }
        finally
        {
            try { directory.Delete(false); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }

    internal static IEnumerable<string> Arguments(string[] servers)
    {
        yield return "app-server"; yield return "--listen"; yield return "stdio://";
        foreach (var feature in Disabled) { yield return "-c"; yield return $"features.{feature}=false"; }
        foreach (string value in new[] { "web_search=\"disabled\"", "approval_policy=\"never\"", "sandbox_mode=\"read-only\"" })
        { yield return "-c"; yield return value; }
        foreach (var id in servers)
        {
            if (id.Length is 0 or > 100 || id.Any(c => !char.IsAsciiLetterOrDigit(c) && c is not ('-' or '_')))
                throw InvalidAnswer();
            yield return "-c"; yield return $"mcp_servers.{id}.enabled=false";
        }
    }

    internal async Task<JsonObject> InitializeAsync(string cwd)
    {
        await Request("initialize", new JsonObject
        {
            ["clientInfo"] = new JsonObject { ["name"] = "windows_helper", ["title"] = "WindowsHelper", ["version"] = "1.0" },
            ["capabilities"] = new JsonObject { ["experimentalApi"] = false }
        }).ConfigureAwait(false);
        await Send(new JsonObject { ["method"] = "initialized" }).ConfigureAwait(false);
        var account = await Request("account/read", new JsonObject { ["refreshToken"] = false }).ConfigureAwait(false);
        if (account["account"]?["type"]?.GetValue<string>() != "chatgpt")
            throw new ProviderError("Run codex login and sign in with ChatGPT. / 请运行 codex login 并使用 ChatGPT 登录。");
        var response = await Request("config/read", new JsonObject { ["includeLayers"] = false, ["cwd"] = cwd }).ConfigureAwait(false);
        return response["config"] as JsonObject ?? throw InvalidAnswer();
    }

    private static string[] ActiveServers(JsonObject config)
    {
        if (config["mcp_servers"] == null) return [];
        if (config["mcp_servers"] is not JsonObject { Count: <= 128 } servers) throw InvalidAnswer();
        return servers.Where(pair => pair.Value?["enabled"]?.GetValue<bool>() != false).Select(pair => pair.Key).ToArray();
    }

    internal async Task<(string Text, string Model)> AskAsync(JsonObject config, string cwd, string model, string system, string prompt)
    {
        if (config["model_provider"]?.GetValue<string>() is not (null or "openai")
            || config["openai_base_url"] != null || config["model_providers"]?["openai"] != null)
            throw new ProviderError("Choose the default OpenAI provider in Codex. / 请在 Codex 中使用默认的 OpenAI 服务。");
        if (ActiveServers(config).Length > 0 || config["web_search"]?.GetValue<string>() != "disabled" ||
            config["features"] is not JsonObject features || Disabled.Any(key => features[key]?.GetValue<bool>() != false))
            throw new ProviderError("Codex could not confirm tools are disabled. / 无法确认 Codex 已禁用工具。");
        var disabled = new JsonObject();
        foreach (var feature in Disabled) disabled[feature] = false;
        var mcp = new JsonObject();
        foreach (var pair in config["mcp_servers"] as JsonObject ?? new JsonObject()) mcp[pair.Key] = new JsonObject { ["enabled"] = false };
        var parameters = new JsonObject
        {
            ["cwd"] = cwd,
            ["approvalPolicy"] = "never",
            ["sandbox"] = "read-only",
            ["ephemeral"] = true,
            ["config"] = new JsonObject { ["features"] = disabled, ["web_search"] = "disabled", ["mcp_servers"] = mcp },
            ["developerInstructions"] = system
        };
        if (model.Length > 0) parameters["model"] = model;
        var response = await Request("thread/start", parameters).ConfigureAwait(false);
        string? thread = response["thread"]?["id"]?.GetValue<string>();
        string? actual = response["model"]?.GetValue<string>();
        if (string.IsNullOrWhiteSpace(thread) || !ValidModel(actual) || (model.Length > 0 && model != actual)
            || response["approvalPolicy"]?.GetValue<string>() != "never"
            || response["sandbox"]?["type"]?.GetValue<string>() != "readOnly"
            || response["sandbox"]?["networkAccess"]?.GetValue<bool>() != false
            || response["thread"]?["status"]?["type"]?.GetValue<string>() == "active")
            throw InvalidAnswer();

        var early = new Queue<JsonObject>();
        var started = await Request("turn/start", new JsonObject
        {
            ["threadId"] = thread,
            ["clientUserMessageId"] = Guid.NewGuid().ToString(),
            ["input"] = new JsonArray(new JsonObject { ["type"] = "text", ["text"] = prompt }),
            ["approvalPolicy"] = "never",
            ["sandboxPolicy"] = new JsonObject { ["type"] = "readOnly", ["networkAccess"] = false }
        }, early).ConfigureAwait(false);
        var turn = started["turn"] as JsonObject ?? throw InvalidAnswer();
        var id = turn["id"]?.GetValue<string>();
        if (string.IsNullOrWhiteSpace(id)) throw InvalidAnswer();
        if (turn["status"]?.GetValue<string>() is "completed" or "interrupted" or "failed")
            early.Enqueue(new JsonObject
            {
                ["method"] = "turn/completed",
                ["params"] = new JsonObject
                {
                    ["threadId"] = thread,
                    ["turn"] = turn.DeepClone()
                }
            });

        var messages = new Dictionary<string, JsonObject>();
        while (true)
        {
            ct.ThrowIfCancellationRequested();
            var evt = early.Count > 0 ? early.Dequeue() : await Read().ConfigureAwait(false);
            var p = evt["params"];
            if (p?["threadId"]?.GetValue<string>() != thread ||
                (p["turnId"] ?? p["turn"]?["id"])?.GetValue<string>() != id) continue;
            var method = evt["method"]?.GetValue<string>();
            if (method is "item/completed" or "item/started") CheckItem(p["item"], method == "item/completed");
            if (method != "turn/completed") continue;
            var end = p["turn"];
            if (end?["id"]?.GetValue<string>() != id || end["status"]?.GetValue<string>() != "completed") throw InvalidAnswer();
            if (end["items"] is JsonArray items) foreach (var item in items) CheckItem(item, true);
            else if (end["items"] != null) throw InvalidAnswer();
            var final = messages.Values.Where(m => m["phase"]?.GetValue<string>() == "final_answer").ToArray();
            var selected = final.Length > 0 ? final.AsEnumerable() : messages.Values.Where(m => m["phase"] == null);
            return (string.Join("\n\n", selected.Select(m => m["text"]?.GetValue<string>() ?? throw InvalidAnswer())).Trim(), actual!);
        }

        void CheckItem(JsonNode? item, bool completed)
        {
            var type = item?["type"]?.GetValue<string>();
            if (type is not ("userMessage" or "agentMessage" or "reasoning" or "contextCompaction")) throw InvalidAnswer();
            if (type == "agentMessage" && completed)
                messages[item!["id"]?.GetValue<string>() ?? throw InvalidAnswer()] = item.AsObject();
        }
    }

    private int nextId, offset, count, total;
    private readonly byte[] buffer = new byte[8192];

    private async Task<JsonObject> Request(string method, JsonObject parameters, Queue<JsonObject>? early = null)
    {
        int id = ++nextId;
        await Send(new JsonObject { ["id"] = id, ["method"] = method, ["params"] = parameters }).ConfigureAwait(false);
        while (true)
        {
            var message = await Read().ConfigureAwait(false);
            if (message["id"] != null)
            {
                if (message["id"]!.GetValue<int>() != id || message["error"] != null) throw InvalidAnswer();
                return message["result"] as JsonObject ?? throw InvalidAnswer();
            }
            if (early?.Count >= 256) throw InvalidAnswer();
            early?.Enqueue(message);
        }
    }

    private async Task Send(JsonObject message)
    {
        await input.WriteAsync(Encoding.UTF8.GetBytes(message.ToJsonString() + "\n"), ct).ConfigureAwait(false);
        await input.FlushAsync(ct).ConfigureAwait(false);
    }

    private async Task<JsonObject> Read()
    {
        using var line = new MemoryStream();
        while (true)
        {
            ct.ThrowIfCancellationRequested();
            if (offset == count)
            {
                count = await output.ReadAsync(buffer, ct).ConfigureAwait(false);
                offset = 0;
                total += count;
                if (count == 0 || total > 8 * 1024 * 1024) throw InvalidAnswer();
            }
            int end = Array.IndexOf(buffer, (byte)'\n', offset, count - offset);
            int length = (end < 0 ? count : end) - offset;
            if (line.Length + length > 2 * 1024 * 1024) throw InvalidAnswer();
            line.Write(buffer, offset, length);
            offset += length;
            if (end < 0) continue;
            offset++;
            if (line.Length == 0) continue;
            var message = JsonNode.Parse(line.GetBuffer().AsSpan(0, (int)line.Length)) as JsonObject ?? throw InvalidAnswer();
            // Never reply to server-initiated RPCs for tool execution, credentials or approval.
            if (message.ContainsKey("method") && message.ContainsKey("id")) throw InvalidAnswer();
            return message;
        }
    }
}

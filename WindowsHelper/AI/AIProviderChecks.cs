using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;

namespace LocalAIBaseTools;

// Offline contract checks only. No account, network connection, or installed CLI required.
internal static class AIProviderChecks
{
    internal static async Task RunAsync()
    {
        if (OperatingSystem.IsWindows() && Environment.ProcessPath != null)
        {
            // Check the real WinTrust call in the guest without starting Codex.
            using var host = File.OpenRead(Environment.ProcessPath);
            Require(!CodexExecutable.SignedBy(host, "OpenAI OpCo, LLC"));
        }
        Require(AIProviderClient.Providers.Select(p => p.Id).Order().SequenceEqual(AIContract.Routes.Keys.Order()));
        foreach (var route in AIProviderClient.Providers.Where(p => p.Id != "chatgpt"))
        {
            var handler = new Stub(route);
            using var http = new HttpClient(handler);
            string model = route.Id == "poe" ? "GPT-5.4" : "probe";
            IAnswerService client = new AIProviderClient(route.Id, model, "fixture", http);
            int requests = route.Local ? 2 : 1;
            var payload = new HelperRequest("test", HelperAction.Translate, Text: "fixture", SystemPrompt: "fixture");
            var answer = await client.TransformAsync(payload, default);
            Require(answer == new AIProviderAnswer("OK", model));
            Require(handler.Calls == requests);
            foreach (var invalid in new[] {
                payload with { Action = HelperAction.Ping },
                payload with { Action = HelperAction.ListModels },
                payload with { Action = HelperAction.SearchExtensions },
                payload with { Id = "bad\nID" },
                payload with { Text = "bad\0text" },
                payload with { SystemPrompt = "bad\0prompt" },
                payload with { Guidance = "bad\0guidance" },
                payload with { Provider = route.Id },
                payload with { BaseURL = "https://example.invalid" },
                payload with { Tone = "unknown" },
                payload with { Text = new string('x', 24_001), SystemPrompt = null }
            }) await Refused(() => client.TransformAsync(invalid, default));
            foreach (var invalid in new[] {
                new JsonObject { ["action"] = "send", ["text"] = "fixture" },
                new JsonObject { ["text"] = "fixture", ["baseURL"] = "https://example.invalid" },
                new JsonObject { ["text"] = "fixture", ["provider"] = null },
                new JsonObject { ["text"] = "fixture", ["systemPrompt"] = 123 }
            }) await Refused(() => client.TransformWorkerPayloadAsync(invalid, default));
            Require(handler.Calls == requests);
            var wire = await client.TransformWorkerPayloadAsync(new JsonObject {
                ["action"] = "polish", ["text"] = "fixture", ["systemPrompt"] = "fixture"
            }, default);
            Require(wire.Count == 2 && wire["model"]?.GetValue<string>() == model && wire["text"]?.GetValue<string>() == "OK");
            Require(handler.Calls == 2 * requests);
            handler.Probe = true;
            await client.TestConnectionAsync(default);
            handler.UnexpectedAnswer = true;
            await Refused(() => client.TestConnectionAsync(default));
            Require(handler.Calls == 4 * requests);
            handler.Probe = handler.UnexpectedAnswer = false;
            handler.Fail = true;
            await Refused(() => client.TransformAsync(payload, default));
            Require(handler.Calls == 5 * requests);
        }
        await ProtocolCheck();
    }

    private static async Task ProtocolCheck()
    {
        const string setup = """
            {"id":1,"result":{}}
            {"id":2,"result":{"account":{"type":"chatgpt"}}}
            {"id":3,"result":{"config":{"mcp_servers":{}}}}
            """;
        async Task Connect(string reply)
        {
            using var outbound = new MemoryStream();
            using var source = new MemoryStream(Encoding.UTF8.GetBytes(reply + "\n"));
            var session = new CodexSession(outbound, source, default);
            await session.InitializeAsync(".").ConfigureAwait(false);
            Require(Encoding.UTF8.GetString(outbound.ToArray()).Contains("account/read"));
        }
        await Connect(setup);
        await Refused(() => Connect(setup.Replace("chatgpt", "apiKey")));
        var disabled = new JsonObject();
        foreach (var key in CodexSession.Disabled) disabled[key] = false;
        var config = new JsonObject { ["features"] = disabled, ["web_search"] = "disabled" };
        using var requests = new MemoryStream();
        const string responses = """
            {"id":1,"result":{"thread":{"id":"t"},"approvalPolicy":"never","sandbox":{"type":"readOnly","networkAccess":false},"model":"probe"}}
            {"method":"item/completed","params":{"threadId":"t","turnId":"u","item":{"type":"agentMessage","phase":"final_answer","id":"f","text":"OK"}}}
            {"id":2,"result":{"turn":{"id":"u","status":"inProgress"}}}
            {"method":"turn/completed","params":{"threadId":"t","turn":{"id":"u","status":"completed","items":[]}}}
            """;
        async Task<string> Invoke(string reply)
        {
            using var source = new MemoryStream(Encoding.UTF8.GetBytes(reply + "\n"));
            var session = new CodexSession(requests, source, default);
            return (await session.AskAsync(config, ".", "probe", "fixture", "fixture")).Text;
        }
        Require(await Invoke(responses) == "OK");
        var emitted = Encoding.UTF8.GetString(requests.ToArray()).Trim().Split('\n').Select(x => JsonNode.Parse(x)!).ToArray();
        Require(emitted.Length == 2 && emitted[0]["params"]?["ephemeral"]?.GetValue<bool>() == true);
        Require(emitted[1]["params"]?["sandboxPolicy"]?["networkAccess"]?.GetValue<bool>() == false);
        await Refused(() => Invoke(responses.Replace("agentMessage", "commandExecution")));
        await Refused(() => Invoke(responses.Replace("readOnly", "workspaceWrite")));
        await Refused(() => Invoke(responses.Replace("turn/completed", "turn/ignored")));
        await Refused(() => Invoke("""{"method":"requestApproval","id":1}"""));
        requests.SetLength(0);
        config["model_provider"] = "other";
        await Refused(() => Invoke(responses));
        config.Remove("model_provider");
        config["mcp_servers"] = new JsonObject { ["fixture"] = new JsonObject() };
        await Refused(() => Invoke(responses));
        config.Remove("mcp_servers");
        disabled["shell_tool"] = true;
        await Refused(() => Invoke(responses));
        Require(requests.Length == 0);
    }

    private sealed class Stub(ProviderInfo route) : HttpMessageHandler
    {
        public int Calls;
        public bool Fail;
        public bool Probe;
        public bool UnexpectedAnswer;
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage message, CancellationToken ct)
        {
            Calls++;
            string url = message.RequestUri!.AbsoluteUri;
            Require(url.StartsWith(route.BaseUrl + "/", StringComparison.Ordinal));
            Require(route.Local ? message.RequestUri.IsLoopback : message.RequestUri.Scheme == "https");
            Require(message.Headers.Contains("x-api-key") == (route.Id == "claude"));
            Require((message.Headers.Authorization != null) == (route.RequiresKey && route.Id != "claude"));
            if (message.Method == HttpMethod.Get)
            {
                Require(route.Local);
                return Reply(route.Id == "ollama" ? """{"models":[{"model":"probe"}]}""" : """{"data":[{"id":"probe"}]}""");
            }
            var body = JsonNode.Parse(await message.Content!.ReadAsStringAsync(ct))!;
            Require(body["stream"]?.GetValue<bool>() == false);
            Require(body["tools"] is null or JsonArray { Count: 0 });
            Require(route.Id == "ollama" ? body["think"]?.GetValue<bool>() == false : body["think"] == null);
            var messages = (body["input"] ?? body["messages"])!.AsArray();
            Require(messages.Count == (route.Id == "claude" ? 1 : 2));
            var system = body["system"] ?? messages[0]!["content"];
            Require(system?.GetValue<string>() == (Probe ? "Answer with only the word OK." : "fixture"));
            Require(messages[^1]!["content"]?.GetValue<string>() == (Probe ? "Reply with OK." : "fixture"));
            if (Fail) return Reply("""{"model":"probe","choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"OK","tool_calls":[{}]}}]}""");
            if (route.Id is "openai-api" or "poe" or "grok")
            {
                Require(body["store"]?.GetValue<bool>() == false && body["tool_choice"]?.GetValue<string>() == "none");
                return Reply("""{"model":"probe","object":"response","status":"completed","output":[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"OK"}]}]}"""
                    .Replace("probe", body["model"]!.GetValue<string>()));
            }
            return Reply(route.Id switch
            {
                "claude" => """{"model":"probe","type":"message","role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"OK"}]}""",
                "ollama" => """{"model":"probe","done":true,"message":{"role":"assistant","content":"OK"}}""",
                _ => """{"model":"probe","choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"OK"}}]}"""
            });

            HttpResponseMessage Reply(string json) => new(HttpStatusCode.OK)
            {
                RequestMessage = message,
                Content = new StringContent(UnexpectedAnswer ? json.Replace("\"OK\"", "\"other\"") : json, Encoding.UTF8, "application/json")
            };
        }
    }

    private static async Task Refused(Func<Task> operation)
    {
        try { await operation(); }
        catch (AIProviderClient.ProviderError) { return; }
        throw new InvalidOperationException("Expected provider refusal.");
    }

    private static void Require(bool ok)
    {
        if (!ok) throw new InvalidOperationException("AI provider contract check failed.");
    }
}

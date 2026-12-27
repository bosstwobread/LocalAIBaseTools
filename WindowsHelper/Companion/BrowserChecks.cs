using System;
using System.IO;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;

namespace LocalAIBaseTools;

internal sealed partial class BrowserBridge
{
    // The private test pipe has no server loop, registry entries, browser or AI.
    public static async Task<bool> SelfTestAsync()
    {
        static bool Invalid(Action action)
        {
            try { action(); return false; }
            catch (InvalidDataException) { return true; }
        }
        const string origin = "chrome-extension://abcdefghijklmnopabcdefghijklmnop/";
        ValidateArguments([origin, "--parent-window=0"]);
        if (!Invalid(() => ValidateArguments([origin + "other", "--parent-window=0"])) ||
            !Invalid(() => ValidateArguments([origin, "--parent-window=0", "extra"])) ||
            !Invalid(() => ValidateArguments(["https://example.test/", "--parent-window=0"]))) return false;
        var request = new JsonObject
        {
            ["type"] = "invoke",
            ["extension"] = "com.example.check",
            ["command"] = "test",
            ["payload"] = "测试"
        };
        if (RequestType(request) != "invoke") return false;
        request["browser"] = "chrome";
        if (!Invalid(() => RequestType(request))) return false;
        request.Remove("browser");
        request["payload"] = new string('a', MaxPayload + 1);
        if (!Invalid(() => RequestType(request))) return false;
        request["payload"] = "测试";
        var status = new JsonObject { ["type"] = "watchStatus", ["extension"] = "com.example.check" };
        if (RequestType(status) != "watchStatus") return false;
        status["type"] = "getStatus";
        if (RequestType(status) != "getStatus") return false;
        status["type"] = "install";
        if (!Invalid(() => RequestType(status))) return false;
        string name = Name + ".test." + Guid.NewGuid().ToString("N");
        using var server = Server(name);
        using var client = Client(name);
        using var limit = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        var token = limit.Token;
        var accept = server.WaitForConnectionAsync(token);
        await client.ConnectAsync(3000, token);
        await accept;
        using var sender = Peer(server);
        using var receiver = Peer(client);
        if (sender.Id != Environment.ProcessId || receiver.Id != Environment.ProcessId) return false;
        var incoming = ReadAsync(server, MaxFrame, token);
        await WriteAsync(client, request, MaxFrame, token);
        if (!JsonNode.DeepEquals(request, await incoming)) return false;
        var response = new JsonObject { ["type"] = "status", ["enabled"] = false };
        var outgoing = ReadAsync(client, 1024, token);
        await WriteAsync(server, response, 1024, token);
        ValidateReply(await outgoing, true);
        return Invalid(() => ValidateReply(response, false));
    }
}

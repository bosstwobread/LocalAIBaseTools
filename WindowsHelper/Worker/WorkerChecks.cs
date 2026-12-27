using System;
using System.IO;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;

namespace LocalAIBaseTools;

internal static partial class ScriptWorker
{
    // Exercises the same redirected process and bridge as a real command.
    // All requests are synthetic and answered in memory without a provider.
    public static async Task<bool> SelfTestAsync()
    {
        static JsonObject Load(string body, bool allow = true) => new()
        {
            ["entrySource"] = "MacHelper.define({" + body + "})",
            ["resources"] = new JsonObject { ["sample"] = "確認" },
            ["settings"] = new JsonObject { ["mode"] = "test" },
            ["permissions"] = allow ? new JsonArray("ai.transform", "ui.panel") : new JsonArray()
        };

        const string source = """
            start() {
              if (typeof System !== 'undefined' || typeof require !== 'undefined' ||
                  typeof process !== 'undefined' || MacHelper.settings.mode !== 'test') throw Error();
            },
            commands: { async run(input) {
              return await MacHelper.ai.transform({text:MacHelper.readText("sample") + input.text},
                part => input.reportProgress({text:part.text}));
            } }
            """;
        int calls = 0;
        bool sawProgress = false;
        var reply = await InvokeStreamingAsync(Load(source), "run", new JsonObject { ["text"] = "✓" },
            async (payload, stream, token) =>
            {
                calls++;
                if ((string?)payload["text"] != "確認✓") throw Invalid();
                await stream(new JsonObject { ["text"] = "partial", ["delta"] = "partial" });
                return new JsonObject { ["text"] = "done" };
            }, default, part => sawProgress = (string?)part["text"] == "partial");
        if (calls != 1 || !sawProgress || (string?)reply["text"] != "done") return false;

        Task<JsonObject> Unexpected(JsonObject _, CancellationToken token)
        {
            calls++;
            return Task.FromResult(new JsonObject());
        }
        const string startup = "async start(){await MacHelper.ai.transform({})},commands:{run(){return {}}}";
        var oversized = Load("commands:{run(){}}");
        oversized["entrySource"] = new string('x', MaxFrame);
        foreach (var load in new[] { Load(source, false), Load(startup), Load("commands:{other(){}}"), oversized })
        {
            try
            {
                await InvokeAsync(load, "run", new JsonObject(), Unexpected, default);
                return false;
            }
            catch (InvalidDataException) { }
        }
        var detached = Load("commands:{run(){ MacHelper.ai.transform({}); return {ok:true}; }}");
        var response = await InvokeAsync(detached, "run", new JsonObject(), Unexpected, default);
        if ((bool?)response["ok"] != true || calls != 1) return false;

        using var cancelled = new CancellationTokenSource();
        try
        {
            await InvokeAsync(Load(source), "run", new JsonObject(), (_, token) =>
            {
                cancelled.Cancel();
                return Task.FromCanceled<JsonObject>(token);
            }, cancelled.Token);
            return false;
        }
        catch (OperationCanceledException) when (cancelled.IsCancellationRequested) { return true; }
    }
}

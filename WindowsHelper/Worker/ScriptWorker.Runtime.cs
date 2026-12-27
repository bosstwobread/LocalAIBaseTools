using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Json.Nodes;
using Jint;

namespace LocalAIBaseTools;

internal static partial class ScriptWorker
{
    // No CLR bridge, module loader or references to host objects. All callbacks exchange
    // JSON primitives. Never print provider input, extension exceptions or source text.
    public static int Run()
    {
        try
        {
            using var input = Console.OpenStandardInput();
            using var output = Console.OpenStandardOutput();
            using var engine = new Engine(options =>
            {
                options.DisableStringCompilation().MaxStatements(2_000_000)
                    .LimitMemory(64 * 1024 * 1024).LimitRecursion(96)
                    .TimeoutInterval(TimeSpan.FromSeconds(4));
                options.Constraints.MaxArraySize = 512 * 1024;
            });
            new Runtime(input, output, engine).Serve();
            return 0;
        }
        catch { return 1; }
    }

    private sealed class Runtime(Stream input, Stream output, Engine engine)
    {
        private string generation = "";
        private string active = "";
        private bool invoking;
        private bool finished;
        private HashSet<string> permissions = [];
        private readonly HashSet<string> pending = new(StringComparer.Ordinal);
        private readonly Queue<JsonObject> queued = new();

        private JsonObject Receive()
        {
            var message = ReadAsync(input, default).GetAwaiter().GetResult();
            string key = Text(message["generation"], 128);
            if (key.Length == 0 || (generation.Length != 0 && key != generation)) throw Invalid();
            generation = key;
            return message;
        }

        private void Send(JsonObject body)
        {
            body["generation"] = generation;
            SendAsync(output, body, default).GetAwaiter().GetResult();
        }

        private string Begin(JsonObject message, string method)
        {
            if (Text(message["method"], 64) != method) throw Invalid();
            active = Text(message["id"], 128);
            if (active.Length == 0) throw Invalid();
            finished = false;
            invoking = method == "invoke";
            return active;
        }

        private static JsonObject Decode(string value, int limit)
        {
            if (Encoding.UTF8.GetByteCount(value) > limit) throw Invalid();
            return JsonNode.Parse(value) as JsonObject ?? throw Invalid();
        }

        private void Finish(string id, bool ok, string encoded)
        {
            if (finished || active.Length == 0 || id != active) throw Invalid();
            finished = true;
            Send(new JsonObject
            {
                ["id"] = id,
                ["ok"] = ok,
                ["result"] = ok ? Decode(encoded, 192 * 1024) : null
            });
        }

        private bool Progress(string id, string encoded)
        {
            if (!invoking || finished || id != active || !permissions.Contains("ui.panel")) return false;
            Send(new JsonObject { ["id"] = id, ["type"] = "progress", ["result"] = Panel(Decode(encoded, 128 * 1024)) });
            return true;
        }

        private void Capability(string id, string encoded)
        {
            if (!invoking || finished || !permissions.Contains("ai.transform") || id.Length is < 1 or > 128
                || pending.Count >= 8 || !pending.Add(id)) throw Invalid();
            queued.Enqueue(new JsonObject
            {
                ["id"] = id,
                ["type"] = "capability",
                ["capability"] = "ai.transform",
                ["payload"] = Decode(encoded, 128 * 1024)
            });
        }

        private void Invoke(string name, params object[] args)
        {
            engine.Invoke(name, args);
            engine.Advanced.ProcessTasks();
        }

        internal void Serve()
        {
            var load = Receive();
            var source = Text(load["entrySource"], 192 * 1024);
            if (load["resources"] is not JsonObject resources || resources.Count > 128
                || resources.Any(pair => pair.Value is not JsonValue value || !value.TryGetValue<string>(out _))
                || load["settings"] is not JsonObject settings) throw Invalid();
            permissions = Permissions(load);

            engine.SetValue("__nativeFinish", new Action<string, bool, string>(Finish));
            engine.SetValue("__nativeProgress", new Func<string, string, bool>(Progress));
            engine.SetValue("__nativeCapability", new Action<string, string>(Capability));
            engine.Execute(WorkerBootstrap.Script(resources.ToJsonString(), settings.ToJsonString()));
            engine.Execute(source);
            Invoke("__mhStart", Begin(load, "load"));
            if (!finished) throw Invalid();

            var call = Receive();
            if (call["input"] is not JsonObject argument) throw Invalid();
            Invoke("__mhInvoke", Begin(call, "invoke"), Text(call["command"], 64), argument.ToJsonString(Wire));
            while (!finished)
            {
                // Flush after the JS turn only if the command is still awaiting a result.
                // A command returning immediately must not leave detached AI work.
                while (queued.TryDequeue(out var next)) Send(next);
                if (pending.Count == 0) throw Invalid();
                var answer = Receive();
                string id = Text(answer["id"], 128);
                switch (Text(answer["method"], 64))
                {
                    case "capabilityProgress" when pending.Contains(id) && answer["progress"] is JsonObject progress:
                        Invoke("__mhCapabilityProgress", id, progress.ToJsonString(Wire));
                        break;
                    case "capabilityResult" when pending.Remove(id) && answer["result"] is JsonObject result:
                        Invoke("__mhCapabilityResult", id, true, result.ToJsonString(Wire));
                        break;
                    default: throw Invalid();
                }
            }

            invoking = false;
            pending.Clear();
            Invoke("__mhCancelCapabilities");
            Invoke("__mhStop", Begin(Receive(), "stop"));
            if (!finished) throw Invalid();
        }
    }
}

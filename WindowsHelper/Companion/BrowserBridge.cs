using System;
using System.Buffers.Binary;
using System.IO;
using System.IO.Pipes;
using System.Security.Principal;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace LocalAIBaseTools;

// Separate from website discovery. No HTTP listener, no general helper commands,
// and no extension identity or browser authority taken from a web page.
internal sealed partial class BrowserBridge : IDisposable
{
    private const string Name = "com.localaibasetools.companion";
    private const int MaxFrame = HostLimits.CompanionFrameBytes;
    private const int MaxPayload = HostLimits.CompanionBytes;
    private const PipeOptions Options = PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly;
    private static readonly JsonSerializerOptions Wire = new() { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };
    private readonly CancellationTokenSource stop = new();
    private readonly Func<BrowserGrant, JsonObject, CancellationToken, Task<JsonObject>> receive;
    private readonly SemaphoreSlim slots = new(16);
    private static string PipeName
    {
        get
        {
            using var identity = WindowsIdentity.GetCurrent();
            return Name + "." + (identity.User?.Value ?? throw new UnauthorizedAccessException());
        }
    }

    public BrowserBridge(Func<BrowserGrant, JsonObject, Task<JsonObject>> receive)
        : this((grant, request, _) => receive(grant, request)) { }

    public BrowserBridge(Func<BrowserGrant, JsonObject, CancellationToken, Task<JsonObject>> receive)
    {
        this.receive = receive;
        _ = ListenAsync(stop.Token);
    }

    public void Dispose() => stop.Cancel();

    private static NamedPipeServerStream Server(string name) =>
        new(name, PipeDirection.InOut, 16, PipeTransmissionMode.Byte, Options);

    private static NamedPipeClientStream Client(string name) =>
        new(".", name, PipeDirection.InOut, Options, TokenImpersonationLevel.Identification);

    private async Task ListenAsync(CancellationToken cancel)
    {
        while (!cancel.IsCancellationRequested)
        {
            NamedPipeServerStream? pipe = null;
            try
            {
                await slots.WaitAsync(cancel).ConfigureAwait(false);
                pipe = Server(PipeName);
                await pipe.WaitForConnectionAsync(cancel).ConfigureAwait(false);
                _ = ServeAsync(pipe, cancel);
            }
            catch
            {
                pipe?.Dispose();
                if (cancel.IsCancellationRequested) break;
                slots.Release();
                await Task.Delay(1000).ConfigureAwait(false);
            }
        }
    }

    private async Task ServeAsync(NamedPipeServerStream pipe, CancellationToken cancel)
    {
        using (pipe)
        using (var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancel))
            try
            {
                deadline.CancelAfter(TimeSpan.FromSeconds(5));
                using var relay = Peer(pipe);
                if (relay.Id == Environment.ProcessId) return;
                var browser = BrowserOf(relay);
                var token = deadline.Token;
                var envelope = await ReadAsync(pipe, MaxFrame + 1024, token).ConfigureAwait(false);
                if (envelope.Count != 2 || envelope["message"] is not JsonObject request) return;
                var caller = new BrowserGrant(browser, ExtensionId((string?)envelope["origin"]));
                var kind = RequestType(request);
                var watching = kind == "watchStatus";
                var status = kind != "invoke";
                deadline.CancelAfter(TimeSpan.FromSeconds(watching ? 1800 : status ? 5 : 60));
                // One request per pipe. EOF, another frame, or relay death ends the watch.
                _ = ObserveDisconnectAsync(pipe, deadline);
                bool? last = null;
                do
                {
                    if (relay.HasExited) break;
                    token.ThrowIfCancellationRequested();
                    var reply = await receive(caller, request, token).WaitAsync(TimeSpan.FromSeconds(status ? 5 : 60), token)
                        .ConfigureAwait(false);
                    ValidateReply(reply, status);
                    bool? enabled = (bool?)reply["enabled"];
                    if (enabled == null || last != enabled)
                        await WriteAsync(pipe, reply, status ? 1024 : MaxFrame, token).ConfigureAwait(false);
                    if (!watching || enabled == null) break;
                    last = enabled;
                    await Task.Delay(2000, token).ConfigureAwait(false);
                }
                while (!token.IsCancellationRequested);
            }
            catch { /* Never echo malformed inputs, provider errors or user content. */ }
            finally { deadline.Cancel(); slots.Release(); }
    }

    private static async Task ObserveDisconnectAsync(Stream pipe, CancellationTokenSource deadline)
    {
        try { await pipe.ReadAsync(new byte[1], deadline.Token).ConfigureAwait(false); }
        catch { }
        try { deadline.Cancel(); } catch (ObjectDisposedException) { }
    }

    // Main calls this only for a native-messaging launch, before opening any WPF UI.
    public static int Run(string[] args)
    {
        try
        {
            ValidateArguments(args);
            using var self = System.Diagnostics.Process.GetCurrentProcess();
            _ = BrowserOf(self);
            using var input = Console.OpenStandardInput();
            using var output = Console.OpenStandardOutput();
            using var limit = new Timer(_ => Environment.Exit(1), null, 10_000, Timeout.Infinite);
            var request = ReadAsync(input, MaxFrame, default).GetAwaiter().GetResult();
            string kind = RequestType(request);
            bool watching = kind == "watchStatus", status = kind != "invoke";
            limit.Change(watching ? 1_810_000 : status ? 10_000 : 70_000, Timeout.Infinite);
            using var pipe = Client(PipeName);
            pipe.Connect(3000);
            using var host = Peer(pipe);
            if (host.Id == self.Id) return 1;
            // Browser closes native stdin when it closes its port. End this dedicated
            // relay as well, even if blocked in a synchronous console read or write.
            new Thread(() =>
            {
                try { input.ReadByte(); } catch { }
                Environment.Exit(0);
            })
            { IsBackground = true }.Start();
            var envelope = new JsonObject { ["origin"] = args[0], ["message"] = request };
            WriteAsync(pipe, envelope, MaxFrame + 1024, default).GetAwaiter().GetResult();
            do
            {
                int size = status ? 1024 : MaxFrame;
                var reply = ReadAsync(pipe, size, default).GetAwaiter().GetResult();
                ValidateReply(reply, status);
                WriteAsync(output, reply, size, default).GetAwaiter().GetResult();
                if (!watching || reply["enabled"] == null) break;
            }
            while (!host.HasExited);
            return 0;
        }
        catch { return 1; }
    }

    private static string ExtensionId(string? origin)
    {
        var match = Regex.Match(origin ?? "", @"\Achrome-extension://([a-p]{32})/\z");
        if (!match.Success) throw new InvalidDataException();
        return match.Groups[1].Value;
    }

    private static void ValidateArguments(string[] args)
    {
        if (args.Length != 2 || !Regex.IsMatch(args[1], @"\A--parent-window=[0-9]{1,20}\z"))
            throw new InvalidDataException();
        ExtensionId(args[0]);
    }

    private static string RequestType(JsonObject request)
    {
        string extension = (string?)request["extension"] ?? "";
        if (extension.Length > 128 || !Regex.IsMatch(extension, @"\A[a-z][a-z0-9-]*(?:\.[a-z][a-z0-9-]*){1,7}\z"))
            throw new InvalidDataException();
        string? kind = (string?)request["type"];
        if (kind is "watchStatus" or "getStatus" && request.Count == 2) return kind;
        if (kind != "invoke" || request.Count != 4 ||
            !Regex.IsMatch((string?)request["command"] ?? "", @"\A[a-z][a-z0-9-]{0,47}\z") ||
            !Payload(request)) throw new InvalidDataException();
        return kind;
    }

    private static bool Payload(JsonObject obj) =>
        (string?)obj["payload"] is string payload && Encoding.UTF8.GetByteCount(payload) <= MaxPayload;

    private static void ValidateReply(JsonObject reply, bool status)
    {
        if (reply.Count == 2)
        {
            if (status && (string?)reply["type"] == "status" && (bool?)reply["enabled"] != null) return;
            if (!status && (bool?)reply["ok"] == true && Payload(reply)) return;
            if ((bool?)reply["ok"] == false && (string?)reply["error"] is "invalid" or "unavailable" or "busy" or "failed") return;
        }
        throw new InvalidDataException();
    }

    private static async Task<JsonObject> ReadAsync(Stream pipe, int max, CancellationToken ct)
    {
        byte[] prefix = new byte[4];
        await pipe.ReadExactlyAsync(prefix, ct).ConfigureAwait(false);
        int length = BinaryPrimitives.ReadInt32LittleEndian(prefix);
        if (length <= 0 || length > max) throw new InvalidDataException();
        byte[] frame = new byte[length];
        await pipe.ReadExactlyAsync(frame, ct).ConfigureAwait(false);
        return JsonNode.Parse(frame, documentOptions: new JsonDocumentOptions { MaxDepth = 4 }) as JsonObject
            ?? throw new InvalidDataException();
    }

    private static async Task WriteAsync(Stream pipe, JsonObject frame, int max, CancellationToken ct)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(frame, Wire);
        if (bytes.Length > max) throw new InvalidDataException();
        byte[] prefix = new byte[4];
        BinaryPrimitives.WriteInt32LittleEndian(prefix, bytes.Length);
        await pipe.WriteAsync(prefix, ct).ConfigureAwait(false);
        await pipe.WriteAsync(bytes, ct).ConfigureAwait(false);
        await pipe.FlushAsync(ct).ConfigureAwait(false);
    }
}

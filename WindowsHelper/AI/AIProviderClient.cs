using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Net.Http;
using System.Text;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;

namespace LocalAIBaseTools;

// Only the host chooses a route. Localized labels and UI order are platform
// details. All destinations, authentication and wire formats come from Shared/ai.json.
internal sealed record ProviderInfo(string Id, string Name)
{
    private AIRoute Route => AIContract.Routes[Id];
    internal bool Local => Route.Auth == AIAuth.Local;
    internal AIFormat Format => Route.Format;
    public string BaseUrl => Route.BaseURL;
    public string DefaultModel => Route.OnlyModel;
    public bool RequiresKey => Route.Auth == AIAuth.ApiKey;
    public override string ToString() => Name;
}

internal sealed class AIProviderClient : IAnswerService
{
    public static IReadOnlyList<ProviderInfo> Providers { get; } = Array.AsReadOnly<ProviderInfo>([
        new("chatgpt", "ChatGPT (Codex)"),
        new("ollama", "Ollama"),
        new("lmstudio", "LM Studio"),
        new("openai-api", "OpenAI API"),
        new("gemini", "Gemini API"),
        new("claude", "Claude API"),
        new("grok", "Grok API"),
        new("perplexity", "Perplexity Orchestrator API"),
        new("mistral", "Mistral API"),
        new("meta", "Meta Model API"),
        new("poe", "Poe API"),
        new("doubao", "Doubao · 豆包 (Ark)"),
        new("qwen", "Qwen · 千问"),
        new("kimi", "Kimi (Moonshot AI)"),
        new("hunyuan", "Tencent Hunyuan · 腾讯混元"),
        new("deepseek", "DeepSeek API")
    ]);

    // A single connection pool contains no default credentials, cookies or request headers.
    private static readonly HttpClient Client = new(new SocketsHttpHandler
    {
        UseProxy = false,
        AllowAutoRedirect = false,
        UseCookies = false,
        PooledConnectionLifetime = TimeSpan.FromMinutes(5)
    })
    { Timeout = Timeout.InfiniteTimeSpan };
    private readonly ProviderInfo provider;
    private readonly string model;
    private readonly string apiKey;
    private readonly HttpClient http;

    public AIProviderClient(string providerId, string model = "", string apiKey = "")
        : this(providerId, model, apiKey, Client) { }

    internal AIProviderClient(string providerId, string model, string apiKey, HttpClient transport)
    {
        provider = Providers.SingleOrDefault(p => p.Id == providerId)
            ?? throw new ProviderError("Choose an AI provider. / 请选择 AI 服务。");
        this.model = model.Length == 0 ? provider.DefaultModel : model;
        this.apiKey = provider.RequiresKey ? apiKey : "";
        http = transport;
    }

    internal static bool ValidModel(string? id) => !string.IsNullOrWhiteSpace(id)
        && Encoding.UTF8.GetByteCount(id) <= AIContract.ModelBytes && !id.Any(char.IsControl);

    public void Preflight()
    {
        ValidateSettings();
        if (provider.Id == "chatgpt") CodexExecutable.OpenVerified().Dispose();
    }

    private void ValidateSettings()
    {
        if ((provider.Id != "chatgpt" || model.Length > 0) && !ValidModel(model))
            throw new ProviderError("Enter a model ID. / 请输入模型 ID。");
        if (provider.Id == "poe" && model != provider.DefaultModel)
            throw new ProviderError("Choose GPT-5.4 for Poe. / Poe 请选择 GPT-5.4。");
        if (provider.RequiresKey && (apiKey.Length is 0 or > 4096 || apiKey.Any(c => c is < '!' or > '~')))
            throw new ProviderError("Enter this provider’s API key. / 请输入该服务的 API 密钥。");
    }

    public async Task TestConnectionAsync(CancellationToken ct)
    {
        var result = await AnswerAsync(AIContract.ProbeSystem, AIContract.ProbePrompt, true, ct).ConfigureAwait(false);
        if (!string.Equals(result.Text.Trim(), "OK", StringComparison.OrdinalIgnoreCase))
            throw new ProviderError("Unexpected test answer. / 测试回复不符合预期。");
    }

    public Task<AIProviderAnswer> TransformAsync(HelperRequest payload, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var text = payload.Text;
        var system = payload.SystemPrompt;
        var language = payload.TargetLanguage ?? "zh-CN";
        var tone = payload.Tone ?? "professional";
        var guidance = payload.Guidance;
        if (string.IsNullOrEmpty(payload.Id) || Encoding.UTF8.GetByteCount(payload.Id) > HostLimits.RequestIDBytes ||
            payload.Id.Any(char.IsControl) ||
            payload.Action is not (HelperAction.Translate or HelperAction.Polish) ||
            string.IsNullOrWhiteSpace(text) || text.Contains('\0') ||
            !AIContract.Languages.Contains(language) || !AIContract.Tones.Contains(tone) ||
            (payload.Model is { Length: > 0 } && payload.Model != model) ||
            payload.Provider != null || payload.BaseURL != null ||
            (guidance != null && !Bounded(guidance, AIContract.PromptCharacters, AIContract.PromptBytes))) throw InvalidInput();

        // Explicit prompts and the original UTF-8 data come from the extension unchanged.
        if (system != null)
        {
            if (string.IsNullOrWhiteSpace(system) || !Bounded(system, AIContract.PromptCharacters, AIContract.PromptBytes)
                || Encoding.UTF8.GetByteCount(text) > AIContract.ExplicitPromptTextBytes) throw InvalidInput();
            return AnswerAsync(system, text, false, ct);
        }
        if (!Bounded(text, AIContract.TextCharacters, AIContract.TextBytes)) throw InvalidInput();
        var data = new JsonObject
        {
            ["action"] = payload.Action == HelperAction.Polish ? "polish" : "translate",
            ["text"] = text,
            ["targetLanguage"] = payload.Action == HelperAction.Polish ? "en" : language,
            ["tone"] = tone
        };
        if (!string.IsNullOrEmpty(guidance)) data["guidance"] = guidance;
        return AnswerAsync(AIContract.AnswerInstructions, data.ToJsonString(), false, ct);
    }

    private static bool Bounded(string s, int characters, int bytes) =>
        !s.Contains('\0') && Encoding.UTF8.GetByteCount(s) <= bytes && new StringInfo(s).LengthInTextElements <= characters;

    private async Task<AIProviderAnswer> AnswerAsync(string system, string prompt, bool test, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        ValidateSettings();
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
        deadline.CancelAfter(TimeSpan.FromSeconds(120));
        try
        {
            var result = provider.Id == "chatgpt"
                ? await Task.Run(() => CodexSession.AnswerAsync(model, system, prompt, deadline.Token), deadline.Token).ConfigureAwait(false)
                : await TextService.AnswerAsync(http, provider, model, apiKey, system, prompt, test, deadline.Token).ConfigureAwait(false);
            deadline.Token.ThrowIfCancellationRequested();
            if (!ValidModel(result.Model) || string.IsNullOrWhiteSpace(result.Text)
                || result.Text.Contains('\0') || Encoding.UTF8.GetByteCount(result.Text) > HostLimits.PanelBytes)
                throw InvalidAnswer();
            return result;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (OperationCanceledException) { throw new ProviderError("AI request timed out. / AI 请求超时。"); }
        catch (ProviderError) { throw; }
        catch (Exception) { throw new ProviderError("Check the AI service, account and model. / 请检查 AI 服务、账号和模型。"); }
    }

    internal sealed class ProviderError(string message) : InvalidOperationException(message);
    internal static ProviderError InvalidAnswer() => new("Expected a complete text answer without tools. / 需要不含工具调用的完整文本回复。");
    internal static ProviderError InvalidInput() => new("Invalid extension request. / 扩展的 AI 请求无效。");
}

// The worker owns the JSON wire format. Only approved transformation inputs
// enter the typed service, with an ID issued by the host for each request.
internal static class WorkerAnswerAdapter
{
    internal static async Task<JsonObject> TransformWorkerPayloadAsync(this IAnswerService service,
        JsonObject payload, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        if (payload.ContainsKey("provider") || payload.ContainsKey("baseURL")) throw AIProviderClient.InvalidInput();
        string? Field(string name) => payload[name] switch
        {
            null => null,
            JsonValue v when v.TryGetValue<string>(out var value) => value,
            _ => throw AIProviderClient.InvalidInput()
        };
        var action = Field("action") switch
        {
            null or "translate" => HelperAction.Translate,
            "polish" => HelperAction.Polish,
            _ => throw AIProviderClient.InvalidInput()
        };
        var request = new HelperRequest(Guid.NewGuid().ToString("N"), action, Text: Field("text"),
            TargetLanguage: Field("targetLanguage"), Tone: Field("tone"), Model: Field("model"),
            Guidance: Field("guidance"), SystemPrompt: Field("systemPrompt"));
        var answer = await service.TransformAsync(request, ct).ConfigureAwait(false);
        return new JsonObject { ["text"] = answer.Text, ["model"] = answer.Model };
    }
}

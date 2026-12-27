using System;
using System.Collections.Generic;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
using static LocalAIBaseTools.AIProviderClient;

namespace LocalAIBaseTools;

internal static class TextService
{
    public static async Task<AIProviderAnswer> AnswerAsync(HttpClient http, ProviderInfo route,
        string model, string apiKey, string system, string prompt, bool test, CancellationToken ct)
    {
        bool ollama = route.Format == AIFormat.Ollama, claude = route.Format == AIFormat.Messages;
        bool responses = route.Format == AIFormat.Responses;
        if (route.Local)
        {
            var catalog = await SendAsync(ollama ? "api/tags" : "models", null).ConfigureAwait(false);
            if (catalog[ollama ? "models" : "data"] is not JsonArray { Count: <= HostLimits.ProviderModels } models)
                throw InvalidAnswer();
            var ids = new HashSet<string>(StringComparer.Ordinal);
            foreach (var entry in models)
            {
                var id = (ollama ? entry?["model"] ?? entry?["name"] : entry?["id"])?.GetValue<string>();
                if (!ValidModel(id) || !ids.Add(id!)) throw InvalidAnswer();
            }
            if (!ids.Contains(model)) throw new ProviderError("Load the selected local model first. / 请先加载所选的本地模型。");
        }

        var messages = new JsonArray();
        if (!claude) messages.Add(new JsonObject { ["role"] = "system", ["content"] = system });
        messages.Add(new JsonObject { ["role"] = "user", ["content"] = prompt });
        var body = new JsonObject { ["model"] = model, ["stream"] = false, [responses ? "input" : "messages"] = messages };
        // Local transformations need only the final response. Keep the extension's
        // prompt and response format intact, including its own JSON validation.
        if (ollama) body["think"] = false;
        if (responses)
        {
            body["tools"] = new JsonArray();
            body["tool_choice"] = "none";
            body["store"] = false;
            body["max_output_tokens"] = test ? 256 : 8192;
        }
        else if (claude)
        {
            body["system"] = system;
            body["max_tokens"] = test ? 256 : 8192;
        }
        else if (route.Id == "meta")
        {
            body["store"] = false;
            if (test) body["max_completion_tokens"] = 256;
        }
        else if (test && !route.Local) body["max_tokens"] = 256;

        var path = responses ? "responses" : claude ? "messages" : ollama ? "api/chat" : "chat/completions";
        var reply = await SendAsync(path, body).ConfigureAwait(false);
        string actual = reply["model"]?.GetValue<string>() ?? throw InvalidAnswer();
        if (route.Local && actual != model) throw InvalidAnswer();
        return new AIProviderAnswer(ReadText(reply, route), actual);

        async Task<JsonObject> SendAsync(string relative, JsonObject? data)
        {
            var url = new Uri(route.BaseUrl + "/" + relative);
            using var request = new HttpRequestMessage(data == null ? HttpMethod.Get : HttpMethod.Post, url);
            request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            if (data != null) request.Content = new StringContent(data.ToJsonString(), Encoding.UTF8, "application/json");
            if (claude)
            {
                request.Headers.Add("x-api-key", apiKey);
                request.Headers.Add("anthropic-version", "2023-06-01");
            }
            else if (route.RequiresKey)
            {
                request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", apiKey);
            }

            using var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
            if (!response.IsSuccessStatusCode)
                throw new ProviderError($"AI service error / AI 服务出错 (HTTP {(int)response.StatusCode})");
            if (response.RequestMessage?.RequestUri != url) throw InvalidAnswer();
            const int max = HostLimits.ProviderResponseBytes;
            if (response.Content.Headers.ContentLength > max) throw InvalidAnswer();
            await using var stream = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
            byte[] buffer = new byte[max + 1];
            int count = await stream.ReadAtLeastAsync(buffer, buffer.Length, false, ct).ConfigureAwait(false);
            if (count > max || JsonNode.Parse(buffer.AsSpan(0, count)) is not JsonObject obj || obj["error"] != null)
                throw InvalidAnswer();
            return obj;
        }
    }

    private static string ReadText(JsonObject reply, ProviderInfo route)
    {
        if (route.Format == AIFormat.Responses)
        {
            if (reply["object"]?.GetValue<string>() != "response" || reply["status"]?.GetValue<string>() != "completed"
                || reply["incomplete_details"] != null || reply["output"] is not JsonArray { Count: > 0 and <= 256 } output)
                throw InvalidAnswer();
            string? answer = null;
            foreach (var item in output)
            {
                var type = item?["type"]?.GetValue<string>();
                if (type == "reasoning") continue;
                if (type != "message" || answer != null || item?["role"]?.GetValue<string>() != "assistant"
                    || item["status"]?.GetValue<string>() != "completed") throw InvalidAnswer();
                answer = Parts(item["content"], true);
            }
            return answer ?? throw InvalidAnswer();
        }
        if (route.Format == AIFormat.Messages)
        {
            if (reply["type"]?.GetValue<string>() != "message" || reply["role"]?.GetValue<string>() != "assistant"
                || reply["stop_reason"]?.GetValue<string>() != "end_turn") throw InvalidAnswer();
            return Parts(reply["content"], false);
        }
        JsonNode? message;
        if (route.Format == AIFormat.Ollama)
        {
            if (reply["done"]?.GetValue<bool>() != true || reply["done_reason"]?.GetValue<string>() is not (null or "stop"))
                throw InvalidAnswer();
            message = reply["message"];
        }
        else
        {
            if (reply["choices"] is not JsonArray { Count: 1 } choices || choices[0]?["finish_reason"]?.GetValue<string>() != "stop")
                throw InvalidAnswer();
            message = choices[0]?["message"];
        }
        if (message?["role"]?.GetValue<string>() != "assistant" || message["tool_calls"] is not (null or JsonArray { Count: 0 })
            || message["function_call"] != null || message["refusal"] != null) throw InvalidAnswer();
        if (route.Id == "mistral" && message["content"] is JsonArray parts) return Parts(parts, false);
        return message["content"]?.GetValue<string>() ?? throw InvalidAnswer();
    }

    private static string Parts(JsonNode? node, bool responses)
    {
        if (node is not JsonArray { Count: > 0 and <= 256 } entries) throw InvalidAnswer();
        var text = new StringBuilder();
        foreach (var part in entries)
        {
            string? type = part?["type"]?.GetValue<string>();
            if (!responses && type is "thinking" or "redacted_thinking") continue;
            if (type != (responses ? "output_text" : "text")) throw InvalidAnswer();
            text.Append(part?["text"]?.GetValue<string>() ?? throw InvalidAnswer());
        }
        return text.ToString();
    }
}

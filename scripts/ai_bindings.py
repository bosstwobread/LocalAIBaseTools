"""Compile the shared answer policy into the two standalone host builds."""

import json
import re
from string import Template
from urllib.parse import urlsplit


def unique_pairs(items):
    result = {}
    for key, value in items:
        if key in result:
            raise ValueError(f"Duplicate key {key}")
        result[key] = value
    return result


def literal(value):
    return json.dumps(value, ensure_ascii=False)


def upper(name):
    return name[0].upper() + name[1:]


def validate_provider(route):
    # A bad contract must fail generation, before any host can use credentials.
    auth, fmt = route["auth"], route["format"]
    raw = route.get("baseURL", "")
    url = urlsplit(raw)
    if auth == "cli":
        valid = fmt == "cli" and not raw
    elif auth == "local":
        valid = (
            fmt in ("ollama", "completions")
            and url.scheme == "http"
            and url.hostname == "127.0.0.1"
            and url.port
        )
    elif auth in ("apiKey", "account"):
        valid = (
            fmt in ("completions", "responses", "messages")
            and url.scheme == "https"
            and url.hostname
            and url.port is None
        )
    else:
        valid = False
    if (
        not valid
        or url.username is not None
        or url.query
        or url.fragment
        or raw != url.geturl()
        or set(route)
        - {"id", "swift", "auth", "format", "macOnly", "baseURL", "onlyModel"}
        or not re.fullmatch(r"[a-z0-9-]+", route["id"])
        or not re.fullmatch(r"[a-z][A-Za-z0-9]*", route.get("swift", route["id"]))
        or type(route.get("macOnly", False)) is not bool
    ):
        raise ValueError(f"Invalid AI route {route['id']}")
    if route["id"] in ("poe", "poe-account") and (
        fmt != "responses" or not route.get("onlyModel")
    ):
        raise ValueError(
            "Poe connections require a fixed direct model on the Responses API"
        )


def ai_bindings(root):
    data = json.loads(
        (root / "Shared/ai.json").read_text(encoding="utf-8"),
        object_pairs_hook=unique_pairs,
    )
    required_disabled = {
        "shell_tool",
        "apps",
        "plugins",
        "browser_use",
        "multi_agent",
        "computer_use",
    }
    if not required_disabled.issubset(data["disabledFeatures"]):
        raise ValueError("Missing mandatory disabled Codex features")
    header = "// Generated from Shared/ai.json by scripts/generate-host-services.py. Do not edit.\n"
    cases, destinations, windows = [], [], []
    seen = set()
    for route in data["providers"]:
        validate_provider(route)
        key = route["id"]
        if key in seen:
            raise ValueError(f"Duplicate AI route {key}")
        seen.add(key)
        case = route.get("swift", key)
        auth, fmt = route["auth"], route["format"]
        url, model = (
            literal(route.get("baseURL", "")),
            literal(route.get("onlyModel", "")),
        )
        cases.append(f"    case {case} = {literal(key)}")
        destinations.append(
            f"        case .{case}: return .init(auth: .{auth}, format: .{fmt}, baseURL: {url}, onlyModel: {model})"
        )
        if not route.get("macOnly"):
            if auth == "account" or (auth == "cli" and key != "chatgpt"):
                raise ValueError(f"Missing Windows account adapter for {key}")
            windows.append(
                f"        [{literal(key)}] = new(AIAuth.{upper(auth)}, AIFormat.{upper(fmt)}, {url}, {model}),"
            )

    swift_constants, cs_constants = [], []
    for name, value in data["limits"].items():
        if (
            not re.fullmatch("[a-z][A-Za-z]+", name)
            or type(value) is not int
            or not 1 <= value <= 2**31 - 1
        ):
            raise ValueError(f"Invalid AI request limit {name}")
        swift_constants.append(f"    static let {name} = {value}")
        cs_constants.append(f"    internal const int {upper(name)} = {value};")
    for name in ("languages", "tones", "disabledFeatures"):
        items = data[name]
        if (
            not isinstance(items, list)
            or not items
            or len(set(items)) != len(items)
            or any(not re.fullmatch(r"[a-zA-Z0-9_-]+", value) for value in items)
        ):
            raise ValueError(f"Invalid AI policy {name}")
        swift_constants.append(f"    static let {name} = {literal(items)}")
        cs_constants.append(
            f"    internal static readonly IReadOnlyList<string> {upper(name)} = {literal(items)};"
        )
    for name in ("probePrompt", "probeSystem", "answerInstructions"):
        if not isinstance(data[name], str) or not data[name].strip():
            raise ValueError(f"Invalid AI prompt {name}")
        value = literal(data[name])
        swift_constants.append(f"    static let {name} = {value}")
        cs_constants.append(f"    internal const string {upper(name)} = {value};")

    swift = header + Template("""
public enum AIProvider: String, Codable, CaseIterable, Sendable {
$cases

    var route: AIContract.Route {
        switch self {
$destinations
        }
    }
}

enum AIContract {
    enum Auth: Sendable { case cli, local, apiKey, account }
    enum Format: Sendable { case cli, ollama, completions, responses, messages }
    struct Route: Sendable {
        let auth: Auth
        let format: Format
        let baseURL: String
        let onlyModel: String
    }

$constants
}
""").substitute(
        cases="\n".join(cases),
        destinations="\n".join(destinations),
        constants="\n".join(swift_constants),
    )
    cs = (
        "// <auto-generated />\n"
        + header
        + Template("""using System.Collections.Frozen;
using System.Collections.Generic;

namespace LocalAIBaseTools;

internal enum AIAuth { Cli, Local, ApiKey }
internal enum AIFormat { Cli, Ollama, Completions, Responses, Messages }
internal sealed record AIRoute(AIAuth Auth, AIFormat Format, string BaseUrl, string OnlyModel);

internal static class AIContract
{
    internal static readonly FrozenDictionary<string, AIRoute> Routes = new Dictionary<string, AIRoute>
    {
$routes
    }.ToFrozenDictionary();

$constants
}
""").substitute(routes="\n".join(windows), constants="\n".join(cs_constants))
    )
    return {
        root / "MacHelper/Runtime/AIContract.generated.swift": swift,
        root / "WindowsHelper/AI/AIContract.g.cs": cs,
    }

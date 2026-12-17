#!/usr/bin/env -S dotnet --
// Run with: dotnet run --file TajAgents.cs --no-launch-profile --verbosity quiet
// OverShell supplies versioned JSON-line snapshots on stdin; stdout is its command channel.
#:property TargetFramework=net11.0-windows
#:property Nullable=enable
#:property ImplicitUsings=enable

using System.Globalization;
using System.IO.Pipes;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading.Channels;

public static class TajAgents
{
    public static async Task<int> Main()
    {
        Console.InputEncoding = new UTF8Encoding(false);
        Console.OutputEncoding = new UTF8Encoding(false);
        try
        {
            await new TajAgentBridge(Console.In, Console.Out, Console.Error).RunAsync();
            return 0;
        }
        catch (Exception exception)
        {
            Console.Error.WriteLine($"Taj agents: {exception.Message}");
            return 1;
        }
    }
}

public sealed record TajAgentOptions(JsonObject Settings)
{
    public const int Slots = 12; // Match the twelve optional slots in shubbak.kdl.
    public bool ShowIdle => Flag(Settings, "showIdle");
    public bool ShowExited => Flag(Settings, "showExited");
    public bool ShowUnknown => Flag(Settings, "showUnknown", true);
    public bool ShowCount => Flag(Settings, "showCount", true);
    public bool ShowHarnessIcons => Flag(Settings, "showHarnessIcons", true);
    public bool ShowNumbers => Flag(Settings, "showNumbers", true);
    public string IconColour => Text(Settings, "iconColour") ?? "#cdd6f4";
    public bool DeduplicateSessions => Flag(Settings, "deduplicateSessions", true);
    public int MaxAgents => Math.Clamp(Number(Settings, "maxAgents", Slots), 1, Slots);
    public int LabelLength => Math.Clamp(Number(Settings, "labelLength", 10), 1, 40);
    public string Label => Text(Settings, "label") ?? "harness";
    public string Prefix => Text(Settings, "signalPrefix") ?? "overshell";
    public string ControlSignal => Text(Settings, "controlSignal") ?? "overshell-agents";
    public string OnlineContext => Text(Settings, "onlineContext") ?? "overshell-agents-online";
    public string PipeName { get; } = Text(Settings, "pipeName") ?? DefaultPipeName;

    private static string DefaultPipeName
    {
        get
        {
            using var identity = WindowsIdentity.GetCurrent();
            var instance = Environment.GetEnvironmentVariable("SHUBBAK_INSTANCE");
            return $"shubbak-v2-{identity.User!.Value}" + (string.IsNullOrEmpty(instance) ? "" : "-" + instance);
        }
    }

    public string HarnessLabel(string harness) => Text(Settings["harnessLabels"], harness) ?? harness.ToLowerInvariant() switch
    {
        "opencode" => "OC", "copilot" => "GH", "claude" => "CL", "codex" => "CX", _ => "AI",
    };

    public string StateGlyph(string state) => Text(Settings["stateGlyphs"], state) ?? state switch
    {
        "working" => "●", "blocked" => "?", "error" => "!", "done" => "✓",
        "idle" => "○", "exited" => "×", _ => "…",
    };

    public static string? Text(JsonNode? node, string key) =>
        node is JsonObject obj && obj[key] is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;
    public static bool Flag(JsonNode? node, string key, bool fallback = false) =>
        node is JsonObject obj && obj[key] is JsonValue value && value.TryGetValue<bool>(out var flag) ? flag : fallback;
    public static int Number(JsonNode? node, string key, int fallback) =>
        node is JsonObject obj && obj[key] is JsonValue value && value.TryGetValue<int>(out var number) ? number : fallback;
}

public sealed record TajAgent(string Key, string TabId, string Harness, string State, string Label, string Project);
public sealed record TajAgentView(TajAgentOptions Options, IReadOnlyDictionary<string, string> Values,
    IReadOnlyDictionary<int, string> Targets, string? AttentionTarget, string? OverflowTarget);

/// <summary>OverShell's application icon and the tinted harness marks for Taj's bitmap widget.</summary>
public sealed class TajHarnessIcons
{
    private const int Size = 20;
    private uint _colour;
    private string? _openCode;
    private string? _copilot;

    // The 20 px frame of OverShell's Assets/OverShell.ico, top-down premultiplied
    // BGRA. Keep the app's own colours and avoid depending on a versioned install path.
    public static string OverShell { get; } = Payload("overshell",
        "AAAAAAAAAAALCQgwIhsYmC8nI9g1KSbrNSkm6zUpJus1KSbrNSkm6zUpJus1KSbrNSkm6zUpJus1KSbrMCYh2iMcGZsOCwo8AAAAAAAAAAAA" +
        "AAAAGRMRajUrJ/EqIx//JR8b/yMdGf8jHRn/Ix0Z/yMdGf8jHRn/Ix0Z/yMdGf8jHRn/Ix0Z/yIcGP8iHBj/Jh8a/zUpJfUfGBWJAAAAAAsJ" +
        "CDA1KyfxIhwY/yAaF/8gGhf/IBoX/yAaF/8gGhf/IBoX/yAaF/8gGhf/IBoX/yAaF/8jIBj/U3Ip/2SQL/9MZif/Ih0Y/zEoI/QQDQxIIhsY" +
        "mCojH/8gGhf/IBoX/yAaF/8gGhf/IBoX/yAaF/8gGhf/IBoX/yAaF/8gGhf/IRoX/26hMv+M1j3/jNY9/4zWPf9fhy3/IxwZ/yoiHr4vJyPY" +
        "JR8b/yAaF/8gGhf/LiEb/1s4Jf8gGhf/IBoX/yAaF/8gGhf/IBoX/yAaF/8rLhv/jNY9/4zWPf+M1j3/jNY9/4nQPP8hGhf/NCkk6DUpJusj" +
        "HRn/IBoX/yAaF//Ebz7//41M/51aNf8gGhf/IBoX/yAaF/8gGhf/IBoX/ygpGv+M1j3/jNY9/4zWPf+M1j3/h807/yAaGP81KSbrNSkm6yMd" +
        "Gf8gGhf/IBoX/5pZNP//jUz//41M/51aNf8gGhf/IBoX/yAaF/8gGhf/IRoX/2SQL/+M1j3/jNY9/4zWPf9UdSr/IhsY/zUpJus1KSbrIx0Z" +
        "/yAaF/8gGhf/IxwY/7ZoO///jUz//41M/51aNf8gGhf/IBoX/yAaF/8gGhf/IBoX/0VbJP9WeCr/Pk8i/yAaF/8jHRn/NSkm6zUpJusjHRn/" +
        "IBoX/yAaF/8gGhf/IxwY/7ZoO///jUz//41M/51aNf8gGhf/IBoX/yAaF/8gGhf/IBoX/yAaF/8gGhf/IBoX/yMdGf81KSbrNSkm6yMdGf8g" +
        "Ghf/IBoX/yAaF/8gGhf/IxwY/7ZoO///jUz//41M/4lQMP8gGhf/IBoX/yAaF/8gGhf/IBoX/yAaF/8gGhf/Ix0Z/zUpJus1KSbrIx0Z/yAa" +
        "F/8gGhf/IBoX/yAaF/8gGhf/nVo1//+NTP//jUz/mlk0/yAaF/8gGhf/IBoX/yAaF/8gGhf/IBoX/yAaF/8jHRn/NSkm6zUpJusjHRn/IBoX" +
        "/yAaF/8gGhf/IBoX/51aNf//jUz//41M/7ZoO/8jHBj/IBoX/yAaF/8gGhf/IBoX/yAaF/8gGhf/IBoX/yMdGf81KSbrNSkm6yMdGf8gGhf/" +
        "IBoX/yAaF/+dWjX//41M//+NTP+2aDv/IxwY/yAaF/8gGhf/IBoX/yAaF/8gGhf/IBoX/yAaF/8gGhf/Ix0Z/zUpJus1KSbrIx0Z/yAaF/8g" +
        "Ghf/iVAw//+NTP//jUz/tmg7/yMcGP8sIRr/sGQ5/8tzQP/Lc0D/y3NA/8tzQP+5aTv/OCcc/yAaF/8jHRn/NSkm6zUpJusjHRn/IBoX/yAa" +
        "F//Lcj///41M/7ZoO/8jHBj/IBoX/1Q1JP/kf0b/5H9G/+R/Rv/kf0b/5H9G/+R/Rv9tQSn/IBoX/yMdGf81KSbrMScj3iUeG/8gGhf/IBoX" +
        "/zwpHv93Ryz/IxwY/yAaF/8gGhf/IBoX/2c/KP+CTS//gk0v/4JNL/+CTS//cEMq/yMcGP8gGhf/Ix0Z/zUpJuskGxmfKiIe/yAaF/8gGhf/" +
        "IBoX/yAaF/8gGhf/IBoX/yAaF/8gGhf/IBoX/yAaF/8gGhf/IBoX/yAaF/8gGhf/IBoX/yAaF/8mHxz/KyEewg8MC0A0KyXxIRoX/yAaF/8g" +
        "Ghf/IBoX/yAaF/8gGhf/IBoX/yAaF/8gGhf/IBoX/yAaF/8gGhf/IBoX/yAaF/8gGhf/IBsY/zEpJPIWEQ9fAAAAAB8YFYkzKCXwJyAc/yMd" +
        "Gf8jHRn/Ix0Z/yMdGf8jHRn/Ix0Z/yMdGf8jHRn/Ix0Z/yMdGf8jHRn/Ix0Z/yYfHP8xKSTyJh4crAAAAAAAAAAAAAAAABEODEwqIh+/Mygl" +
        "6TUpJus1KSbrNSkm6zUpJus1KSbrNSkm6zUpJus1KSbrNSkm6zUpJus1KSbrKyEewhYRD18AAAAAAAAAAA==");

    public string? For(string harness, string colour)
    {
        if (colour.Length != 7 || colour[0] != '#' ||
            !uint.TryParse(colour.AsSpan(1), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out var rgb)) rgb = 0xcdd6f4;
        if (_colour != rgb)
        {
            _colour = rgb;
            _openCode = _copilot = null;
        }
        if (harness.Equals("opencode", StringComparison.OrdinalIgnoreCase)) return _openCode ??= Encode("opencode", rgb, OpenCodeAlpha);
        if (harness.Equals("copilot", StringComparison.OrdinalIgnoreCase)) return _copilot ??= Encode("copilot", rgb, CopilotAlpha);
        return null;
    }

    private static readonly byte[] OpenCodeAlpha = MakeOpenCodeAlpha();
    private static byte[] MakeOpenCodeAlpha()
    {
        // A 4x5 frame, a transparent slot above a 2x2 block at 40% opacity.
        const int unit = 4, left = 2;
        var mask = new byte[Size * Size];
        for (var y = 0; y < Size; y++)
        for (var x = left; x < left + 4 * unit; x++)
        {
            var column = (x - left) / unit;
            var row = y / unit;
            mask[y * Size + x] = (byte)(column is 0 or 3 || row is 0 or 4 ? 255 : row >= 2 ? 102 : 0);
        }
        return mask;
    }

    // Primer's copilot-16.svg, the same goggled face as OverShell's tabs (see Octicons-LICENSE.txt).
    // Coverage of the 16x16 viewBox at 20x20, sampled 8x8 per pixel with nonzero fill.
    // Keeping just the alpha lets iconColour work without a runtime SVG renderer.
    private static readonly byte[] CopilotAlpha = Convert.FromHexString(
        "0000000000000000000000000000000000000000" +
        "00000000488BB79F7C08087C9FB7874800000000" +
        "000010B7FFFFFFFFFFE3E3FFFFFFFFFFB7100000" +
        "00008FFFCF603440B3FFFFAF403460CFFF8F0000" +
        "0000F7F31000000044FFFF4400000010F3F70000" +
        "0018FFCF0000000048FFFF4800000000CFFF1800" +
        "0010FFCF000000009FFFFF9F00000000CFFF1000" +
        "0000EBF728000038F7FFFFF738000028F7E70000" +
        "0000EBFFFFE3EBFFFF8B8BFFFFEBE3FFFFEB0000" +
        "0083FFEFCFF7F7CF58000058CFF7F7CFEFFF8000" +
        "7CFFFFBF000000000000000000000000BFFFFF78" +
        "E7FFFFBF0000008B4C00004C8B000000BFFFFFE7" +
        "FFFFFFBF000020FFBF0000BFFF200000BFFFFFFF" +
        "FFFFFFBF000020FFBF0000BFFF200000BFFFFFFF" +
        "BBFFFFBF000008E38B00008BE3080000BFFFFFB3" +
        "18CBFFF3741000000000000000001074F3FFC318" +
        "000487FBFFF7AB683C20204068AFF7FFFB8F0400" +
        "000000208BEFFFFFFFFFFFFFFFFFEF8B1C000000" +
        "00000000000C4C7093B7B79370480C0000000000" +
        "0000000000000000000000000000000000000000");

    private static string Encode(string source, uint rgb, ReadOnlySpan<byte> mask)
    {
        // The wire takes premultiplied BGRA, not a PNG or straight-alpha RGBA.
        var pixels = new byte[mask.Length * 4];
        for (var i = 0; i < mask.Length; i++)
        {
            var alpha = mask[i];
            var offset = i * 4;
            pixels[offset] = (byte)(((rgb & 255) * alpha + 127) / 255);
            pixels[offset + 1] = (byte)((((rgb >> 8) & 255) * alpha + 127) / 255);
            pixels[offset + 2] = (byte)((((rgb >> 16) & 255) * alpha + 127) / 255);
            pixels[offset + 3] = alpha;
        }
        return Payload(source, Convert.ToBase64String(pixels));
    }

    private static string Payload(string source, string pixels) =>
        new JsonObject
        {
            ["handle"] = 0, ["width"] = Size, ["height"] = Size,
            ["pixels"] = pixels, ["source"] = source,
        }.ToJsonString();
}

/// <summary>Session identity and visibility belong here, in the dotfiles, rather than in either application.</summary>
public sealed class TajAgentModel
{
    private readonly Dictionary<string, int> _numbers = new(StringComparer.Ordinal);
    private readonly string?[] _slots = new string?[TajAgentOptions.Slots];
    private readonly TajHarnessIcons _icons = new();

    public TajAgentView Render(JsonObject snapshot)
    {
        var options = new TajAgentOptions(snapshot["settings"] as JsonObject ?? new());
        var agents = (snapshot["tabs"] as JsonArray ?? []).OfType<JsonObject>()
            .Where(tab => TajAgentOptions.Flag(tab, "isAgent"))
            .Select(tab => ReadAgent(tab, options))
            .GroupBy(agent => agent.Key, StringComparer.Ordinal)
            .Select(group => group.OrderBy(agent => Priority(agent.State)).First()).ToArray();
        var liveKeys = agents.Select(agent => agent.Key).ToHashSet(StringComparer.Ordinal);
        foreach (var key in _numbers.Keys.Where(key => !liveKeys.Contains(key)).ToArray()) _numbers.Remove(key);
        foreach (var agent in agents)
        {
            if (_numbers.ContainsKey(agent.Key)) continue;
            var number = 1;
            while (_numbers.ContainsValue(number)) number++;
            _numbers[agent.Key] = number;
        }

        var visible = agents.Where(agent => agent.State switch
        {
            "idle" => options.ShowIdle,
            "exited" => options.ShowExited,
            "unknown" => options.ShowUnknown,
            _ => true,
        }).OrderBy(agent => Priority(agent.State)).ThenBy(agent => _numbers[agent.Key]).ToArray();
        var selected = visible.Take(options.MaxAgents).ToDictionary(agent => agent.Key, StringComparer.Ordinal);
        // Retain a session's slot across state changes. A newly blocked session can take
        // an overflow slot, but existing visible sessions do not shuffle on every update.
        for (var i = 0; i < _slots.Length; i++)
            if (_slots[i] is { } key && (!selected.ContainsKey(key) || i >= options.MaxAgents)) _slots[i] = null;
        foreach (var agent in selected.Values)
        {
            if (_slots.Contains(agent.Key)) continue;
            _slots[Array.IndexOf(_slots, null)] = agent.Key;
        }

        var showCount = options.ShowCount && visible.Length > 0;
        var values = new Dictionary<string, string>(StringComparer.Ordinal)
        {
            [options.Prefix + ".count"] = showCount ? $"AI {visible.Length}" : "",
            [options.Prefix + ".count.icon"] = showCount ? TajHarnessIcons.OverShell : "",
            [options.Prefix + ".overflow"] = visible.Length > selected.Count ? $"+{visible.Length - selected.Count}" : "",
        };
        var targets = new Dictionary<int, string>();
        for (var i = 0; i < _slots.Length; i++)
        {
            var source = $"{options.Prefix}.agent.{i + 1}";
            if (_slots[i] is not { } key)
            {
                values[source] = values[source + ".state"] = values[source + ".icon"] = "";
                values[source + ".title"] = values[source + ".summary"] = "";
                continue;
            }
            var agent = selected[key];
            var icon = options.ShowHarnessIcons ? _icons.For(agent.Harness, options.IconColour) : null;
            var name = options.Label switch { "project" => agent.Project, "session" => agent.Label, _ => "" };
            name = string.Concat(name.EnumerateRunes().Take(options.LabelLength).Select(rune => rune.ToString()));
            // Mark, number and status run together ("OC1●"); a name follows after one
            // space. Without a number the name can stand in for it, and a mark that
            // ends in a space (a glyph spaced from its number) is not doubled.
            var number = options.ShowNumbers ? _numbers[key].ToString(CultureInfo.InvariantCulture) : "";
            var mark = $"{(icon is null ? options.HarnessLabel(agent.Harness) : "")}{number}{options.StateGlyph(agent.State)}".Trim();
            values[source] = mark.Length == 0 ? name : name.Length == 0 ? mark : mark + " " + name;
            values[source + ".state"] = agent.State;
            values[source + ".icon"] = icon ?? "";
            (values[source + ".title"], values[source + ".summary"]) = Tooltip(agent, _numbers[key]);
            targets[i + 1] = agent.TabId;
        }
        return new(options, values, targets, visible.FirstOrDefault()?.TabId, visible.Skip(selected.Count).FirstOrDefault()?.TabId);
    }

    // The bar may show only a shortened project name. Keep the full session title
    // for hover, and let KDL join the lines: newlines separate commands on the pipe.
    private static (string Title, string Summary) Tooltip(TajAgent agent, int number)
    {
        var project = agent.Project.Trim();
        var title = agent.Label.Trim();
        if (title.Length == 0) title = project.Length > 0 ? project : $"Session {number}";
        var harness = agent.Harness.ToLowerInvariant() switch
        {
            "opencode" => "OpenCode", "copilot" => "GitHub Copilot", "claude" => "Claude Code",
            "codex" => "Codex", "generic" or "" => "AI", _ => agent.Harness,
        };
        var status = agent.State switch
        {
            "working" => "Working", "blocked" => "Waiting for you", "done" => "Unread result",
            "error" => "Error", "idle" => "Idle", "exited" => "Exited", _ => "Status unknown",
        };
        var summary = $"{harness} · {status}";
        if (project.Length > 0 && !project.Equals(title, StringComparison.OrdinalIgnoreCase))
            summary = $"{project} · {summary}";
        return (title, summary);
    }

    private static TajAgent ReadAgent(JsonObject tab, TajAgentOptions options)
    {
        var id = TajAgentOptions.Text(tab, "id") ?? throw new JsonException("A tab has no id");
        var harness = TajAgentOptions.Text(tab, "harness") ?? "generic";
        var session = TajAgentOptions.Text(tab, "sessionId");
        var key = harness + "\0" + (options.DeduplicateSessions && !string.IsNullOrEmpty(session) ? "session:" + session : "tab:" + id);
        var state = (TajAgentOptions.Text(tab, "state") ?? "unknown").ToLowerInvariant();
        if (!TajAgentOptions.Flag(tab, "isRunning", true) || state == "exited") state = "exited";
        else if (tab["request"] is JsonObject || state == "blocked") state = "blocked";
        else if (state is "idle" or "done")
            state = TajAgentOptions.Flag(tab, "unread") || TajAgentOptions.Flag(tab, "needsAttention") ? "done" : "idle";
        if (state is not ("working" or "blocked" or "error" or "done" or "idle" or "exited")) state = "unknown";
        var title = TajAgentOptions.Text(tab, "sessionTitle");
        if (string.IsNullOrWhiteSpace(title)) title = TajAgentOptions.Text(tab, "label") ?? "";
        return new(key, id, harness, state, title, TajAgentOptions.Text(tab, "project") ?? "");
    }

    private static int Priority(string state) => state switch
    {
        "blocked" => 0, "error" => 1, "done" => 2, "working" => 3, "unknown" => 4, "idle" => 5, _ => 6,
    };
}

/// <summary>One stdin feed and one persistent named pipe; nothing polls while connected.</summary>
public sealed class TajAgentBridge(TextReader input, TextWriter output, TextWriter log)
{
    private readonly Channel<bool> _wake = Channel.CreateBounded<bool>(new BoundedChannelOptions(1) { FullMode = BoundedChannelFullMode.DropOldest });
    private readonly Channel<string> _clicks = Channel.CreateBounded<string>(new BoundedChannelOptions(16) { FullMode = BoundedChannelFullMode.DropOldest });
    private readonly TajAgentModel _model = new();
    private volatile JsonObject? _snapshot;
    private volatile TajAgentView? _published;
    private int _force;

    public async Task RunAsync(CancellationToken cancellation = default)
    {
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        // Console.In is a synchronized TextReader: even ReadLineAsync may block its
        // caller. Keep that wait off the publisher's loop.
        var reading = Task.Run(() => ReadInputAsync(stop.Token));
        var publishing = PublishLoopAsync(stop.Token);
        try
        {
            var completed = await Task.WhenAny(reading, publishing);
            await completed;
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested) { }
        finally
        {
            stop.Cancel();
            try { await publishing; }
            catch (OperationCanceledException) { }
        }
    }

    private async Task ReadInputAsync(CancellationToken cancellation)
    {
        while (await input.ReadLineAsync(cancellation) is { } line)
        {
            if (string.IsNullOrWhiteSpace(line)) continue;
            try
            {
                if (JsonNode.Parse(line) is not JsonObject message) continue;
                var type = TajAgentOptions.Text(message, "type");
                if (type == "shutdown") return;
                if (type != "snapshot" || TajAgentOptions.Number(message, "protocol", 0) != 1) continue;
                _snapshot = message;
                _wake.Writer.TryWrite(true);
            }
            catch (JsonException exception) { await log.WriteLineAsync($"Invalid host snapshot: {exception.Message}"); }
        }
    }

    private async Task PublishLoopAsync(CancellationToken cancellation)
    {
        var retry = 1000;
        while (!cancellation.IsCancellationRequested)
        {
            if (_snapshot is null)
            {
                await _wake.Reader.ReadAsync(cancellation);
                continue;
            }
            var view = _model.Render(_snapshot);
            await using var connection = new TajPipe(view.Options.PipeName, OnEvent);
            var sent = new Dictionary<string, string>(StringComparer.Ordinal);
            try
            {
                await connection.ConnectAsync(cancellation);
                await connection.SendAsync("subscribe", "signal,config.reloaded,wm.resync", cancellation);
                Interlocked.Exchange(ref _force, 1);
                _wake.Writer.TryWrite(true);
                while (!cancellation.IsCancellationRequested)
                {
                    // Await either changes or a lost pipe. There is no refresh timer.
                    using var wait = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
                    var changed = _wake.Reader.WaitToReadAsync(wait.Token).AsTask();
                    var completed = await Task.WhenAny(changed, connection.Completion);
                    wait.Cancel();
                    if (completed == connection.Completion) { await connection.Completion; throw new IOException("Shubbak disconnected"); }
                    cancellation.ThrowIfCancellationRequested();
                    while (_wake.Reader.TryRead(out _)) { }
                    // Clicks capture the last published target, not a later session in
                    // a slot that has since been reused.
                    while (_clicks.Reader.TryRead(out var tab))
                    {
                        await output.WriteLineAsync(new JsonObject
                        {
                            ["type"] = "command", ["command"] = "tab.activate",
                            ["arguments"] = new JsonObject { ["target"] = new JsonObject { ["id"] = tab } },
                        }.ToJsonString());
                        await output.FlushAsync(cancellation);
                    }
                    var next = _model.Render(_snapshot!);
                    if (next.Options.PipeName != view.Options.PipeName || next.Options.Prefix != view.Options.Prefix ||
                        next.Options.OnlineContext != view.Options.OnlineContext) break;
                    view = next;
                    var force = Interlocked.Exchange(ref _force, 0) != 0;
                    foreach (var (name, value) in view.Values)
                    {
                        if (!force && sent.GetValueOrDefault(name) == value) continue;
                        await connection.SignalAsync(name, value, cancellation);
                        sent[name] = value;
                    }
                    // The profile is visible only while this pipe owns the lease. A
                    // killed publisher or OverShell crash therefore hides stale signals.
                    if (force) await connection.SendAsync("command", $"context --set {TajPipe.Quote(view.Options.OnlineContext)} --lease", cancellation);
                    _published = view;
                    retry = 1000;
                }
            }
            catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
            catch (Exception exception) when (exception is IOException or TimeoutException or InvalidOperationException or UnauthorizedAccessException or JsonException)
            {
                await log.WriteLineAsync($"Taj IPC: {exception.Message}; retry in {retry / 1000}s");
            }
            finally
            {
                _published = null;
                using var cleanup = new CancellationTokenSource(700);
                try
                {
                    if (connection.Connected)
                    {
                        foreach (var name in sent.Keys) await connection.SignalAsync(name, "", cleanup.Token);
                    }
                }
                catch (Exception exception) when (exception is IOException or OperationCanceledException or TimeoutException or InvalidOperationException) { }
                // Disposing closes the connection and releases its context even if
                // the server could not acknowledge the final clears.
            }
            if (cancellation.IsCancellationRequested) return;
            await connection.DisposeAsync();
            await Task.Delay(retry, cancellation);
            retry = Math.Min(30_000, retry * 2);
        }
    }

    private void OnEvent(string topic, JsonObject? data)
    {
        if (topic == "wm.resync" || topic == "config.reloaded" && TajAgentOptions.Flag(data, "accepted", true) ||
            topic == "signal" && TajAgentOptions.Text(data, "name") == "announce")
        {
            Interlocked.Exchange(ref _force, 1);
            _wake.Writer.TryWrite(true);
            return;
        }
        var view = _published;
        if (topic != "signal" || view is null || TajAgentOptions.Text(data, "name") != view.Options.ControlSignal || data?["arguments"] is not JsonArray arguments) return;
        var action = arguments.FirstOrDefault()?.GetValue<string>();
        string? target = null;
        if (action == "focus" && arguments.Count > 1 && int.TryParse(arguments[1]?.GetValue<string>(), CultureInfo.InvariantCulture, out var slot))
            target = view.Targets.GetValueOrDefault(slot);
        else if (action == "attention") target = view.AttentionTarget;
        else if (action == "overflow") target = view.OverflowTarget;
        if (target is not null)
        {
            _clicks.Writer.TryWrite(target);
            _wake.Writer.TryWrite(true);
        }
    }
}

/// <summary>The documented Shubbak v2 wire format, with one reader for replies and events.</summary>
public sealed class TajPipe(string name, Action<string, JsonObject?> onEvent) : IAsyncDisposable
{
    private readonly NamedPipeClientStream _pipe = new(".", name, PipeDirection.InOut, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
    private readonly CancellationTokenSource _stop = new();
    private StreamReader? _reader;
    private StreamWriter? _writer;
    private volatile Pending? _pending;
    private int _id;
    private bool _disposed;
    private bool _broken;
    private sealed record Pending(int Id, TaskCompletionSource<JsonObject> Reply);
    public Task Completion { get; private set; } = Task.CompletedTask;
    public bool Connected => !_broken && _pipe.IsConnected && !Completion.IsCompleted;

    public async Task ConnectAsync(CancellationToken cancellation)
    {
        await _pipe.ConnectAsync(500, cancellation);
        _reader = new StreamReader(_pipe, Encoding.UTF8, leaveOpen: true);
        _writer = new StreamWriter(_pipe, new UTF8Encoding(false), leaveOpen: true) { NewLine = "\n" };
        Completion = ReadAsync(_stop.Token);
    }

    // Called serially by the publisher. Reading always continues while a reply is awaited.
    public async Task SendAsync(string method, string payload, CancellationToken cancellation)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        timeout.CancelAfter(TimeSpan.FromSeconds(10));
        var pending = new Pending(++_id, new(TaskCreationOptions.RunContinuationsAsynchronously));
        _pending = pending;
        try
        {
            if (Completion.IsCompleted) { await Completion; throw new IOException("Pipe is closed"); }
            var request = new JsonObject { ["method"] = method, ["payload"] = payload, ["id"] = pending.Id }.ToJsonString();
            _broken = true;
            await _writer!.WriteLineAsync(request.AsMemory(), timeout.Token);
            await _writer.FlushAsync(timeout.Token);
            var response = await pending.Reply.Task.WaitAsync(timeout.Token);
            _broken = false;
            if (!TajAgentOptions.Flag(response, "ok")) throw new InvalidOperationException(TajAgentOptions.Text(response, "error") ?? "Request refused");
        }
        catch (OperationCanceledException) when (!cancellation.IsCancellationRequested)
        {
            throw new TimeoutException($"Shubbak did not answer {method} within 10 seconds");
        }
        finally
        {
            _pending = null;
            pending.Reply.TrySetCanceled();
            _ = pending.Reply.Task.Exception;
        }
    }

    public Task SignalAsync(string name, string value, CancellationToken cancellation) =>
        SendAsync("command", $"signal {Quote(name)}" + (value.Length == 0 ? "" : " " + Quote(value)), cancellation);

    // The command parser honours either quote kind, with no backslash escapes.
    // Single quotes carry icon JSON verbatim. Text with both quote kinds uses a
    // typographic double quote, since the command language cannot represent both.
    public static string Quote(string text)
    {
        text = text.Replace('\r', ' ').Replace('\n', ' ');
        if (!text.Contains('"')) return "\"" + text + "\"";
        if (!text.Contains('\'')) return "'" + text + "'";
        return "\"" + text.Replace('"', '”') + "\"";
    }

    private async Task ReadAsync(CancellationToken cancellation)
    {
        try
        {
            while (await _reader!.ReadLineAsync(cancellation) is { } line)
            {
                if (JsonNode.Parse(line) is not JsonObject message) continue;
                if (TajAgentOptions.Text(message, "topic") is { } topic)
                {
                    var data = TajAgentOptions.Text(message, "data");
                    onEvent(topic, data is null ? null : JsonNode.Parse(data) as JsonObject);
                }
                else if (_pending is { } pending && TajAgentOptions.Number(message, "id", -1) == pending.Id)
                    pending.Reply.TrySetResult(message);
            }
        }
        finally { _pending?.Reply.TrySetException(new IOException("Shubbak closed the pipe")); }
    }

    public async ValueTask DisposeAsync()
    {
        if (_disposed) return;
        _disposed = true;
        _stop.Cancel();
        _pipe.Dispose();
        try { await Completion; }
        catch (Exception exception) when (exception is IOException or OperationCanceledException or ObjectDisposedException or JsonException or InvalidOperationException) { }
        _reader?.Dispose();
        try { _writer?.Dispose(); }
        catch (Exception exception) when (exception is IOException or ObjectDisposedException) { }
        _stop.Dispose();
    }
}

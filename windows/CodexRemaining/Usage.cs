using System.Diagnostics;
using System.Text.Json;

namespace CodexRemaining;

internal sealed record UsageWindow(int RemainingPercent, DateTimeOffset? ResetsAt);
internal sealed record UsageSnapshot(UsageWindow? FiveHour, UsageWindow? Weekly);

internal static class Usage
{
    internal static UsageSnapshot Parse(string json)
    {
        using var document = JsonDocument.Parse(json);
        var envelope = document.RootElement;
        if (Get(envelope, "error") is { ValueKind: JsonValueKind.Object } error)
            throw new InvalidDataException("Codex app-server error: " + (Text(Get(error, "message")) ?? "unknown error"));
        if (Get(envelope, "result") is not { ValueKind: JsonValueKind.Object } result)
            throw new InvalidDataException("Unsupported Codex rate-limit response");

        JsonElement? bucket = null;
        if (Get(result, "rateLimitsByLimitId") is { ValueKind: JsonValueKind.Object } byId)
        {
            bucket = Get(byId, "codex");
            if (bucket is not { ValueKind: JsonValueKind.Object })
                foreach (var candidate in byId.EnumerateObject())
                    if (Text(Get(candidate.Value, "limitId")) == "codex")
                    {
                        bucket = candidate.Value;
                        break;
                    }
        }
        if (bucket is not { ValueKind: JsonValueKind.Object })
            bucket = Get(result, "rateLimits");
        if (bucket is not { ValueKind: JsonValueKind.Object })
            throw new InvalidDataException("Unsupported Codex rate-limit response");

        UsageWindow? fiveHour = null, weekly = null;
        foreach (var field in new[] { "primary", "secondary" })
        {
            if (Get(bucket.Value, field) is not { ValueKind: JsonValueKind.Object } window)
                continue;
            var duration = Number(Get(window, "windowDurationMins"));
            var used = Number(Get(window, "usedPercent"));
            if (duration is null || used is null || !double.IsFinite(used.Value) ||
                duration != 300 && duration != 10080)
                continue;
            DateTimeOffset? resetsAt = null;
            var reset = Number(Get(window, "resetsAt"));
            if (reset is double seconds && double.IsFinite(seconds))
                try { resetsAt = DateTimeOffset.FromUnixTimeMilliseconds(checked((long)(seconds * 1000))); }
                catch (Exception e) when (e is OverflowException or ArgumentOutOfRangeException) { }

            var remaining = (int)Math.Round(Math.Clamp(100 - used.Value, 0, 100), MidpointRounding.AwayFromZero);
            var quota = new UsageWindow(remaining, resetsAt);
            if (duration == 300) fiveHour = quota;
            else weekly = quota;
        }
        return new UsageSnapshot(fiveHour, weekly);
    }

    private static JsonElement? Get(JsonElement? value, string name) =>
        value is { ValueKind: JsonValueKind.Object } obj && obj.TryGetProperty(name, out var found) ? found : null;
    private static string? Text(JsonElement? value) =>
        value is { ValueKind: JsonValueKind.String } text ? text.GetString() : null;
    private static double? Number(JsonElement? value) =>
        value is { ValueKind: JsonValueKind.Number } number && number.TryGetDouble(out var n) ? n : null;

    internal static string Percent(UsageWindow? window) => window is null ? "--" : $"{window.RemainingPercent}%";
    internal static string Bar(UsageWindow? window)
    {
        if (window is null) return "--";
        int filled = (int)Math.Round(window.RemainingPercent / 5.0, MidpointRounding.AwayFromZero);
        return new string('█', filled) + new string('░', 20 - filled) + $" {window.RemainingPercent}%";
    }

    internal static string Countdown(DateTimeOffset? reset, DateTimeOffset? now = null)
    {
        if (reset is null) return "reset unavailable";
        var seconds = Math.Max(0, (long)(reset.Value - (now ?? DateTimeOffset.Now)).TotalSeconds);
        var hours = seconds / 3600;
        var minutes = (seconds % 3600) / 60;
        return hours >= 24 ? $"resets in {hours / 24}d {hours % 24}h" : $"resets in {hours}h {minutes:00}m";
    }
}

internal static class CodexClient
{
    internal static async Task<UsageSnapshot> FetchAsync(CancellationToken cancellationToken = default)
    {
        var codex = FindCodex() ?? throw new FileNotFoundException("Codex CLI not found (install Codex CLI or set CODEX_BIN)");
        using var process = new Process();
        var start = process.StartInfo;
        start.UseShellExecute = false;
        start.CreateNoWindow = true;
        start.RedirectStandardInput = true;
        start.RedirectStandardOutput = true;
        start.RedirectStandardError = true;
        if (codex.EndsWith(".cmd", StringComparison.OrdinalIgnoreCase) ||
            codex.EndsWith(".bat", StringComparison.OrdinalIgnoreCase))
        {
            start.FileName = Environment.GetEnvironmentVariable("ComSpec") ?? "cmd.exe";
            // npm installs a codex.cmd batch shim on Windows, which needs cmd.exe.
            start.Arguments = $"/d /s /c \"\"{codex}\" app-server --stdio\"";
        }
        else
        {
            start.FileName = codex;
            start.ArgumentList.Add("app-server");
            start.ArgumentList.Add("--stdio");
        }

        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        deadline.CancelAfter(TimeSpan.FromSeconds(8));
        try
        {
            if (!process.Start()) throw new IOException("Could not start Codex app-server");
            process.ErrorDataReceived += (_, _) => { }; // Drain but never log diagnostics or credentials.
            process.BeginErrorReadLine();
            var initialize = JsonSerializer.Serialize(new
            {
                jsonrpc = "2.0", id = 1, method = "initialize",
                @params = new { clientInfo = new { name = "codex-remaining", version = typeof(CodexClient).Assembly.GetName().Version?.ToString(3) ?? "unknown" } }
            });
            await process.StandardInput.WriteLineAsync(initialize.AsMemory(), deadline.Token);
            await process.StandardInput.WriteLineAsync(
                "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"account/rateLimits/read\",\"params\":null}".AsMemory(), deadline.Token);
            await process.StandardInput.FlushAsync(deadline.Token);

            while (true)
            {
                var line = await process.StandardOutput.ReadLineAsync(deadline.Token);
                if (line is null) throw new IOException("Codex app-server returned no usage response");
                using var reply = JsonDocument.Parse(line);
                var root = reply.RootElement;
                if (root.ValueKind == JsonValueKind.Object &&
                    root.TryGetProperty("id", out var id) && id.ValueKind == JsonValueKind.Number &&
                    id.TryGetInt32(out var responseId) && responseId == 2)
                    return Usage.Parse(line);
            }
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            throw new TimeoutException("Codex usage query timed out");
        }
        finally
        {
            // Kill the short-lived app-server and any cmd.exe child; never keep a daemon.
            try { if (process.StartInfo is not null && !process.HasExited) process.Kill(entireProcessTree: true); }
            catch (InvalidOperationException) { }
            catch (System.ComponentModel.Win32Exception) { }
        }
    }

    private static string? FindCodex()
    {
        var overridePath = Environment.GetEnvironmentVariable("CODEX_BIN");
        if (!string.IsNullOrWhiteSpace(overridePath) && File.Exists(overridePath)) return overridePath;
        var folders = (Environment.GetEnvironmentVariable("PATH") ?? "")
            .Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries).ToList();
        var appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        if (!string.IsNullOrWhiteSpace(appData)) folders.Add(Path.Combine(appData, "npm"));
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (!string.IsNullOrWhiteSpace(home))
        {
            folders.Add(Path.Combine(home, ".local", "bin"));
            folders.Add(Path.Combine(home, "bin"));
        }
        foreach (var dir in folders.Distinct(StringComparer.OrdinalIgnoreCase))
            foreach (var name in new[] { "codex.exe", "codex.cmd", "codex.bat" })
            {
                var path = Path.Combine(dir.Trim('"'), name);
                if (File.Exists(path)) return path;
            }
        return null;
    }
}

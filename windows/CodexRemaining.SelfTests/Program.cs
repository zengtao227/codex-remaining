using CodexRemaining;
static void Check(bool cond, string msg) { if (!cond) throw new Exception("FAIL: " + msg); }
var a = Usage.Parse("""
{"result":{"rateLimits":{"primary":{"usedPercent":99,"windowDurationMins":300}},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":2000},"secondary":{"usedPercent":40,"windowDurationMins":10080}}}}}
""");
Check(a.FiveHour?.RemainingPercent == 75 && a.Weekly?.RemainingPercent == 60, "preferred bucket");
Check(a.FiveHour?.ResetsAt?.ToUnixTimeSeconds() == 2000, "reset date");
var b = Usage.Parse("""
{"result":{"rateLimits":{"primary":{"usedPercent":-5,"windowDurationMins":300},"secondary":{"usedPercent":105,"windowDurationMins":10080}}}}
""");
Check(b.FiveHour?.RemainingPercent == 100 && b.Weekly?.RemainingPercent == 0, "fallback clamp");
var c = Usage.Parse("""
{"result":{"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":10,"windowDurationMins":60}}}}}
""");
Check(c.FiveHour is null && c.Weekly is null && Usage.Percent(null) == "--", "unknown duration");
Check(Usage.Bar(new UsageWindow(50, null)) == "██████████░░░░░░░░░░ 50%", "bar");
Check(Usage.Countdown(null) == "reset unavailable", "reset null");
Check(Usage.Countdown(DateTimeOffset.FromUnixTimeSeconds(3600), DateTimeOffset.FromUnixTimeSeconds(0)) == "resets in 1h 00m", "countdown");
var d = Usage.Parse("""
{"result":{"rateLimitsByLimitId":{"alias":{"limitId":"codex","primary":{"usedPercent":20,"windowDurationMins":10080},"secondary":{"usedPercent":30,"windowDurationMins":300}}}}}
""");
Check(d.FiveHour?.RemainingPercent == 70 && d.Weekly?.RemainingPercent == 80, "duration reverse");
try { Usage.Parse("""{"error":{"message":"not logged in"}}"""); throw new Exception("Expected RPC exception"); } catch (InvalidDataException) { }
try { Usage.Parse("""{"result":{}}"""); throw new Exception("Expected unsupported"); } catch (InvalidDataException) { }
Console.WriteLine("PASS: Codex Remaining Windows self-tests");

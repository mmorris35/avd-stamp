using System.Text;
using System.Text.Json;

namespace Stamp;

/// <summary>Where things are. The program's own folder is only read (R5b); everything it writes is under DataDir.</summary>
internal static class AppPaths
{
    public static readonly string ExeDir = AppContext.BaseDirectory;
    public static readonly string StampDir = Path.Combine(ExeDir, "stamp");
    public static readonly string Pwsh = Path.Combine(ExeDir, "pwsh", "pwsh.exe");
    // STAMP_APP_DATA: another folder for the app's own settings, log and WebView2 folder (the tests, a redirected profile).
    public static readonly string DataDir = Environment.GetEnvironmentVariable("STAMP_APP_DATA") is { Length: > 0 } d
        ? Path.GetFullPath(d)
        : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData, Environment.SpecialFolderOption.DoNotVerify), "avd-stamp", "app");
    public static readonly string WebViewRoot = Path.Combine(DataDir, "webview");
    public static readonly string SettingsFile = Path.Combine(DataDir, "settings.json");
    public static readonly string LogFile = Path.Combine(DataDir, "app.log");
}

/// <summary>
/// The app's own log. R4: a line is a time and words from this program's own fixed list; never a line of the server,
/// an address, a path, a name or an exception's message.
/// </summary>
internal static class Log
{
    private static readonly object Gate = new();
    private const long MaxBytes = 1024 * 1024;

    public static void Write(string words)
    {
        try
        {
            lock (Gate)
            {
                Directory.CreateDirectory(AppPaths.DataDir);
                var file = new FileInfo(AppPaths.LogFile);
                if (file.Exists && file.Length > MaxBytes) { file.Delete(); }
                using var stream = new FileStream(AppPaths.LogFile, FileMode.Append, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
                using var writer = new StreamWriter(stream, new UTF8Encoding(false));
                writer.WriteLine($"{DateTime.UtcNow:yyyy-MM-ddTHH:mm:ss.fffZ} {words}");
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    /// <summary>A word of the server (a result, a refusal's name) as far as it is plain: lower-case letters, digits, hyphens.</summary>
    public static string Plain(string? word)
    {
        var s = word ?? "";
        return s.Length is > 0 and <= 64 && s.All(c => c is (>= 'a' and <= 'z') or (>= '0' and <= '9') or '-') ? s : "other";
    }
}

/// <summary>What the app remembers: the values file's path and the window's place. Nothing of a tenant, no state, no key (R5).</summary>
internal sealed class Settings
{
    public string? Values { get; set; }
    public int[]? Bounds { get; set; }
    public bool Maximized { get; set; }

    public static Settings Load()
    {
        try
        {
            if (File.Exists(AppPaths.SettingsFile))
            {
                return JsonSerializer.Deserialize<Settings>(File.ReadAllText(AppPaths.SettingsFile)) ?? new Settings();
            }
        }
        catch (JsonException) { Log.Write("settings unreadable, started without"); }
        catch (IOException) { Log.Write("settings unreadable, started without"); }
        return new Settings();
    }

    public void Save()
    {
        try
        {
            Directory.CreateDirectory(AppPaths.DataDir);
            var temp = AppPaths.SettingsFile + ".new";
            File.WriteAllText(temp, JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true }));
            File.Move(temp, AppPaths.SettingsFile, true);
        }
        catch (IOException) { Log.Write("settings not saved"); }
        catch (UnauthorizedAccessException) { Log.Write("settings not saved"); }
    }
}

/// <summary>R6: every word the app shows comes from data/ui.json of the stamp it ships. No sentence stands in this code.</summary>
internal sealed class Words
{
    private readonly JsonElement root;

    private Words(JsonElement root) { this.root = root; }

    public static Words Load()
    {
        using var doc = JsonDocument.Parse(File.ReadAllText(Path.Combine(AppPaths.StampDir, "data", "ui.json")));
        return new Words(doc.RootElement.Clone());
    }

    private JsonElement? Find(string[] path)
    {
        var e = root;
        foreach (var key in path)
        {
            if (e.ValueKind != JsonValueKind.Object || !e.TryGetProperty(key, out e)) { return null; }
        }
        return e;
    }

    public string Text(params string[] path) => Find(path) is { ValueKind: JsonValueKind.String } e ? e.GetString() ?? "" : "";

    public int Number(int otherwise, params string[] path) => Find(path) is { ValueKind: JsonValueKind.Number } e && e.TryGetInt32(out var n) ? n : otherwise;

    public int[] Numbers(params string[] path) =>
        Find(path) is { ValueKind: JsonValueKind.Array } e ? e.EnumerateArray().Where(x => x.ValueKind == JsonValueKind.Number).Select(x => x.GetInt32()).ToArray() : [];
}

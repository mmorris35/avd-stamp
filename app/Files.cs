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
        catch (UnauthorizedAccessException) when (!Twin.On) { Log.Write("settings unreadable, started without"); }   // S3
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

/// <summary>
/// C4: the version of the stamp this app ships, read where the stamp reads it (lib/Common.ps1 Get-StampVersion): from the
/// file the build wrote into an installed copy, and in a clone, where .git is, from data/version.json. Three numbers, or nothing.
/// </summary>
internal static partial class StampBuild
{
    public const string BuildFile = "build.json";

    [System.Text.RegularExpressions.GeneratedRegex(@"^\d{1,3}\.\d{1,3}\.\d{1,5}$")]
    private static partial System.Text.RegularExpressions.Regex ThreeNumbers();

    public static string Version()
    {
        var git = Path.Combine(AppPaths.StampDir, ".git");
        var built = Directory.Exists(git) || File.Exists(git) ? "" : Read(Path.Combine(AppPaths.StampDir, BuildFile));
        return built.Length > 0 ? built : Read(Path.Combine(AppPaths.StampDir, "data", "version.json"));
    }

    /// <summary>
    /// The window's title. A copy that was laid out for the installer and is not signed says so (C3): the build file is
    /// there and its signed is false or missing. In a clone there is no build file, and nothing is added. The word and
    /// the form are data's (data/ui.json shell.unsigned).
    /// </summary>
    public static string Title(Words words)
    {
        var title = words.Text("title");
        return Unsigned() ? words.Text("shell", "unsigned", "title").Replace("{title}", title).Replace("{word}", words.Text("shell", "unsigned", "word")) : title;
    }

    public static bool Unsigned()
    {
        var git = Path.Combine(AppPaths.StampDir, ".git");
        var file = Path.Combine(AppPaths.StampDir, BuildFile);
        if (Directory.Exists(git) || File.Exists(git) || !File.Exists(file)) { return false; }
        try
        {
            using var doc = JsonDocument.Parse(File.ReadAllText(file));
            return !(doc.RootElement.ValueKind == JsonValueKind.Object && doc.RootElement.TryGetProperty("signed", out var s) && s.ValueKind == JsonValueKind.True);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException) { return true; }
    }

    private static string Read(string file)
    {
        try
        {
            if (!File.Exists(file)) { return ""; }
            using var doc = JsonDocument.Parse(File.ReadAllText(file));
            var text = doc.RootElement.ValueKind == JsonValueKind.Object && doc.RootElement.TryGetProperty("version", out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() ?? "" : "";
            return ThreeNumbers().IsMatch(text) ? text : "";
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException) { return ""; }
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

    /// <summary>The text entries of one object of data, name and value: an environment for a child process.</summary>
    public (string Name, string Value)[] Pairs(params string[] path) =>
        Find(path) is { ValueKind: JsonValueKind.Object } e ? e.EnumerateObject().Where(p => p.Value.ValueKind == JsonValueKind.String).Select(p => (p.Name, p.Value.GetString() ?? "")).ToArray() : [];

    public int[] Numbers(params string[] path) =>
        Find(path) is { ValueKind: JsonValueKind.Array } e ? e.EnumerateArray().Where(x => x.ValueKind == JsonValueKind.Number).Select(x => x.GetInt32()).ToArray() : [];
}

/// <summary>
/// How the plain windows look: the page's own ground, text sizes and colours, from data/ui.json shell.look. Sizes are the
/// page's CSS pixels (96 to the inch), so a font in points follows the display's scaling as the page does.
/// With Windows' high contrast on, the colours are Windows' own and nothing is filled.
/// </summary>
internal sealed class Look
{
    private readonly string family;

    public bool Plain { get; }
    public Color Ground { get; }
    public Color Ink { get; }
    public Color Accent { get; }
    public Color AccentInk { get; }
    public Font TextFont { get; }
    public Font SentenceFont { get; }
    public Font ButtonFont { get; }

    public Look(Words words)
    {
        Plain = SystemInformation.HighContrast;
        family = words.Text("shell", "look", "font");
        Ground = Colour(words.Text("shell", "look", "ground"), SystemColors.Window);
        Ink = Colour(words.Text("shell", "look", "ink"), SystemColors.WindowText);
        Accent = Colour(words.Text("shell", "look", "accent"), SystemColors.Highlight);
        AccentInk = Colour(words.Text("shell", "look", "accent_ink"), SystemColors.HighlightText);
        TextFont = Sized(words.Number(18, "shell", "look", "text_px"));
        SentenceFont = Sized(words.Number(26, "shell", "look", "sentence_px"));
        ButtonFont = Sized(words.Number(18, "shell", "look", "button_px"));
    }

    private Font Sized(int pixels)
    {
        var points = Math.Max(6, pixels) * 72f / 96f;
        try { return new Font(family, points, FontStyle.Regular, GraphicsUnit.Point); }
        catch (ArgumentException) { return new Font(SystemFonts.MessageBoxFont?.FontFamily ?? FontFamily.GenericSansSerif, points, FontStyle.Regular, GraphicsUnit.Point); }
    }

    private static Color Colour(string text, Color otherwise)
    {
        if (text.Length == 7 && text[0] == '#' && int.TryParse(text.AsSpan(1), System.Globalization.NumberStyles.HexNumber, System.Globalization.CultureInfo.InvariantCulture, out var rgb))
        {
            return Color.FromArgb(255, (rgb >> 16) & 255, (rgb >> 8) & 255, rgb & 255);
        }
        return otherwise;
    }

    public void Paint(Control c) { if (!Plain) { c.BackColor = Ground; c.ForeColor = Ink; } }

    /// <summary>The main button is filled with the accent colour, as the page's main button is; the others have its border.</summary>
    public void Dress(Button b, bool main)
    {
        b.Font = ButtonFont;
        if (Plain) { return; }
        b.FlatStyle = FlatStyle.Flat;
        b.UseVisualStyleBackColor = false;
        b.FlatAppearance.BorderColor = Accent;
        b.FlatAppearance.BorderSize = 2;
        b.BackColor = main ? Accent : Ground;
        b.ForeColor = main ? AccentInk : Accent;
    }

    public static string Hex(Color c) => $"{c.R:x2}{c.G:x2}{c.B:x2}";

    /// <summary>A font's size in the page's pixels (96 to the inch).</summary>
    public static string Pixels(Font f) => (f.SizeInPoints * 96f / 72f).ToString("0.#", System.Globalization.CultureInfo.InvariantCulture);

    /// <summary>What the live controls say, for the log and its tests: read back, not repeated from data.</summary>
    public string ReadBack(Control ground, Control sentence, Button main, Button? second) =>
        $"ground={Hex(ground.BackColor)} ink={Hex(sentence.ForeColor)} sentence={Pixels(sentence.Font)} " +
        $"button={Pixels(main.Font)} main={Hex(main.BackColor)}/{Hex(main.ForeColor)} " +
        (second == null ? "" : $"second={Hex(second.BackColor)}/{Hex(second.ForeColor)} ") + $"highcontrast={Plain}";
}

/// <summary>data/folder.json of the stamp this app ships: the running mark's name and the installer's registry value.</summary>
internal static class FolderData
{
    public static JsonElement? Load()
    {
        try
        {
            using var doc = JsonDocument.Parse(File.ReadAllText(Path.Combine(AppPaths.StampDir, "data", "folder.json")));
            return doc.RootElement.Clone();
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException) { return null; }
    }

    public static string Text(JsonElement? root, params string[] path)
    {
        if (root is not { } e) { return ""; }
        foreach (var key in path)
        {
            if (e.ValueKind != JsonValueKind.Object || !e.TryGetProperty(key, out e)) { return ""; }
        }
        return e.ValueKind == JsonValueKind.String ? e.GetString() ?? "" : "";
    }
}

/// <summary>
/// The mark that says to the whole PC that a Stamp runs: the same named mutex, with the same rights, that
/// lib/Common.ps1 Enter-StampRunning makes (data/folder.json running). Nothing waits on it or owns it; that it exists is
/// all. First the one that exists is opened with SYNCHRONIZE and nothing else; only when there is none it is made, with
/// every right for this account and SYNCHRONIZE for everybody else.
/// https://learn.microsoft.com/dotnet/api/system.threading.mutexacl
/// </summary>
internal static class RunningMark
{
    public static string Title() => FolderData.Text(FolderData.Load(), "installer", "product");

    public static Mutex? Enter(out string refused)
    {
        var data = FolderData.Load();
        var name = FolderData.Text(data, "running", "prefix") + FolderData.Text(data, "upgrade_code");
        var tries = data is { } d && d.TryGetProperty("running", out var r) && r.TryGetProperty("tries", out var t) && t.TryGetInt32(out var n) ? n : 1;
        var why = data == null || name.Length == 0 ? nameof(IOException) : "";
        for (var i = 0; i < tries && name.Length > 0; i++)
        {
            try
            {
                if (MutexAcl.TryOpenExisting(name, System.Security.AccessControl.MutexRights.Synchronize, out var found)) { refused = ""; return found; }
            }
            catch (Exception e) when (e is UnauthorizedAccessException or IOException or WaitHandleCannotBeOpenedException) { why = e.GetType().Name; }
            try
            {
                var security = new System.Security.AccessControl.MutexSecurity();
                security.SetAccessRuleProtection(true, false);
                security.AddAccessRule(new System.Security.AccessControl.MutexAccessRule(System.Security.Principal.WindowsIdentity.GetCurrent().User!, System.Security.AccessControl.MutexRights.FullControl, System.Security.AccessControl.AccessControlType.Allow));
                security.AddAccessRule(new System.Security.AccessControl.MutexAccessRule(new System.Security.Principal.SecurityIdentifier(System.Security.Principal.WellKnownSidType.WorldSid, null), System.Security.AccessControl.MutexRights.Synchronize, System.Security.AccessControl.AccessControlType.Allow));
                var made = MutexAcl.Create(false, name, out var isNew, security);
                if (isNew) { refused = ""; return made; }
                made.Dispose();   // another process made it between the two calls; the next round opens that one as everybody does
            }
            catch (Exception e) when (e is UnauthorizedAccessException or IOException or WaitHandleCannotBeOpenedException) { why = e.GetType().Name; }
        }
        refused = FolderData.Text(data, "running", "refused").Replace("{error}", why);
        return null;
    }
}

/// <summary>
/// Is this the copy for the whole PC, and has the person who started it a copy of their own as well? The MSI writes one
/// registry value (data/folder.json installer.registry): under HKLM for the whole PC, under HKCU for one person.
/// </summary>
internal static class OwnCopy
{
    public static bool There()
    {
        try
        {
            var data = FolderData.Load();
            var key = FolderData.Text(data, "installer", "registry", "key");
            var name = FolderData.Text(data, "installer", "registry", "name");
            if (key.Length == 0 || name.Length == 0) { return false; }
            using var machine = Microsoft.Win32.RegistryKey.OpenBaseKey(Microsoft.Win32.RegistryHive.LocalMachine, Microsoft.Win32.RegistryView.Registry64).OpenSubKey(key);
            using var person = Microsoft.Win32.RegistryKey.OpenBaseKey(Microsoft.Win32.RegistryHive.CurrentUser, Microsoft.Win32.RegistryView.Registry64).OpenSubKey(key);
            var whole = machine?.GetValue(name) as string ?? "";
            var own = person?.GetValue(name) as string ?? "";
            static string Plain(string p) => p.TrimEnd('\\', '/');
            return whole.Length > 0 && own.Length > 0 && string.Equals(Plain(whole), Plain(AppPaths.ExeDir), StringComparison.OrdinalIgnoreCase) && !string.Equals(Plain(own), Plain(whole), StringComparison.OrdinalIgnoreCase);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Security.SecurityException) { return false; }
    }
}

using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Stamp;

internal enum LineKind { People, Address, Front, Running, Question, Ended, Refused, Exit }

internal readonly record struct ServerEvent(LineKind Kind, string Text, JsonElement? Json, int Generation);

/// <summary>
/// The server's lines (data/ui.json app, the README's table). The one-time address stands alone on a line; the others are
/// one word from data, then at most one JSON object. Every other line is for people: it is kept for "Show details" and
/// never acted on. A line this list does not know does nothing.
/// </summary>
internal static partial class ServerLines
{
    [GeneratedRegex(@"^http://127\.0\.0\.1:\d+/\?t=\S+$")]
    private static partial Regex Address();

    private static readonly (string Key, LineKind Kind)[] Known =
        [("front", LineKind.Front), ("running", LineKind.Running), ("question", LineKind.Question), ("ended", LineKind.Ended), ("refused", LineKind.Refused)];

    public static ServerEvent Parse(string line, Words words, int generation)
    {
        if (Address().IsMatch(line)) { return new ServerEvent(LineKind.Address, line, null, generation); }
        foreach (var (key, kind) in Known)
        {
            var word = words.Text("app", "lines", key);
            if (word.Length == 0) { continue; }
            if (line == word) { return new ServerEvent(kind, "", null, generation); }
            if (!line.StartsWith(word + " ", StringComparison.Ordinal)) { continue; }
            try
            {
                using var doc = JsonDocument.Parse(line[(word.Length + 1)..]);
                if (doc.RootElement.ValueKind == JsonValueKind.Object) { return new ServerEvent(kind, "", doc.RootElement.Clone(), generation); }
            }
            catch (JsonException) { }
        }
        return new ServerEvent(LineKind.People, line, null, generation);
    }

    public static string Field(JsonElement? json, string name) =>
        json is { ValueKind: JsonValueKind.Object } o && o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() ?? "" : "";
}

/// <summary>
/// R1: the one path. ui.ps1 -App as a hidden child of the shipped PowerShell, with pipes. The app calls no verb itself.
/// The child is in no job object: when the app is gone, the server finishes the run by itself (ui.ps1 -App, standard input ends).
/// </summary>
internal sealed class Server
{
    private readonly Process process;
    private readonly ConcurrentQueue<ServerEvent> events;
    private readonly Action wake;
    private readonly Details details;
    private readonly Words words;
    private readonly int generation;
    private volatile bool ended;

    public int Id { get; }

    private Server(Process process, ConcurrentQueue<ServerEvent> events, Action wake, Details details, Words words, int generation)
    {
        this.process = process; this.events = events; this.wake = wake; this.details = details; this.words = words; this.generation = generation;
        Id = process.Id;
    }

    public static Server Start(IEnumerable<string> arguments, ConcurrentQueue<ServerEvent> events, Action wake, Details details, Words words, int generation)
    {
        var plain = new UTF8Encoding(false);   // no byte order mark in front of the first line we send
        var info = new ProcessStartInfo(AppPaths.Pwsh)
        {
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
            StandardInputEncoding = plain, StandardOutputEncoding = plain, StandardErrorEncoding = plain,
            WorkingDirectory = AppPaths.DataDir,   // never the program's own folder (R5b)
        };
        foreach (var a in new[] { "-NoProfile", "-NonInteractive", "-File", Path.Combine(AppPaths.StampDir, "ui.ps1") }.Concat(arguments)) { info.ArgumentList.Add(a); }
        // C5: what the shipped PowerShell would send to its maker by itself and has a switch for is off (data), for the
        // server and for everything it starts below itself.
        foreach (var (name, value) in words.Pairs("shell", "server_environment", "values")) { info.Environment[name] = value; }
        Directory.CreateDirectory(AppPaths.DataDir);
        var process = Process.Start(info) ?? throw new InvalidOperationException();
        var server = new Server(process, events, wake, details, words, generation);
        var reader = new Thread(server.ReadOutput) { IsBackground = true };
        reader.Start();
        new Thread(server.ReadErrors) { IsBackground = true }.Start();
        new Thread(() => server.WatchEnd(reader)) { IsBackground = true }.Start();
        return server;
    }

    private void ReadOutput()
    {
        try
        {
            while (process.StandardOutput.ReadLine() is { } line)
            {
                if (ended) { return; }   // a line that comes after the server's end is nobody's
                var e = ServerLines.Parse(line, words, generation);
                if (e.Kind == LineKind.People) { details.Add(line); }
                events.Enqueue(e);
                wake();
            }
        }
        catch (IOException) { }
    }

    /// <summary>
    /// O3: the end of the PROCESS says that the server has ended, never the end of its output. A program started below the
    /// server can inherit the pipe and outlive it, and then the pipe's end would not come. After the end the reader gets a
    /// short time (data) to hand over the last lines; then the one Exit follows.
    /// </summary>
    private void WatchEnd(Thread reader)
    {
        try { while (!process.WaitForExit(1000)) { } } catch (InvalidOperationException) { }
        if (!Twin.On) { reader.Join(Math.Max(0, words.Number(2, "shell", "last_lines_seconds")) * 1000); } else { reader.Join(); }
        ended = true;
        events.Enqueue(new ServerEvent(LineKind.Exit, "", null, generation));
        wake();
    }

    private void ReadErrors()
    {
        try { while (process.StandardError.ReadLine() is { } line) { details.Add(line); } }
        catch (IOException) { }
    }

    /// <summary>Whether the server's process has ended, asked of the process itself (its Exit line may still be on the way).</summary>
    public bool HasEnded
    {
        get { try { return process.HasExited; } catch (InvalidOperationException) { return true; } }
    }

    /// <summary>One line to the server: an empty one (a new address) or data's word for close. A server that is gone is no error.</summary>
    public void Send(string line)
    {
        try { process.StandardInput.Write(line + "\n"); process.StandardInput.Flush(); }
        catch (IOException) { }
        catch (InvalidOperationException) { }
    }
}

/// <summary>
/// A PC that runs signed scripts only (group policy AllSigned): the stamp's scripts are not signed yet, so PowerShell
/// refuses ui.ps1 and the server never starts. Asked of the shipped PowerShell itself, once, after a server has ended
/// without an address: a command is no script, so it runs under every policy. The policy's name is data's.
/// https://learn.microsoft.com/powershell/module/microsoft.powershell.core/about/about_execution_policies
/// </summary>
internal static class ScriptPolicy
{
    public static bool SignedOnly(Words words)
    {
        var name = words.Text("shell", "signed_only", "policy");
        if (name.Length == 0) { return false; }
        try
        {
            var info = new ProcessStartInfo(AppPaths.Pwsh)
            {
                UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true,
                WorkingDirectory = AppPaths.DataDir,   // never the program's own folder (R5b)
            };
            foreach (var a in new[] { "-NoProfile", "-NonInteractive", "-Command", "Get-ExecutionPolicy" }) { info.ArgumentList.Add(a); }
            foreach (var (key, value) in words.Pairs("shell", "server_environment", "values")) { info.Environment[key] = value; }
            using var asked = Process.Start(info);
            if (asked == null) { return false; }
            var answer = asked.StandardOutput.ReadToEndAsync();
            _ = asked.StandardError.ReadToEndAsync();
            if (!asked.WaitForExit(Math.Max(1, words.Number(20, "shell", "signed_only", "wait_seconds")) * 1000))
            {
                asked.Kill();
                return false;
            }
            return answer.Wait(2000) && string.Equals(answer.Result.Trim(), name, StringComparison.OrdinalIgnoreCase);
        }
        catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException or IOException or AggregateException) { return false; }
    }
}

/// <summary>The server's lines for people, kept for "Show details" (R4: shown only on a click, never logged).</summary>
internal sealed class Details(int keep)
{
    private readonly LinkedList<string> lines = new();

    public void Add(string line)
    {
        lock (lines) { lines.AddLast(line); while (lines.Count > keep) { lines.RemoveFirst(); } }
    }

    public void Clear() { lock (lines) { lines.Clear(); } }

    public string All() { lock (lines) { return string.Join(Environment.NewLine, lines); } }
}

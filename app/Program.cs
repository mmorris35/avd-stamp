using System.Security.Principal;

namespace Stamp;

internal static class Program
{
    [STAThread]
    private static int Main()
    {
        // B1: one instance for each Windows user. A second start lets the first one's window come to the front and ends.
        var user = WindowsIdentity.GetCurrent().User?.Value ?? "user";
        using var one = new Mutex(true, $@"Global\avd-stamp-app-{user}", out var first);
        using var show = new EventWaitHandle(false, EventResetMode.AutoReset, $@"Global\avd-stamp-app-show-{user}");
        if (!first)
        {
            Native.AllowSetForegroundWindow(Native.AsfwAny);
            show.Set();
            return 0;
        }

        // R4: a crash says no more than its kind, in the log; no window with the exception's own text.
        Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
        Application.ThreadException += (_, e) => Crash(e.Exception);
        AppDomain.CurrentDomain.UnhandledException += (_, e) => Crash(e.ExceptionObject as Exception);

        ApplicationConfiguration.Initialize();
        Log.Write("started");
        // O1: Windows asks this app whether the session may end before it ends the server and its run.
        if (!Twin.On) { Native.SetProcessShutdownParameters(Native.ShutdownFirst, 0); }
        Log.Write(Native.GetProcessShutdownParameters(out var level, out var flags) ? $"shutdown level={level:x} flags={flags:x}" : "shutdown level unknown");
        Words words;
        try { words = Words.Load(); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Text.Json.JsonException)
        {
            Log.Write("the words could not be read: " + e.GetType().Name);
            return 3;
        }
        using var form = new MainForm(words, Settings.Load());
        var wait = ThreadPool.RegisterWaitForSingleObject(show, (_, _) => form.FromAnyThread(form.ShowAgain), null, Timeout.Infinite, false);
        Application.Run(form);
        wait.Unregister(null);
        Log.Write("ended");
        return 0;
    }

    private static void Crash(Exception? e)
    {
        Log.Write("crash: " + (e?.GetType().Name ?? "unknown"));
        Environment.Exit(1);
    }
}

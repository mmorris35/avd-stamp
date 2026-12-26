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

        // The mark the whole PC sees while a Stamp runs (data/folder.json running), the same one stamp.ps1 and ui.ps1 hold
        // (lib/Common.ps1 Enter-StampRunning): from here to the end of this process, also with only the first window open
        // and with the window that stays when the server has ended. The installer looks for it and changes no file while
        // it is there. A second start has ended above and needs none. It can neither be opened nor made: the app says
        // data's sentence and does not start, as stamp.ps1 does.
        using var running = RunningMark.Enter(out var refused);
        if (running == null)
        {
            Log.Write("running mark refused");
            MessageBox.Show(refused, RunningMark.Title(), MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 2;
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
        // The copy for the whole PC, started by a person who still has a copy of their own from before: Windows Installer
        // does not see across the two kinds, so the program says it, once at each start, in data's words.
        if (OwnCopy.There())
        {
            Log.Write("own copy: said");
            MessageBox.Show(words.Text("shell", "own_copy"), StampBuild.Title(words), MessageBoxButtons.OK, MessageBoxIcon.Information);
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

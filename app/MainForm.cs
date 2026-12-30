using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text.Json;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace Stamp;

/// <summary>
/// The one window. R2: it decides nothing about a run and keeps no state about one. Whether something runs, whether the
/// window may close and what the words are: it sends data's word for close and shows what the server answers.
/// What it does keep is its own: which answer it is waiting for, and whether its window is closed.
/// </summary>
internal sealed class MainForm : Form
{
    /// <summary>Why the app has said close and is waiting for "running" or for the server's end.</summary>
    private enum Asked { Nothing, Close, Values, LeavePractice, Shutdown, Notice }

    private enum Screen { Start, Starting, Ended, Earlier, NoWebView, NoPage, Page }

    private readonly Words words;
    private readonly Settings settings;
    private readonly ConcurrentQueue<ServerEvent> events = new();
    private readonly Details details;
    private readonly Icon? icon;
    private readonly NotifyIcon tray;
    private readonly System.Windows.Forms.Timer retry = new();
    private readonly System.Windows.Forms.Timer goodbye = new();
    private readonly Look look;
    private readonly Panel pageHost = new() { Dock = DockStyle.Fill, Name = "pagehost" };
    private readonly TableLayoutPanel message = new() { Dock = DockStyle.Fill, ColumnCount = 1, Padding = new Padding(32), AutoScroll = true, Name = "message" };
    private readonly Label sentence = new() { AutoSize = true, Name = "sentence", Margin = new Padding(0, 0, 0, 12) };
    private readonly Label second = new() { AutoSize = true, Name = "second", Margin = new Padding(0, 0, 0, 12) };
    private readonly FlowLayoutPanel buttons = new() { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Margin = new Padding(0, 0, 0, 16) };
    private readonly Button first = new() { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Padding = new Padding(10, 6, 10, 6) };
    private readonly Button other = new() { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Padding = new Padding(10, 6, 10, 6) };
    private readonly Label third = new() { AutoSize = true, Name = "third", Margin = new Padding(0, 0, 0, 4) };
    private readonly LinkLabel fourth = new() { AutoSize = true, Name = "fourth", Margin = new Padding(0, 0, 0, 12) };
    private readonly TextBox detailsBox = new() { Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Both, WordWrap = false, Dock = DockStyle.Fill, MinimumSize = new Size(480, 280), Visible = false, Name = "detailsbox" };
    private readonly ToolStripMenuItem leavePractice = new() { Name = "leavepractice" };

    private Server? server;
    private int generation;
    private Asked asked;
    private long askedAt;
    private bool asking;
    private ServerEvent? held;
    private ServerEvent? endedUnsaid;
    private Screen screen;
    private bool practice;
    private bool windowClosed;
    private bool exiting;
    private bool stoppedForShutdown;
    private bool blocksShutdown;
    private bool shutdownAnswerLate;
    private string? shutdownSentence;
    private string? chosenValues;
    private string refusedName = "";
    private bool addressSeen;
    private bool signedOnly;
    private string origin = "";
    private string? nextAddress;
    private Task? creating;
    private WebView2? view;
    private CoreWebView2Environment? environment;
    private string? viewFolder;
    private int viewCount;

    public MainForm(Words words, Settings settings)
    {
        this.words = words; this.settings = settings;
        details = new Details(words.Number(400, "shell", "keep_lines"));
        Text = StampBuild.Title(words);   // B4. R4: never a name, a domain or an id here.
        Name = "stamp";
        AutoScaleMode = AutoScaleMode.Dpi;
        icon = LoadIcon();
        if (icon != null) { Icon = icon; }
        tray = new NotifyIcon { Icon = icon ?? SystemIcons.Application, Text = words.Text("shell", "tray", "working"), Visible = false };
        tray.MouseClick += (_, _) => ShowAgain();
        tray.BalloonTipClicked += (_, _) => ShowAgain();
        // P1: the tries are silent. The sentence about the earlier Stamp stays until the page or another answer comes.
        retry.Tick += (_, _) => { retry.Stop(); if (server == null && !exiting) { StartServer(!Twin.On); } };
        goodbye.Tick += (_, _) => { goodbye.Stop(); ExitApp(); };

        var menu = new MenuStrip { Name = "menu" };
        var top = new ToolStripMenuItem(words.Text("shell", "menu", "top")) { Name = "menutop" };
        var values = new ToolStripMenuItem(words.Text("shell", "menu", "values")) { Name = "choosevalues" };
        values.Click += (_, _) => Later(ChooseValues);
        leavePractice.Text = words.Text("shell", "menu", "leave_practice");
        leavePractice.Visible = false;
        leavePractice.Click += (_, _) => Later(LeavePractice);
        top.DropDownItems.Add(values); top.DropDownItems.Add(leavePractice);
        // C4: the version, from the place the stamp itself reads it. It is a line to read, not a thing to click.
        var number = StampBuild.Version();
        if (number.Length > 0)
        {
            top.DropDownItems.Add(new ToolStripMenuItem(words.Text("shell", "menu", "version").Replace("{version}", number)) { Name = "version", Enabled = false });
        }
        Log.Write("menu version: " + (number.Length > 0 ? number : "none"));
        menu.Items.Add(top);
        MainMenuStrip = menu;

        // The plain screens look like the page: its ground, its text sizes, its main button (data/ui.json shell.look).
        look = new Look(words);
        look.Paint(message);
        foreach (var l in new Label[] { second, third, fourth }) { l.Font = look.TextFont; }
        sentence.Font = look.SentenceFont;
        detailsBox.Font = look.TextFont; look.Paint(detailsBox);   // the server's lines are text of this window too
        look.Dress(first, true); look.Dress(other, false);
        if (!look.Plain) { fourth.LinkColor = look.Accent; fourth.ActiveLinkColor = look.Accent; fourth.VisitedLinkColor = look.Accent; }
        // P2: the README's address is a link. It opens in the normal browser, https only, and the address is data's.
        fourth.LinkClicked += (_, _) => Later(() => OpenAddress(words.Text("shell", "start", "readme")));
        first.Click += (_, _) => Later(FirstButton);
        other.Click += (_, _) => Later(OtherButton);
        buttons.Controls.Add(first); buttons.Controls.Add(other);
        message.RowStyles.Clear();
        foreach (Control c in new Control[] { sentence, second, buttons, third, fourth, detailsBox }) { message.Controls.Add(c); }
        Controls.Add(pageHost); Controls.Add(message); Controls.Add(menu);

        RestorePlace();
        var handle = Handle;   // the window exists before the server's first line arrives
        Log.Write(handle != IntPtr.Zero ? "window made" : "no window");
    }

    // ---- start -------------------------------------------------------------------------------------------------------

    protected override void OnShown(EventArgs e)
    {
        base.OnShown(e);
        SweepOldFolders();
        // B2: with no values file known, the plain window with two buttons.
        if (settings.Values is { Length: > 0 } path && File.Exists(path)) { StartServer(false); } else { Show(Screen.Start); }
        Log.Write("window shown");
        Log.Write("look: " + look.ReadBack(message, sentence, first, other) + $" text={Look.Pixels(second.Font)} details={Look.Pixels(detailsBox.Font)}/{Look.Hex(detailsBox.BackColor)}");
    }

    /// <summary>Data's word for close goes to the server; the app remembers why it waits for the answer, and since when.</summary>
    private void SendClose(Asked why)
    {
        asked = why; askedAt = Environment.TickCount64;
        server?.Send(words.Text("app", "lines", "close"));
    }

    private void StartServer(bool silent)
    {
        asked = Asked.Nothing; refusedName = ""; stoppedForShutdown = false; endedUnsaid = null; addressSeen = false; signedOnly = false;
        generation++;
        details.Clear();
        if (!silent) { Show(Screen.Starting); }
        string[] arguments = practice ? ["-App", "-Offline"] : ["-App", "-Values", settings.Values ?? ""];
        try
        {
            server = Server.Start(arguments, events, () => FromAnyThread(Drain), details, words, generation);
            Log.Write($"server started pid={server.Id} {(practice ? "practice" : "values")}");
        }
        catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException or IOException)
        {
            server = null;
            details.Add(e.GetType().Name);
            Log.Write("server not started: " + e.GetType().Name);
            Show(Screen.Ended);
        }
        leavePractice.Visible = practice;
    }

    public void FromAnyThread(Action action) => Post(action);

    private bool Post(Action action)
    {
        try { if (IsHandleCreated && !IsDisposed) { BeginInvoke(action); return true; } }
        catch (InvalidOperationException) { }
        return false;
    }

    /// <summary>A click returns at once and its work runs after it, so that a window that waits for an answer holds nobody up. False: it will not run.</summary>
    private bool Later(Action action) => Post(action);

    // ---- the server's lines ------------------------------------------------------------------------------------------

    private void Drain()
    {
        while (events.TryDequeue(out var e))
        {
            if (e.Generation == generation) { Take(e); }
        }
    }

    private void Take(ServerEvent e)
    {
        switch (e.Kind)
        {
            case LineKind.Address:
                addressSeen = true;
                if (!exiting) { Navigate(e.Text); }
                break;
            case LineKind.Front:
                // B8: another program's window is about to open (the sign-in's browser, Connect). Give the right to come to
                // the front away now, while this app still has it.
                if (!Twin.On) { Native.AllowSetForegroundWindow(Native.AsfwAny); }
                Log.Write("front");
                break;
            case LineKind.Running:
                var why = asked; asked = Asked.Nothing;
                if (why == Asked.Close)
                {
                    // L1: the question opens a moment later (Later), and the server may write "ended" right behind
                    // "running". From here on such a line is kept for the answer; before, it met no question and no closed
                    // window and was lost. If the question never opens, nothing is being asked.
                    if (!Twin.Without("asks-early")) { asking = true; held = null; }
                    if (!Later(() => AskClose(e.Json)) && !Twin.Without("asks-early")) { asking = false; }
                }
                else if (why is Asked.Values or Asked.LeavePractice)
                {
                    // B2: refused while something runs. Nothing has changed: the server went on.
                    chosenValues = null;
                    Log.Write("refused while something runs");
                    Later(() => Choice.Ask(this, Text, words.Text("messages", "busy"), [words.Text("shell", "menu", "ok")], icon, look));
                }
                else if (why == Asked.Shutdown) { shutdownSentence = ServerLines.Field(e.Json, "sentence"); }
                shutdownAnswerLate = false;   // something does run: asking Windows to wait was right
                break;
            case LineKind.Question:
                // With the window open the page shows the question. With it closed: its sentence once, and a click brings the window back.
                // F1: while the window asks whether it may close, the line is kept for the answer.
                if (asking) { if (!Twin.On) { held = e; } }
                else if (windowClosed) { NoticeQuestion(e.Json); }
                break;
            case LineKind.Ended:
                if (asked != Asked.Nothing)
                {
                    // It belongs to our own close: a question got its "no", or a sign-in was ended. L2: behind a closed
                    // window, at Windows' question, it can also be the run's own end; it is kept for SessionEnd.
                    if (asked == Asked.Shutdown && windowClosed && !Twin.Without("ended-at-sign-out")) { endedUnsaid = e; }
                    break;
                }
                Unblock();
                if (asking) { if (!Twin.On) { held = e; } }
                else if (windowClosed) { NoticeEnded(e.Json); }
                break;
            case LineKind.Refused:
                refusedName = Log.Plain(ServerLines.Field(e.Json, "name"));
                Log.Write("refused: " + refusedName);
                break;
            case LineKind.Exit:
                ServerEnded();
                break;
        }
    }

    /// <summary>A run has ended with the window closed: its sentence once, then the app's own close.</summary>
    private void NoticeEnded(JsonElement? ended)
    {
        Notice(ServerLines.Field(ended, "sentence"));
        Log.Write("notice: ended " + Log.Plain(ServerLines.Field(ended, "result")));
        SendClose(Asked.Notice);
    }

    private void NoticeQuestion(JsonElement? question)
    {
        Notice(ServerLines.Field(question, "sentence"));
        Log.Write("notice: question");
    }

    private void ServerEnded()
    {
        server = null;
        var why = asked; asked = Asked.Nothing;
        Log.Write("server ended");
        Unblock();
        if (exiting) { return; }
        if (shutdownAnswerLate)
        {
            // Windows was asked to wait because the server had not answered in time, and nothing ran after all: the
            // server stopped at our close. It starts again, as after a cancelled shutdown.
            shutdownAnswerLate = false;
            if (why == Asked.Nothing) { Log.Write("shutdown: the answer came late, the server starts again"); StartServer(true); return; }
        }
        if (why == Asked.Nothing && refusedName == "ui-already-running")
        {
            // B6, the crash: an earlier server is still finishing a run. Say so, and try again until it is free.
            Show(Screen.Earlier);
            retry.Interval = Math.Max(1, words.Number(3, "shell", "earlier", "retry_seconds")) * 1000;
            retry.Start();
            return;
        }
        switch (why)
        {
            case Asked.Close:
                ExitApp();
                break;
            case Asked.Notice:
                // F3: the sentence about the run's end stays readable for a while, and for that while a click on it, on
                // the icon or a second start still brings the window back (ShowAgain). Only then the app ends.
                if (!windowClosed) { StartServer(false); break; }   // the person came back before the server had stopped
                goodbye.Interval = Math.Max(1, words.Number(8, "shell", "notice_seconds")) * 1000;
                goodbye.Start();
                Log.Write("the app ends after the sentence");
                break;
            case Asked.Values:
                UseChosenValues();
                break;
            case Asked.LeavePractice:
                practice = false; leavePractice.Visible = false;
                Show(Screen.Start);
                break;
            case Asked.Shutdown:
                stoppedForShutdown = true;   // nothing ran. If the shutdown is cancelled, the server starts again by itself.
                break;
            default:
                // B3: the server ended by itself. The window says so and does not close.
                // Where PowerShell refuses unsigned scripts the server never starts: it refuses ui.ps1 before its first
                // line, and says why itself. When its words (data) are among the server's last lines, the window says
                // that in words too (data), not only that the server has ended.
                if (!Twin.On && !addressSeen && refusedName.Length == 0 && details.Holds(words.Text("shell", "signed_only", "said"))) { signedOnly = true; Log.Write("scripts: signed only"); }
                if (windowClosed) { Reveal(); }
                Show(Screen.Ended);
                break;
        }
    }

    // ---- the plain screens (R6: words from data/ui.json shell) ---------------------------------------------------

    private void Show(Screen which)
    {
        screen = which;
        var page = which == Screen.Page;
        pageHost.Visible = page; message.Visible = !page;
        if (page) { pageHost.BringToFront(); return; }
        detailsBox.Visible = false; detailsBox.Text = "";
        third.Text = ""; fourth.Text = ""; second.Text = "";
        first.Visible = false; other.Visible = false;
        var width = Math.Max(LogicalToDeviceUnits(300), ClientSize.Width - LogicalToDeviceUnits(80));
        foreach (var l in new[] { sentence, second, third, fourth }) { l.MaximumSize = new Size(width, 0); }
        switch (which)
        {
            case Screen.Start:
                sentence.Text = words.Text("shell", "start", "sentence");
                Button(first, "practice", words.Text("shell", "start", "practice"));
                Button(other, "values", words.Text("shell", "start", "values"));
                third.Text = words.Text("shell", "start", "setup_line");
                fourth.Text = words.Text("shell", "start", "readme");
                break;
            case Screen.Starting:
                sentence.Text = words.Text("shell", "starting");
                break;
            case Screen.Ended:
                sentence.Text = words.Text("shell", "ended", "sentence");
                // A refusal is shown by its name's words from data (refusals), never by the stamp's own sentence.
                if (signedOnly) { second.Text = words.Text("shell", "signed_only", "sentence"); }
                else if (refusedName.Length > 0) { second.Text = (words.Text("refusals", "known", refusedName, "message") + " " + words.Text("refusals", "known", refusedName, "next")).Trim(); }
                Button(first, "again", words.Text("shell", "ended", "again"));
                Button(other, "details", words.Text("shell", "ended", "details"));
                break;
            case Screen.Earlier:
                sentence.Text = words.Text("shell", "earlier", "sentence");
                break;
            case Screen.NoWebView:
                sentence.Text = words.Text("shell", "no_webview", "sentence");
                Button(first, "download", words.Text("shell", "no_webview", "button"));
                break;
            case Screen.NoPage:
                // S2: WebView2 is there and did not start. That is another sentence, and the way on is to try again.
                sentence.Text = words.Text("shell", "no_page", "sentence");
                Button(first, "again", words.Text("shell", "no_page", "again"));
                break;
        }
        message.BringToFront();
        Log.Write("screen: " + which.ToString().ToLowerInvariant());
    }

    private static void Button(Button b, string name, string text) { b.Name = name; b.Text = text; b.Visible = true; }

    private void FirstButton()
    {
        switch (screen)
        {
            case Screen.Start:
                // Practice mode is ui.ps1 -App -Offline: it needs no tenant and no other program.
                practice = true;
                StartServer(false);
                break;
            case Screen.Ended:
                if (server == null) { StartServer(false); }
                break;
            case Screen.NoWebView:
                OpenAddress(words.Text("shell", "no_webview", "address"));
                break;
            case Screen.NoPage:
                if (server == null) { StartServer(false); }
                else if (asked == Asked.Nothing) { Show(Screen.Starting); server.Send(""); }   // a new one-time address, and WebView2 once more
                break;
        }
    }

    private void OtherButton()
    {
        switch (screen)
        {
            case Screen.Start:
                ChooseValues();
                break;
            case Screen.Ended:
                // R4, the one exception: only on this click, under data's line.
                third.Text = words.Text("shell", "ended", "details_caution");
                detailsBox.Text = details.All();
                detailsBox.Visible = true;
                Log.Write("details shown");
                break;
        }
    }

    private static void OpenAddress(string address)
    {
        if (!Uri.TryCreate(address, UriKind.Absolute, out var uri) || uri.Scheme != Uri.UriSchemeHttps) { return; }
        Native.AllowSetForegroundWindow(Native.AsfwAny);
        try { Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true })?.Dispose(); }
        catch (System.ComponentModel.Win32Exception) { Log.Write("the address did not open"); }
    }

    // ---- the menu (B2) -------------------------------------------------------------------------------------------------

    private void ChooseValues()
    {
        if (asked != Asked.Nothing) { return; }
        // The file dialog comes first: data's word for close stops a server that runs nothing, so it is sent only when a
        // file is chosen. Cancelling the dialog changes nothing.
        using var dialog = new OpenFileDialog { Title = words.Text("shell", "dialog", "title"), Filter = words.Text("shell", "dialog", "filter"), CheckFileExists = true };
        if (dialog.ShowDialog(this) != DialogResult.OK) { Log.Write("no file chosen"); return; }
        chosenValues = dialog.FileName;
        if (server == null) { retry.Stop(); UseChosenValues(); return; }
        SendClose(Asked.Values);
    }

    private void UseChosenValues()
    {
        if (chosenValues == null) { return; }
        settings.Values = chosenValues; chosenValues = null;
        settings.Save();
        practice = false;
        Log.Write("values file remembered");
        StartServer(false);
    }

    private void LeavePractice()
    {
        if (!practice || asked != Asked.Nothing) { return; }
        if (server == null) { practice = false; leavePractice.Visible = false; Show(Screen.Start); return; }
        SendClose(Asked.LeavePractice);
    }

    // ---- closing the window (B6) -----------------------------------------------------------------------------------

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        // The window's own X, Alt+F4 and "End task" all ask the same question. Windows' shutdown is answered in WndProc.
        if (!exiting && e.CloseReason != CloseReason.WindowsShutDown && e.CloseReason != CloseReason.ApplicationExitCall)
        {
            e.Cancel = true;
            if (server == null) { ExitApp(); }
            else if (asked == Asked.Nothing)
            {
                // Nothing running: the server stops and the app ends. Something running: "running" comes back with the words.
                SendClose(Asked.Close);
                Log.Write("close asked");
            }
            else if (!Twin.On && Environment.TickCount64 - askedAt >= Math.Max(1, words.Number(10, "shell", "close_wait_seconds")) * 1000L)
            {
                // S1: the server has not answered the app's close for that long. The window must not stay for ever: the app
                // ends, and the server, whose owner is then gone, finishes what it does by itself.
                Log.Write("close: the server did not answer, the app ends");
                ExitApp();
            }
        }
        base.OnFormClosing(e);
    }

    private void AskClose(JsonElement? running)
    {
        Log.Write("something runs: the window asks");
        // F1: the server writes "ended" and "question" once. One that comes while this question stands is kept (Take).
        // L1: the line is kept from the moment "running" was taken (Take); emptying it here would throw away exactly the
        // "ended" that came in between.
        if (Twin.Without("asks-early")) { held = null; }
        asking = true;
        int answer;
        try { answer = Choice.Ask(this, Text, ServerLines.Field(running, "sentence"), [ServerLines.Field(running, "keep"), ServerLines.Field(running, "leave")], icon, look); }
        finally { asking = false; }
        var seen = held; held = null;
        if (answer != 1) { Log.Write("window kept"); return; }
        // O2: the server may have ended while the question stood. Then nothing goes on, and the window stays to say so.
        if (!Twin.On && (server == null || server.HasEnded)) { Log.Write("window kept: the server has ended"); return; }
        // The work goes on. The icon near the clock says so; a click brings the window back.
        windowClosed = true;
        tray.Visible = true;
        Hide();
        Log.Write("window closed, the work goes on");
        // What a closed window does with the line that came meanwhile. No second close to find out: a waiting question
        // would get its "no".
        if (seen is { Kind: LineKind.Ended } e) { NoticeEnded(e.Json); }
        else if (seen is { Kind: LineKind.Question } q) { NoticeQuestion(q.Json); }
    }

    /// <summary>The closed window is there again, with a new one-time address when the server can give one.</summary>
    private void Reveal()
    {
        windowClosed = false;
        tray.Visible = false;
        Show();
        if (server != null && asked == Asked.Nothing) { server.Send(""); }
    }

    public void ShowAgain()
    {
        if (exiting) { return; }
        if (goodbye.Enabled && !Twin.On)
        {
            // F3: the run has ended, its sentence is still there, and the person wants to see what happened: the app does
            // not end, and the server starts again with the window.
            goodbye.Stop();
            Log.Write("the end is cancelled, the server starts again");
            Reveal();
            StartServer(false);
        }
        else if (goodbye.Enabled) { return; }
        else if (windowClosed) { Reveal(); }
        if (WindowState == FormWindowState.Minimized) { WindowState = FormWindowState.Normal; }
        Activate();
        Native.SetForegroundWindow(Handle);
        Log.Write("window brought back");
    }

    private void Notice(string text)
    {
        if (text.Length == 0) { return; }
        tray.Visible = true;
        tray.ShowBalloonTip(Math.Max(1, words.Number(8, "shell", "notice_seconds")) * 1000, Text, text, ToolTipIcon.None);
    }

    private async void ExitApp()
    {
        if (exiting) { return; }
        exiting = true;
        retry.Stop(); goodbye.Stop();
        SavePlace();
        Hide();
        await CloseView();
        tray.Visible = false;
        tray.Dispose();
        Close();
    }

    // ---- Windows signs out or shuts down (B6) --------------------------------------------------------------------

    protected override void WndProc(ref Message m)
    {
        // The twin leaves the question to Windows while its window is open, and answers it without the window when it is closed.
        if (m.Msg == Native.WmQueryEndSession && (!Twin.On || windowClosed)) { m.Result = MayEndSession() ? 1 : 0; return; }
        if (m.Msg == Native.WmEndSession && !Twin.On) { SessionEnd(m.WParam != IntPtr.Zero); m.Result = IntPtr.Zero; return; }
        base.WndProc(ref m);
    }

    private bool MayEndSession()
    {
        if (server == null) { return true; }
        // The same question as for a closed window, and the answer is needed before this message returns.
        shutdownSentence = null;
        SendClose(Asked.Shutdown);
        var until = Environment.TickCount64 + Math.Max(500, words.Number(3000, "shell", "shutdown_wait_ms"));
        while (Environment.TickCount64 < until && shutdownSentence == null && server != null) { Drain(); Thread.Sleep(20); }
        if (server == null) { Log.Write("shutdown: nothing runs, allowed"); return true; }
        if (asked == Asked.Shutdown) { asked = Asked.Nothing; shutdownAnswerLate = true; }
        // Something runs (or the server did not say in time): ask Windows to wait, with the server's sentence as the reason.
        // O1: Windows lets only a program with a visible window hold a shutdown back; one without is ended at this answer.
        // So a closed window is shown first. "The system does not allow console applications or applications without a
        // visible window to cancel shutdown": https://learn.microsoft.com/windows/win32/shutdown/shutdown-changes-for-windows-vista
        if (windowClosed && !Twin.On) { Reveal(); Log.Write("shutdown: the closed window is shown"); }
        var reason = shutdownSentence is { Length: > 0 } s ? s : words.Text("app", "close", "sentence");
        blocksShutdown = Native.ShutdownBlockReasonCreate(Handle, reason);
        Log.Write("shutdown: something runs, Windows is asked to wait");
        return false;
    }

    private void SessionEnd(bool ending)
    {
        if (ending) { Log.Write("shutdown: the session ends"); return; }
        if (!stoppedForShutdown) { return; }
        if (windowClosed && !Twin.Without("ended-at-sign-out"))
        {
            // L2: the window is closed, so a run was going, and the server stopped at Windows' question: the run has ended.
            // The app does what it does without a sign-out: the run's sentence once, if it was not said yet, then the
            // app ends (a click while the sentence stands still brings the window back, ShowAgain). No server is
            // started behind a closed window, under an icon that says Stamp is working.
            stoppedForShutdown = false;
            var unsaid = endedUnsaid; endedUnsaid = null;
            Log.Write("shutdown cancelled: the run has ended behind a closed window, the app ends after the sentence");
            if (unsaid is { } u)
            {
                Notice(ServerLines.Field(u.Json, "sentence"));
                Log.Write("notice: ended " + Log.Plain(ServerLines.Field(u.Json, "result")));
            }
            goodbye.Interval = Math.Max(1, words.Number(8, "shell", "notice_seconds")) * 1000;
            goodbye.Start();
            return;
        }
        // Nothing ran, so the server stopped for the shutdown, and the shutdown was cancelled: start it again, without
        // the window that says the server has ended.
        Log.Write("shutdown cancelled: the server starts again");
        StartServer(true);
    }

    private void Unblock()
    {
        if (!blocksShutdown) { return; }
        blocksShutdown = false;
        Native.ShutdownBlockReasonDestroy(Handle);
    }

    // ---- the page (B5) ---------------------------------------------------------------------------------------------

    private async void Navigate(string address)
    {
        origin = WebRules.OriginOf(address);
        nextAddress = address;
        Show(Screen.Page);   // WebView2 is made in a place that is shown
        try
        {
            creating ??= CreateView();
            await creating;
        }
        catch (WebView2RuntimeNotFoundException)
        {
            creating = null;
            Log.Write("webview2 is missing");
            Show(Screen.NoWebView);
            return;
        }
        catch (Exception e) when (e is System.Runtime.InteropServices.COMException or InvalidOperationException or IOException or UnauthorizedAccessException)
        {
            // S2: only WebView2RuntimeNotFoundException means that this PC does not have it.
            creating = null;
            Log.Write("webview2 did not start: " + e.GetType().Name);
            details.Add(e.GetType().Name);
            Show(Twin.On ? Screen.NoWebView : Screen.NoPage);
            return;
        }
        if (nextAddress is { } go && view?.CoreWebView2 is { } core)
        {
            nextAddress = null;
            core.Navigate(go);
        }
    }

    private async Task CreateView()
    {
        // The folder belongs to this one WebView2 and is deleted when its process has ended.
        // https://learn.microsoft.com/microsoft-edge/webview2/concepts/user-data-folder
        var folder = Path.Combine(AppPaths.WebViewRoot, $"wv-{Environment.ProcessId}-{viewCount++}");
        Directory.CreateDirectory(folder);
        var made = await CoreWebView2Environment.CreateAsync(null, folder, Twin.On ? null : WebRules.Options());
        // Private mode: the cookie stays in memory and no profile data is kept.
        // https://learn.microsoft.com/microsoft-edge/webview2/concepts/multi-profile-support
        var options = made.CreateCoreWebView2ControllerOptions();
        options.IsInPrivateModeEnabled = !Twin.On;
        var control = new WebView2 { Dock = DockStyle.Fill, Name = "page" };
        pageHost.Controls.Add(control);
        try { await control.EnsureCoreWebView2Async(made, options); }
        catch { pageHost.Controls.Remove(control); control.Dispose(); throw; }   // nothing half made stays for the next try
        var core = control.CoreWebView2;
        if (!Twin.On) { WebRules.Apply(core, () => origin); }
        core.ProcessFailed += (_, a) =>
        {
            // https://learn.microsoft.com/microsoft-edge/webview2/concepts/process-related-events
            Log.Write("webview2 failed: " + a.ProcessFailedKind);
            if (!Twin.On && a.ProcessFailedKind is CoreWebView2ProcessFailedKind.BrowserProcessExited or CoreWebView2ProcessFailedKind.RenderProcessExited or CoreWebView2ProcessFailedKind.RenderProcessUnresponsive)
            {
                Later(Recover);
            }
        };
        core.NavigationCompleted += (_, a) => Log.Write(a.IsSuccess ? "page loaded" : "page not loaded: " + a.WebErrorStatus);
        environment = made; view = control; viewFolder = folder;
        Log.Write("webview2 made: " + WebRules.ReadBack(core));
    }

    /// <summary>WebView2 crashed: a new one, a new address, the page again. The run is the server's and goes on.</summary>
    private void Recover()
    {
        if (view == null || exiting) { return; }
        _ = CloseView();
        if (server != null && asked == Asked.Nothing) { server.Send(""); Log.Write("webview2 made again, a new address asked"); }
    }

    private async Task CloseView()
    {
        var control = view; var made = environment; var folder = viewFolder;
        view = null; environment = null; viewFolder = null; creating = null;
        if (control == null) { return; }
        var gone = new TaskCompletionSource();
        if (made != null) { made.BrowserProcessExited += (_, _) => gone.TrySetResult(); }
        pageHost.Controls.Remove(control);
        control.Dispose();
        Log.Write("webview2 closed");   // the call above has no time limit, the wait below has one: the log's times tell them apart
        // The folder is free only after WebView2's own process has ended (BrowserProcessExited).
        await Task.WhenAny(gone.Task, Task.Delay(5000));
        if (folder != null && !Twin.On) { DeleteFolder(folder); }
    }

    private static void SweepOldFolders()
    {
        if (Twin.On || !Directory.Exists(AppPaths.WebViewRoot)) { return; }
        // This is the only Stamp of this person (B1), so every folder here is an old one. One that is still held by a
        // WebView2 process can't be deleted and stays for the next start.
        foreach (var old in Directory.GetDirectories(AppPaths.WebViewRoot, "wv-*")) { DeleteFolder(old); }
    }

    private static void DeleteFolder(string folder)
    {
        try { Directory.Delete(folder, true); Log.Write("webview2 folder deleted"); }
        catch (IOException) { Log.Write("webview2 folder still in use, left for the next start"); }
        catch (UnauthorizedAccessException) { Log.Write("webview2 folder still in use, left for the next start"); }
    }

    // ---- the window's place (B4) -----------------------------------------------------------------------------------

    private Icon? LoadIcon()
    {
        try
        {
            using var picture = new Bitmap(Path.Combine(AppPaths.StampDir, "ui", "icon.png"));
            return Icon.FromHandle(picture.GetHicon());
        }
        catch (Exception e) when (e is IOException or ArgumentException or System.Runtime.InteropServices.ExternalException)
        {
            Log.Write("no icon");
            return null;
        }
    }

    private void RestorePlace()
    {
        var size = words.Numbers("shell", "size");
        var wanted = size.Length == 2 ? new Size(LogicalToDeviceUnits(size[0]), LogicalToDeviceUnits(size[1])) : new Size(LogicalToDeviceUnits(1180), LogicalToDeviceUnits(940));
        var area = System.Windows.Forms.Screen.PrimaryScreen?.WorkingArea ?? new Rectangle(0, 0, 1280, 800);
        Size = new Size(Math.Min(wanted.Width, area.Width), Math.Min(wanted.Height, area.Height));
        StartPosition = FormStartPosition.CenterScreen;
        if (settings.Bounds is { Length: 4 } b)
        {
            var place = new Rectangle(b[0], b[1], b[2], b[3]);
            // Only a place that is still on a screen: the screen it was on may be gone.
            if (place.Width >= 200 && place.Height >= 150 && System.Windows.Forms.Screen.AllScreens.Any(s => s.WorkingArea.IntersectsWith(place)))
            {
                StartPosition = FormStartPosition.Manual;
                Bounds = place;
            }
        }
        if (settings.Maximized) { WindowState = FormWindowState.Maximized; }
    }

    private void SavePlace()
    {
        var place = WindowState == FormWindowState.Normal ? Bounds : RestoreBounds;
        settings.Bounds = [place.X, place.Y, place.Width, place.Height];
        settings.Maximized = WindowState == FormWindowState.Maximized;
        settings.Save();
    }
}

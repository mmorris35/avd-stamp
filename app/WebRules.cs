using Microsoft.Web.WebView2.Core;

namespace Stamp;

/// <summary>
/// B5: what the page's WebView2 may do. Each line has a test on the Windows leg, and the twin build runs without them.
/// Settings: https://learn.microsoft.com/dotnet/api/microsoft.web.webview2.core.corewebview2settings
/// Events: https://learn.microsoft.com/dotnet/api/microsoft.web.webview2.core.corewebview2
/// </summary>
internal static class WebRules
{
    public static string OriginOf(string address) =>
        Uri.TryCreate(address, UriKind.Absolute, out var uri) ? uri.GetLeftPart(UriPartial.Authority) + "/" : "";

    /// <summary>Navigation only to the server's own address: the same scheme, 127.0.0.1 and port as the one-time address.</summary>
    public static bool MayNavigate(string target, string origin) =>
        origin.Length > 0 && Uri.TryCreate(target, UriKind.Absolute, out var uri) && uri.GetLeftPart(UriPartial.Authority) + "/" == origin;

    /// <summary>
    /// C5: what WebView2 would send to Microsoft by itself and has a switch for. Crash data: not sent.
    /// https://learn.microsoft.com/microsoft-edge/webview2/concepts/data-privacy
    /// https://learn.microsoft.com/dotnet/api/microsoft.web.webview2.core.corewebview2environmentoptions.iscustomcrashreportingenabled
    /// </summary>
    public static CoreWebView2EnvironmentOptions Options() => new() { IsCustomCrashReportingEnabled = true };

    public static void Apply(CoreWebView2 core, Func<string> origin)
    {
        var s = core.Settings;
        // C5: SmartScreen asks Microsoft about the addresses a page visits. This page has one address, on this PC, and every
        // request elsewhere is answered here (below), so there is nothing to ask about.
        // https://learn.microsoft.com/dotnet/api/microsoft.web.webview2.core.corewebview2settings.isreputationcheckingrequired
        if (!Twin.Without("smartscreen")) { s.IsReputationCheckingRequired = false; }
#if !DEBUG
        // The release build: no developer tools, no context menu, no status bar.
        s.AreDevToolsEnabled = false;
        s.AreDefaultContextMenusEnabled = false;
        s.IsStatusBarEnabled = false;
#endif
        // The password and form memory off; no host object and no web message. This app also adds no script
        // (AddScriptToExecuteOnDocumentCreatedAsync and ExecuteScriptAsync are called nowhere).
        s.IsPasswordAutosaveEnabled = false;
        s.IsGeneralAutofillEnabled = false;
        s.AreHostObjectsAllowed = false;
        s.IsWebMessageEnabled = false;
        core.NavigationStarting += (_, a) => { if (!MayNavigate(a.Uri, origin())) { a.Cancel = true; Log.Write("refused: navigation"); } };
        core.FrameNavigationStarting += (_, a) => { if (!MayNavigate(a.Uri, origin())) { a.Cancel = true; Log.Write("refused: frame navigation"); } };
        // Cancelling a navigation keeps the page where it is, but the first request to the other address has left by then
        // (seen on the Windows leg: the other address noted it). So every request is looked at before it is sent, and one
        // that goes elsewhere is answered here, with nothing, and never leaves this PC.
        // https://learn.microsoft.com/dotnet/api/microsoft.web.webview2.core.corewebview2.addwebresourcerequestedfilter
        core.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All, CoreWebView2WebResourceRequestSourceKinds.All);
        core.WebResourceRequested += (_, a) =>
        {
            if (MayNavigate(a.Request.Uri, origin())) { return; }
            a.Response = core.Environment.CreateWebResourceResponse(null, 403, "Refused", "");
            Log.Write("refused: request elsewhere");
        };
        core.NewWindowRequested += (_, a) => { a.Handled = true; Log.Write("refused: new window"); };
        core.DownloadStarting += (_, a) => { a.Cancel = true; a.Handled = true; Log.Write("refused: download"); };
        core.PermissionRequested += (_, a) => { a.State = CoreWebView2PermissionState.Deny; a.Handled = true; Log.Write("refused: permission " + a.PermissionKind); };
    }

    /// <summary>What the live WebView2 says about itself, for the log and its tests: read back, not repeated from the code above.</summary>
    public static string ReadBack(CoreWebView2 core)
    {
        var s = core.Settings;
        return $"private={core.Profile.IsInPrivateModeEnabled} devtools={s.AreDevToolsEnabled} contextmenu={s.AreDefaultContextMenusEnabled} statusbar={s.IsStatusBarEnabled} " +
               $"passwords={s.IsPasswordAutosaveEnabled} autofill={s.IsGeneralAutofillEnabled} hostobjects={s.AreHostObjectsAllowed} webmessage={s.IsWebMessageEnabled} smartscreen={s.IsReputationCheckingRequired}";
    }
}

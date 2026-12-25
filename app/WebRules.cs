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

    public static void Apply(CoreWebView2 core, Func<string> origin)
    {
        var s = core.Settings;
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
        core.NewWindowRequested += (_, a) => { a.Handled = true; Log.Write("refused: new window"); };
        core.DownloadStarting += (_, a) => { a.Cancel = true; a.Handled = true; Log.Write("refused: download"); };
        core.PermissionRequested += (_, a) => { a.State = CoreWebView2PermissionState.Deny; a.Handled = true; Log.Write("refused: permission " + a.PermissionKind); };
    }

    /// <summary>What the live WebView2 says about itself, for the log and its tests: read back, not repeated from the code above.</summary>
    public static string ReadBack(CoreWebView2 core)
    {
        var s = core.Settings;
        return $"private={core.Profile.IsInPrivateModeEnabled} devtools={s.AreDevToolsEnabled} contextmenu={s.AreDefaultContextMenusEnabled} statusbar={s.IsStatusBarEnabled} " +
               $"passwords={s.IsPasswordAutosaveEnabled} autofill={s.IsGeneralAutofillEnabled} hostobjects={s.AreHostObjectsAllowed} webmessage={s.IsWebMessageEnabled}";
    }
}

namespace Stamp;

/// <summary>
/// The twin build (dotnet publish -p:StampTwin=true) is this same program without the lines the tests are about: the
/// WebView2 rules, the folder's deletion, the recovery after a WebView2 crash, the answer to Windows' shutdown and the
/// call that lets another program's window come to the front. From the first fix round on also: the line kept while the
/// window asks, the look at the server after "leave", the window that comes back while the sentence about the end stands,
/// the closed window shown before Windows is asked to wait, the shutdown level, the process's end instead of the pipe's,
/// the second close of a server that hangs, the sentence for a WebView2 that did not start, the settings file that may
/// not be read, and the silent tries while an earlier Stamp finishes. By name (Without): "asks-early", the line kept from the
/// moment "running" is taken, and "ended-at-sign-out", the end after a cancelled sign-out behind a closed window. A test
/// that passes on the twin too proves nothing.
/// The twin is built by the tests only and is never shipped.
/// </summary>
internal static class Twin
{
#if STAMP_TWIN
    // A test of one later fix needs a twin that is today's program without that fix alone: the twin build started with
    // STAMP_TWIN_ONLY=<name> has every line but the ones under that name. The shipped build never reads the variable.
    private static readonly string Only = Environment.GetEnvironmentVariable("STAMP_TWIN_ONLY") ?? "";
    public static readonly bool On = Only.Length == 0;
    public static bool Without(string name) => On || Only == name;
#else
    public static readonly bool On = false;
    public static bool Without(string name) => false;
#endif
}

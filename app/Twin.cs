namespace Stamp;

/// <summary>
/// The twin build (dotnet publish -p:StampTwin=true) is this same program without the lines the tests are about: the
/// WebView2 rules, the folder's deletion, the recovery after a WebView2 crash, the answer to Windows' shutdown and the
/// call that lets another program's window come to the front. From the first fix round on also: the line kept while the
/// window asks, the look at the server after "leave", the window that comes back while the sentence about the end stands,
/// the closed window shown before Windows is asked to wait, the shutdown level, the process's end instead of the pipe's,
/// the second close of a server that hangs, the sentence for a WebView2 that did not start, the settings file that may
/// not be read, and the silent tries while an earlier Stamp finishes. A test that passes on the twin too proves nothing.
/// The twin is built by the tests only and is never shipped.
/// </summary>
internal static class Twin
{
#if STAMP_TWIN
    public static readonly bool On = true;
#else
    public static readonly bool On = false;
#endif
}

namespace Stamp;

/// <summary>
/// The twin build (dotnet publish -p:StampTwin=true) is this same program without the lines the tests are about: the
/// WebView2 rules, the folder's deletion, the recovery after a WebView2 crash, the answer to Windows' shutdown and the
/// call that lets another program's window come to the front. A test that passes on the twin too proves nothing.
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

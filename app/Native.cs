using System.Runtime.InteropServices;

namespace Stamp;

internal static class Native
{
    public const int AsfwAny = -1;
    public const int WmQueryEndSession = 0x0011;
    public const int WmEndSession = 0x0016;

    // https://learn.microsoft.com/windows/win32/api/winuser/nf-winuser-allowsetforegroundwindow
    // "The calling process must already be able to set the foreground window": so it is called at once, on the server's line.
    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool AllowSetForegroundWindow(int processId);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool SetForegroundWindow(IntPtr window);

    // https://learn.microsoft.com/windows/win32/api/winuser/nf-winuser-shutdownblockreasoncreate
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool ShutdownBlockReasonCreate(IntPtr window, string reason);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool ShutdownBlockReasonDestroy(IntPtr window);
}

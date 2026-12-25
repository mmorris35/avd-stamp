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

    // https://learn.microsoft.com/windows/win32/api/processthreadsapi/nf-processthreadsapi-setprocessshutdownparameters
    // Every process starts at level 0x280. 0x3FF is the highest level an application may take, so Windows asks this app
    // before the server and the run below it. Flags 0: Windows shows its own question when the app does not answer.
    public const uint ShutdownFirst = 0x3FF;

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool SetProcessShutdownParameters(uint level, uint flags);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool GetProcessShutdownParameters(out uint level, out uint flags);
}

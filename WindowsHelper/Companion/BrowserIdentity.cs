using System;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace LocalAIBaseTools;

internal sealed partial class BrowserBridge
{
    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out int id);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern bool GetNamedPipeClientProcessId(SafePipeHandle pipe, out int id);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern nint GetStdHandle(int which);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern bool GetNamedPipeServerProcessId(nint pipe, out int id);

    [DllImport("kernel32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern bool QueryFullProcessImageNameW(SafeProcessHandle process, int flags, StringBuilder path, ref int length);

    [StructLayout(LayoutKind.Sequential)]
    private struct BasicInfo
    {
        public nint ExitStatus, PebAddress, Affinity, Priority, ProcessId, ParentId;
    }

    [DllImport("ntdll.dll", ExactSpelling = true)]
    private static extern int NtQueryInformationProcess(SafeProcessHandle process, int kind, out BasicInfo info, int size, out int returned);

    private static string Executable => Environment.ProcessPath ?? throw new UnauthorizedAccessException();

    private static string Image(Process process)
    {
        int size = 32768;
        var name = new StringBuilder(size);
        if (!QueryFullProcessImageNameW(process.SafeHandle, 0, name, ref size) || process.HasExited)
            throw new UnauthorizedAccessException();
        return name.ToString();
    }

    // Keep the process handle open throughout the conversation. A same-user pipe
    // alone does not establish that the other endpoint is this installation.
    private static Process Peer(PipeStream stream)
    {
        bool GetId(out int id) => stream is NamedPipeClientStream
            ? GetNamedPipeServerProcessId(stream.SafePipeHandle, out id)
            : GetNamedPipeClientProcessId(stream.SafePipeHandle, out id);
        if (!GetId(out int peerId) || peerId <= 0) throw new UnauthorizedAccessException();
        var peer = Process.GetProcessById(peerId);
        try
        {
            using var process = Process.GetCurrentProcess();
            if (peer.SessionId != process.SessionId || !Executable.Equals(Image(peer), StringComparison.OrdinalIgnoreCase)
                || !GetId(out int confirmed) || confirmed != peerId || peer.HasExited) throw new UnauthorizedAccessException();
            return peer;
        }
        catch { peer.Dispose(); throw; }
    }

    private static Process ParentOf(Process child)
    {
        int size = Marshal.SizeOf<BasicInfo>();
        if (NtQueryInformationProcess(child.SafeHandle, 0, out var info, size, out int returned) != 0 ||
            returned != size || info.ProcessId != child.Id || info.ParentId <= 0 || info.ParentId == child.Id)
            throw new UnauthorizedAccessException();
        var parent = Process.GetProcessById(checked((int)info.ParentId));
        try
        {
            if (parent.SessionId != child.SessionId || parent.StartTime.ToUniversalTime() > child.StartTime.ToUniversalTime() ||
                parent.HasExited || child.HasExited) throw new UnauthorizedAccessException();
            return parent;
        }
        catch { parent.Dispose(); throw; }
    }

    // Chromium's Windows launcher supports both direct EXE launches and a
    // single system cmd.exe intermediary. Never search arbitrary ancestors or
    // trust COMSPEC, an arbitrary shell, or a process name alone.
    private static SourceCompanionBrowser BrowserOf(Process relay)
    {
        using var parent = ParentOf(relay);
        string parentPath = Image(parent);
        bool indirect = string.Equals(parentPath, Path.Combine(Environment.SystemDirectory, "cmd.exe"),
            StringComparison.OrdinalIgnoreCase);
        using var grandparent = indirect ? ParentOf(parent) : null;
        var senderProcess = grandparent ?? parent;
        // Both native messaging pipes must have been created by that exact
        // browser process regardless of how the executable was launched.
        if (relay.Id == Environment.ProcessId &&
            (!GetNamedPipeServerProcessId(GetStdHandle(-10), out int sender) || sender != senderProcess.Id ||
             !GetNamedPipeServerProcessId(GetStdHandle(-11), out int receiver) || receiver != senderProcess.Id))
            throw new UnauthorizedAccessException();
        string path = grandparent == null ? parentPath : Image(grandparent);
        var (browser, relative, publisher) = Path.GetFileName(path).ToLowerInvariant() switch
        {
            "chrome.exe" => (SourceCompanionBrowser.Chrome, @"Google\Chrome\Application\chrome.exe", "Google LLC"),
            "msedge.exe" => (SourceCompanionBrowser.Edge, @"Microsoft\Edge\Application\msedge.exe", "Microsoft Corporation"),
            _ => throw new UnauthorizedAccessException()
        };
        Environment.SpecialFolder[] roots = [Environment.SpecialFolder.ProgramFiles,
            Environment.SpecialFolder.ProgramFilesX86, Environment.SpecialFolder.LocalApplicationData];
        if (!roots.Select(Environment.GetFolderPath).Any(root => Path.IsPathFullyQualified(root)
            && Path.Combine(root, relative).Equals(path, StringComparison.OrdinalIgnoreCase)))
            throw new UnauthorizedAccessException();
        using var file = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read);
        if (!CodexExecutable.SignedBy(file, publisher) || senderProcess.HasExited || parent.HasExited || relay.HasExited)
            throw new UnauthorizedAccessException();
        return browser;
    }
}

using System.Diagnostics;
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;

namespace LocalAIBaseTools;

// Never pass a prompt to a PATH lookup, a shell, a package-manager shim or an
// extension-chosen executable. Check the publisher of the actual trusted signer.
internal static class CodexExecutable
{
    // Let the verified CLI own the entire browser sign-in flow and its credentials.
    // Do not retain login URLs, local callback values, credentials or CLI diagnostics.
    internal static async Task SignInAsync(CancellationToken ct)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
        deadline.CancelAfter(TimeSpan.FromMinutes(5));
        using var login = new Process();
        using (var file = await Task.Run(OpenVerified, deadline.Token))
        {
            var start = new ProcessStartInfo(file.Name)
            {
                WorkingDirectory = Path.GetDirectoryName(file.Name)!,
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardInput = true, RedirectStandardError = true, RedirectStandardOutput = true
            };
            foreach (var key in new[] { "OPENAI_API_KEY", "CODEX_API_KEY", "OPENAI_BASE_URL", "OPENAI_API_BASE" })
                start.Environment.Remove(key);
            start.ArgumentList.Add("login");
            login.StartInfo = start;
            deadline.Token.ThrowIfCancellationRequested();
            if (!login.Start()) throw new InvalidOperationException();
        }
        login.StandardInput.Close();
        try
        {
            await Task.WhenAll(login.StandardError.BaseStream.CopyToAsync(Stream.Null, deadline.Token),
                login.StandardOutput.BaseStream.CopyToAsync(Stream.Null, deadline.Token),
                login.WaitForExitAsync(deadline.Token));
            if (login.ExitCode != 0)
                throw new AIProviderClient.ProviderError("ChatGPT sign-in did not finish. / ChatGPT 登录未完成。");
        }
        finally
        {
            try { if (!login.HasExited) login.Kill(); }
            catch (InvalidOperationException) { }
        }
    }

    public static FileStream OpenVerified()
    {
        if (OperatingSystem.IsWindows())
            foreach (var candidate in Candidates())
            {
                try
                {
                    if (!Path.IsPathFullyQualified(candidate) || candidate.StartsWith(@"\\") || !File.Exists(candidate))
                        continue;
                    var file = File.Open(candidate, FileMode.Open, FileAccess.Read, FileShare.Read);
                    bool accepted = false;
                    try
                    {
                        accepted = SignedBy(file, "OpenAI OpCo, LLC");
                        if (accepted) return file;
                    }
                    finally { if (!accepted) file.Dispose(); }
                }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException or CryptographicException) { }
            }
        throw new AIProviderClient.ProviderError(
            "Install the signed OpenAI Codex CLI on Windows and run codex login. / 请在 Windows 上安装 OpenAI 签名的 Codex CLI 并运行 codex login。");
    }

    private static IEnumerable<string> Candidates()
    {
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        string roaming = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        string programs = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        // Desktop's user-accessible native CLI may be staged here. Never
        // change WindowsApps permissions or copy Store-protected executables.
        yield return Path.Combine(local, "OpenAI", "Codex", "bin", "codex.exe");
        yield return Path.Combine(home, ".local", "bin", "codex.exe");
        yield return Path.Combine(home, ".codex", "bin", "codex.exe");
        yield return Path.Combine(programs, "OpenAI", "Codex", "codex.exe");
        foreach (var app in new[] { "ChatGPT", "Codex" })
        {
            yield return Path.Combine(local, "Programs", app, "resources", "codex.exe");
            yield return Path.Combine(programs, app, "resources", "codex.exe");
        }
        string[] arches = RuntimeInformation.OSArchitecture == Architecture.Arm64 ? ["arm64", "x64"] : ["x64"];
        foreach (var arch in arches)
        {
            string target = (arch == "arm64" ? "aarch64" : "x86_64") + "-pc-windows-msvc";
            foreach (var prefix in new[] { Path.Combine(roaming, "npm"), Path.Combine(programs, "nodejs") })
            {
                string npm = Path.Combine(prefix, "node_modules", "@openai", "codex");
                string native = Path.Combine(npm, "node_modules", "@openai", "codex-win32-" + arch);
                foreach (var root in new[] { native, npm })
                    foreach (var folder in new[] { "bin", "codex" })
                        yield return Path.Combine(root, "vendor", target, folder, "codex.exe");
            }
        }
    }

    // WINTRUST_ACTION_GENERIC_VERIFY_V2. Use the verified state rather than a
    // second unverified read of the certificate embedded in a file.
    internal static bool SignedBy(FileStream binary, string publisher)
    {
        if (!OperatingSystem.IsWindows() || string.IsNullOrWhiteSpace(publisher)) return false;
        Guid policy = new("00AAC56B-CD44-11D0-8CC2-00C04FC295EE");
        var info = new TrustFile { Size = Marshal.SizeOf<TrustFile>(), Handle = binary.SafeFileHandle.DangerousGetHandle() };
        var data = new TrustData
        {
            Size = Marshal.SizeOf<TrustData>(),
            UI = 2,
            Choice = 1,
            StateAction = 1,
            Flags = 0x1000, // WTD_CACHE_ONLY_URL_RETRIEVAL, preflight never contacts a server.
            File = Marshal.AllocHGlobal(info.Size)
        };
        try
        {
            info.Path = Marshal.StringToHGlobalUni(binary.Name);
            Marshal.StructureToPtr(info, data.File, false);
            if (WinVerifyTrust(-1, ref policy, ref data) != 0 || data.State == 0) return false;
            nint provider = WTHelperProvDataFromStateData(data.State);
            if (provider == 0) return false;
            nint signer = WTHelperGetProvSignerFromChain(provider, 0, false, 0);
            if (signer == 0) return false;
            nint cert = WTHelperGetProvCertFromChain(signer, 0);
            if (cert == 0) return false;
            var context = Marshal.PtrToStructure<CertPrefix>(cert).Context;
            if (context == 0) return false;
            var leaf = Marshal.PtrToStructure<ContextPrefix>(context);
            if (leaf.Bytes == 0 || leaf.Length is <= 0 or > 65536) return false;
            byte[] raw = new byte[leaf.Length];
            Marshal.Copy(leaf.Bytes, raw, 0, raw.Length);
            using var x509 = X509CertificateLoader.LoadCertificate(raw);
            return x509.GetNameInfo(X509NameType.SimpleName, false) == publisher;
        }
        finally
        {
            data.StateAction = 2;
            if (data.State != 0) WinVerifyTrust(-1, ref policy, ref data);
            Marshal.FreeHGlobal(data.File);
            Marshal.FreeHGlobal(info.Path);
            GC.KeepAlive(binary);
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TrustFile { public int Size; public nint Path, Handle, KnownSubject; }
    [StructLayout(LayoutKind.Sequential)]
    private struct TrustData
    {
        public int Size;
        public nint Callback, Client;
        public int UI, Revocation, Choice;
        public nint File;
        public int StateAction;
        public nint State, Url;
        public int Flags, Context;
        public nint SignatureSettings;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct CertPrefix { public int Size; public nint Context; }
    [StructLayout(LayoutKind.Sequential)]
    private struct ContextPrefix { public int Encoding; public nint Bytes; public int Length; }

    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern int WinVerifyTrust(nint window, ref Guid policy, ref TrustData data);
    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern nint WTHelperProvDataFromStateData(nint state);
    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern nint WTHelperGetProvSignerFromChain(nint provider, uint index, bool countersign, uint counterIndex);
    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern nint WTHelperGetProvCertFromChain(nint signer, uint index);
}

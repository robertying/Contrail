using System;
using System.Diagnostics;
using System.IO;
using System.Text.RegularExpressions;

namespace Contrail;

/// Appends to %LOCALAPPDATA%\Contrail\contrail.log, keeping one previous log once it passes 1 MB.
static class Log {
    public static readonly string Folder =
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Contrail");
    static readonly string LogPath = Path.Combine(Folder, "contrail.log");
    /// Engine output and the crash handlers write from other threads.
    static readonly object Gate = new();

    static readonly Regex HostPattern = new(
        @"(?<![\w.-])(?:(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,63}|\d{1,3}(?:\.\d{1,3}){3}|\[[0-9a-f]*:[0-9a-f:]*\])(?::\d{1,5})?(?![\w.-])",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    /// The line with domain names and IP addresses (except local ones) replaced by "…". Engine output
    /// names the sites being visited (in connection errors); this keeps them out of the log.
    public static string RedactingHosts(string line) => HostPattern.Replace(line, m =>
        m.Value.StartsWith("127.") || m.Value.StartsWith("0.0.0.0") || m.Value.StartsWith("localhost", StringComparison.OrdinalIgnoreCase)
            || m.Value.StartsWith("[::1]") ? m.Value : "…");

    public static void Write(string message) {
        lock (Gate) {
            try {
                Directory.CreateDirectory(Folder);
                var info = new FileInfo(LogPath);
                if (info.Exists && info.Length > 1_000_000) File.Move(LogPath, LogPath + ".1", true);
                File.AppendAllText(LogPath, $"{DateTime.Now:yyyy-MM-dd HH:mm:ss} {message}{Environment.NewLine}");
            } catch { }
        }
    }

    public static void Open() {
        Write("log opened");
        try { Process.Start(new ProcessStartInfo(LogPath) { UseShellExecute = true }); } catch { }
    }
}

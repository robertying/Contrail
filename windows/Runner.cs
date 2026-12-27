using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Threading;
using Microsoft.Win32;

namespace Contrail;

/// Runs the selected server's engine (sslocal for Shadowsocks, Xray for VLESS) and keeps the system proxy
/// in step with it. All public members are used on the UI thread.
sealed class Runner {
    readonly Settings settings;
    readonly Dispatcher ui;
    Process? process;
    /// Bumped on every start and stop, so events from an earlier engine process are ignored.
    int generation;
    bool ready;
    int? proxyPort;       // the port the system proxy was pointed at, if it was
    /// "sslocal" or "xray", for the log and messages.
    volatile string engine = "sslocal";
    volatile string? lastLine, lastError;
    /// Set when the engine reports it's listening; probing the port instead would log an error in sslocal.
    volatile bool listening;
    /// What the running (or starting) engine was started with; see LaunchKey.
    string? runningKey;
    readonly List<DateTime> restarts = new();
    DispatcherTimer? restartTimer;

    static readonly string PidPath = Path.Combine(Log.Folder, "engine.pid");

    public string Status { get; private set; } = "Off";
    public bool Running => ready;
    /// Whether the latest connection check got through the server (null until one has finished).
    public bool? Reachable { get; private set; }
    /// Running and not known to be unreachable: the tray icon shows Contrail as active.
    public bool Active => ready && Reachable != false;
    readonly DispatcherTimer checkTimer = new();
    public event Action? Changed;

    public Runner(Settings settings) {
        this.settings = settings;
        ui = Dispatcher.CurrentDispatcher;
        // Check the connection again on a timer while running (see CheckConnection), when the network
        // changes, and after waking: a timer that came due during sleep fires before the network is back.
        checkTimer.Tick += (_, _) => CheckConnection();
        System.Net.NetworkInformation.NetworkChange.NetworkAddressChanged += (_, _) =>
            ui.BeginInvoke(() => CheckSoon(TimeSpan.FromSeconds(2)));
        SystemEvents.PowerModeChanged += (_, e) => {
            if (e.Mode == PowerModes.Resume) ui.BeginInvoke(() => CheckSoon(TimeSpan.FromSeconds(5)));
        };
    }

    /// Starts the engine for the selected server, unless it is already running (or starting) with
    /// everything the engine uses unchanged; renaming a server, say, doesn't restart it. `force` restarts
    /// anyway (after the rule lists were updated).
    public void Apply(bool force = false) {
        var server = settings.Selected;
        string? key = server == null ? null : LaunchKey(server);
        if (!force && key != null && key == runningKey && process != null) return;
        Restart();
    }

    /// Everything the engine is started with, as one comparable string (the secret only as a hash).
    string LaunchKey(Server s) {
        string raw = Credentials.Get(s.Id) ?? "";
        string secret = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(Encoding.UTF8.GetBytes(s.IsVless ? raw.Trim() : raw)));
        var parts = s.IsVless
            ? new[] { "vless", s.Host.Trim(), $"{s.Port}", s.Flow, s.Sni, s.Fingerprint, s.PublicKey, s.ShortId, s.SpiderX }
            : new[] { "ss", s.Host.Trim(), $"{s.Port}", s.Method, $"{s.PluginEnabled}", s.PluginEnabled ? s.PluginOptions : "" };
        return string.Join('\n', parts.Concat(new[] { secret, $"{settings.LocalPort}", $"{settings.AllowLan}", $"{settings.Routing}",
                                                         Rules.AclPath(settings.Routing), Rules.GeoFolder() }));
    }

    public void Start() {
        // During a restart on the same port the system proxy stays pointed at Contrail, so apps don't
        // briefly go direct; it is restored if the engine can't start, or before the port changes.
        StopProcess(keepProxy: settings.SystemProxy && proxyPort == settings.LocalPort);
        var server = settings.Selected;
        if (server == null) { Fail("No Server Selected"); return; }
        if (server.Host.Trim().Length == 0) { Fail("Couldn't Start: No Server Address"); return; }

        int port = settings.LocalPort;
        string bind = settings.AllowLan ? "0.0.0.0" : "127.0.0.1";
        if (!PortIsFree(bind, port)) {
            Log.Write($"port {port} is in use");
            Fail($"Port {port} Is in Use");
            return;
        }

        string secret = Credentials.Get(server.Id) ?? "";
        if (server.IsVless) secret = secret.Trim();   // a UUID pasted with a stray space or newline
        ProcessStartInfo psi;
        string? config = null;
        if (server.IsVless) {
            if (secret.Length == 0) { Fail($"Couldn't Start: No UUID for {server.DisplayName}"); return; }
            if (server.Sni.Trim().Length == 0 || server.PublicKey.Trim().Length == 0) {
                Fail("Couldn't Start: Missing REALITY Settings");
                return;
            }
            psi = StartInfo(Bundle.XrayPath);
            foreach (var a in new[] { "run", "-c", "stdin:" }) psi.ArgumentList.Add(a);
            // The configuration, with the UUID, goes to Xray on standard input, never on disk.
            psi.RedirectStandardInput = true;
            psi.StandardInputEncoding = new UTF8Encoding(false);
            psi.Environment["XRAY_LOCATION_ASSET"] = Rules.GeoFolder();
            psi.Environment.Remove("SS_SERVER_PASSWORD");
            config = XrayConfig.Build(server, secret, bind, port, settings.Routing);
            engine = "xray";
        } else {
            if (server.NeedsPassword && secret.Length == 0) { Fail($"Couldn't Start: No Password for {server.DisplayName}"); return; }
            psi = StartInfo(Bundle.SslocalPath);
            foreach (var a in new[] { "-b", $"{bind}:{port}", "-U", "-s", server.HostPort, "-m", server.Method })
                psi.ArgumentList.Add(a);
            if (server.PluginEnabled) {
                psi.ArgumentList.Add("--plugin");
                psi.ArgumentList.Add(Bundle.PluginPath);
                psi.ArgumentList.Add("--plugin-opts");
                psi.ArgumentList.Add(PluginLaunchOptions(server.PluginOptions, server.Host.Trim()));
            }
            psi.ArgumentList.Add("--acl");
            psi.ArgumentList.Add(Rules.AclPath(settings.Routing));
            // The password goes to sslocal through its environment, never on the command line or on disk.
            if (server.NeedsPassword) psi.Environment["SS_SERVER_PASSWORD"] = secret;
            else psi.Environment.Remove("SS_SERVER_PASSWORD");
            engine = "sslocal";
        }

        int gen = ++generation;
        runningKey = LaunchKey(server);
        lastLine = lastError = null;
        listening = false;
        var p = new Process { StartInfo = psi, EnableRaisingEvents = true };
        // Lines from an engine that was replaced in the meantime are ignored.
        p.OutputDataReceived += (_, e) => { if (gen == generation) OnLine(e.Data); };
        p.ErrorDataReceived += (_, e) => { if (gen == generation) OnLine(e.Data); };
        p.Exited += (_, _) => ui.InvokeAsync(() => OnExited(gen, p));
        try {
            p.Start();
        } catch (Exception e) {
            Log.Write($"could not start {engine}: {e.Message}");
            p.Dispose();
            Fail($"Couldn't Start: {e.Message}");
            return;
        }
        Job.Assign(p);
        p.BeginOutputReadLine();
        p.BeginErrorReadLine();
        if (config != null) {
            try {
                p.StandardInput.Write(config);
                p.StandardInput.Close();
            } catch (IOException e) {
                Log.Write($"could not pass the configuration to xray: {e.Message}");   // it exited; OnExited reports why
            }
        }
        process = p;
        try { File.WriteAllText(PidPath, p.Id.ToString()); } catch { }
        Log.Write($"{engine} started (pid {p.Id}) for {(server.IsVless ? "VLESS " : "")}{server.HostPort}, {RoutingInfo.Label(settings.Routing)}, listening on {bind}:{port}");
        SetStatus("Starting…");
        _ = WaitUntilReady(gen, p, port);
    }

    static ProcessStartInfo StartInfo(string path) => new(path) {
        UseShellExecute = false,
        CreateNoWindow = true,
        RedirectStandardOutput = true,
        RedirectStandardError = true,
        StandardOutputEncoding = Encoding.UTF8,
        StandardErrorEncoding = Encoding.UTF8,
        WorkingDirectory = Bundle.BinFolder,
    };

    /// The user's plugin options, plus disableAccessLog so v2ray-plugin doesn't log every connection.
    /// Added only to the launch command, never to the saved options or exported links.
    /// With TLS (or QUIC, which uses TLS) but no host, the server's own hostname is used as the host.
    /// v2ray-plugin would otherwise use "cloudfront.com" as the TLS server name, where other clients use
    /// the server address.
    static string PluginLaunchOptions(string options, string serverHost) {
        var parsed = PluginOptions.Parse(options);
        if ((parsed.Tls || parsed.Mode == "quic") && parsed.Host.Trim().Length == 0
            && serverHost.Length > 0 && !IPAddress.TryParse(serverHost, out _))
            parsed.Host = serverHost;
        string opts = parsed.ToString();
        bool hasKey = opts.Split(';').Any(o => o.Split('=')[0].Trim() == "disableAccessLog");
        if (hasKey) return opts;
        return opts.Length == 0 ? "disableAccessLog" : opts.TrimEnd(';') + ";disableAccessLog";
    }

    public void Stop() {
        bool wasActive = process != null || ready;
        StopProcess();
        restarts.Clear();
        if (wasActive) Log.Write($"{engine} stopped");
        SetStatus("Off");
    }

    public void Restart() {
        restarts.Clear();
        Start();
    }

    /// Applies or clears the system proxy after the setting changed.
    public void SystemProxyChanged() {
        if (ready && settings.SystemProxy) ApplyProxy();
        else ClearProxy();
    }

    void StopProcess(bool keepProxy = false) {
        generation++;
        restartTimer?.Stop();
        restartTimer = null;
        ready = false;
        runningKey = null;
        Reachable = null;
        checkTimer.Stop();
        if (!keepProxy) ClearProxy();
        if (process is Process p) {
            process = null;
            try {
                if (!p.HasExited) {
                    p.Kill(entireProcessTree: true);
                    p.WaitForExit(2000);
                }
            } catch (Exception e) { Log.Write($"could not stop {engine}: {e.Message}"); }
            p.Dispose();
            Bundle.KillStrayPlugins();
        }
        try { File.Delete(PidPath); } catch { }
    }

    async Task WaitUntilReady(int gen, Process p, int port) {
        // Loading a large rule list takes a moment.
        var deadline = DateTime.UtcNow.AddSeconds(10);
        while (DateTime.UtcNow < deadline) {
            if (gen != generation || HasExited(p)) return;   // OnExited reports it
            if (listening) {
                await ui.InvokeAsync(() => OnReady(gen));
                return;
            }
            await Task.Delay(100);
        }
        await ui.InvokeAsync(() => {
            if (gen != generation) return;
            Log.Write($"{engine} didn't start listening on port {port} within 10 seconds");
            StopProcess();
            SetStatus($"Couldn't Start: Not Listening on Port {port}");
        });
    }

    /// Whether something accepts connections on the local port, waiting at most `ms` milliseconds.
    static async Task<bool> CanConnect(int port, int ms) {
        using var timeout = new CancellationTokenSource(ms);
        using var client = new TcpClient();
        try {
            // Not resumed on the UI thread: PortIsFree waits for this synchronously there.
            await client.ConnectAsync(IPAddress.Loopback, port, timeout.Token).ConfigureAwait(false);
            return client.Connected;
        } catch (Exception e) when (e is SocketException or OperationCanceledException) {
            return false;
        }
    }

    static bool HasExited(Process p) {
        try { return p.HasExited; } catch { return true; }
    }

    void OnReady(int gen) {
        if (gen != generation) return;
        ready = true;
        Log.Write($"{engine} is ready");
        if (settings.SystemProxy) ApplyProxy();
        SetStatus("Connecting…");
        CheckConnection();
    }

    /// Runs the next connection check after `delay`, replacing the scheduled one.
    void CheckSoon(TimeSpan delay) {
        if (!ready) return;
        checkTimer.Stop();
        checkTimer.Interval = delay;
        checkTimer.Start();
    }

    /// Checks that traffic gets through the server, then schedules the next check. The previous
    /// result stays shown while it runs.
    async void CheckConnection() {
        checkTimer.Stop();
        if (!ready) return;
        int gen = generation;
        int? ms;
        try {
            ms = await ConnectionCheck.Run(settings.LocalPort);
        } catch (Exception e) {
            Log.Write($"connection check failed: {e.Message}");
            ms = null;
        }
        if (gen != generation || !ready) return;
        bool reachable = ms != null;
        if (Reachable != reachable) Log.Write(reachable ? $"server reachable ({ms} ms)" : "server not reachable");
        Reachable = reachable;
        SetStatus(ms is int m ? $"Connected · {m} ms" : "Can't Reach Server");
        // Every 5 minutes, or after 30 seconds following a failure: one often comes from the network
        // settling (after waking or switching networks) and shouldn't stay shown for long.
        CheckSoon(reachable ? TimeSpan.FromMinutes(5) : TimeSpan.FromSeconds(30));
    }

    void OnExited(int gen, Process p) {
        if (gen != generation) return;   // stopped on purpose, or replaced
        int code = -1;
        try { code = p.ExitCode; } catch { }
        // A v2ray-plugin that outlived sslocal holds the output pipe open; end it, then give the last
        // output lines a moment to arrive before reading them.
        Bundle.KillStrayPlugins();
        try { p.WaitForExit(500); } catch { }
        process = null;
        p.Dispose();
        try { File.Delete(PidPath); } catch { }
        bool wasReady = ready;
        ready = false;
        runningKey = null;
        Reachable = null;
        checkTimer.Stop();
        string reason = lastError ?? lastLine ?? $"{engine} exited with code {code}";
        Log.Write($"{engine} exited with code {code}");

        if (!wasReady) { Fail($"Couldn't Start: {reason}"); return; }

        var now = DateTime.UtcNow;
        restarts.RemoveAll(t => now - t > TimeSpan.FromMinutes(5));
        if (restarts.Count >= 3) {
            Log.Write($"{engine} stopped 3 times in 5 minutes; not restarting");
            Fail($"Stopped: {reason}");
            return;
        }
        restarts.Add(now);
        SetStatus("Starting…");
        int waitingGen = ++generation;
        restartTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
        restartTimer.Tick += (_, _) => {
            restartTimer?.Stop();
            restartTimer = null;
            if (waitingGen != generation) return;
            Log.Write($"restarting {engine}");
            Start();
        };
        restartTimer.Start();
    }

    static readonly Regex SslocalPrefix = new(@"^\d{4}-\d{2}-\d{2}T\S+\s+(TRACE|DEBUG|INFO|WARN|ERROR)\s+", RegexOptions.Compiled);
    static readonly Regex PluginPrefix = new(@"^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}(\.\d+)?\s+", RegexOptions.Compiled);

    /// Logs a line of engine (or v2ray-plugin) output and remembers it as the likely reason if it exits.
    void OnLine(string? line) {
        if (string.IsNullOrWhiteSpace(line)) return;
        // sslocal: "… shadowsocks socks TCP listening on 127.0.0.1:1080"; Xray: "… core: Xray 26.12.22 started".
        if (line.Contains("TCP listening on") || (line.Contains("core: Xray") && line.Contains("started"))) {
            listening = true;
            // Errors before the engine was ready (such as a DNS setup warning) don't explain a later exit.
            lastError = null;
        }
        line = Log.RedactingHosts(line);
        Log.Write($"[{engine}] " + line);
        var m = SslocalPrefix.Match(line);
        string message = (m.Success ? line[m.Length..] : PluginPrefix.Replace(line, "")).Trim();
        if (message.Length == 0) return;
        if (message.Length > 100) message = message[..99] + "…";
        lastLine = message;
        if ((m.Success && m.Groups[1].Value == "ERROR") || line.Contains("panicked") || line.Contains("[Error]") ||
            line.Contains("Failed to start"))
            lastError = message;
    }

    void ApplyProxy() {
        int port = settings.LocalPort;
        if (proxyPort == port) return;
        ClearProxy();
        SystemProxy.Set(port);
        proxyPort = port;
    }

    void ClearProxy() {
        if (proxyPort is int port) {
            SystemProxy.ClearIfOurs(port);
            proxyPort = null;
        }
    }

    /// The engine isn't running (and won't be retried): restore the system proxy and show why.
    void Fail(string status) {
        ClearProxy();
        SetStatus(status);
    }

    void SetStatus(string status) {
        Status = status;
        Changed?.Invoke();
    }

    static bool PortIsFree(string bind, int port) {
        // Something already answering on the port (on any address) means the engine can't have it.
        if (CanConnect(port, 200).GetAwaiter().GetResult()) return false;
        try {
            // Not exclusive: an exclusive bind can be refused while the previous engine's closed connections
            // linger on the port, although the engine itself (which binds normally) would succeed.
            var listener = new TcpListener(IPAddress.Parse(bind), port);
            listener.Start();
            listener.Stop();
            return true;
        } catch (SocketException) {
            return false;
        }
    }

    /// At launch: ends an sslocal or Xray left running by an earlier copy of the app, and clears a system
    /// proxy it left pointing at the local port.
    public static void CleanUpLeftovers(int port) {
        try {
            if (File.Exists(PidPath) && int.TryParse(File.ReadAllText(PidPath).Trim(), out int pid)) {
                using var p = Process.GetProcessById(pid);
                string? path = p.MainModule?.FileName;
                if (string.Equals(path, Bundle.SslocalPath, StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(path, Bundle.XrayPath, StringComparison.OrdinalIgnoreCase)) {
                    p.Kill(entireProcessTree: true);
                    p.WaitForExit(2000);
                    Log.Write($"ended a leftover {Path.GetFileNameWithoutExtension(path)} (pid {pid})");
                }
            }
        } catch (ArgumentException) {
            // No such process any more.
        } catch (Exception e) {
            Log.Write($"could not check for a leftover engine: {e.Message}");
        }
        try { File.Delete(PidPath); } catch { }
        // Only one copy of the app runs, so any engine from our bin folder is left over.
        Bundle.KillStrayEngines();
        // After a crash the snapshot knows which port the proxy pointed at, even if the setting changed since.
        SystemProxy.ClearIfOurs(SystemProxy.SnapshotPort ?? port);
    }
}

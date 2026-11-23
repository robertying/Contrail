using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;

namespace Contrail;

/// Starts Contrail: one copy per user, the proxy engine, the tray icon, and the Settings window on demand.
/// There is no main window; it runs until Quit Contrail in the tray menu.
public partial class App : Application {
    const string InstanceName = @"Local\io.ruiying.Contrail";

    Mutex? instance;
    EventWaitHandle? showRequest;
    Controller controller = null!;
    Tray tray = null!;
    SettingsWindow? window;
    bool quitting;

    protected override void OnStartup(StartupEventArgs e) {
        base.OnStartup(e);

        // Leave a trace in the log if the app dies or Windows ends the session. If the app is about to die, put
        // the system proxy back first: the job object ends the engine with it, and a proxy left pointing at
        // the dead port would cut the computer off until Contrail runs again.
        AppDomain.CurrentDomain.UnhandledException += (_, a) => {
            Log.Write($"crash (unhandled exception, terminating={a.IsTerminating}): {a.ExceptionObject}");
            if (a.IsTerminating) RestoreProxyAfterCrash();
        };
        // An exception on the UI thread is logged and the app carries on; most come from one action and
        // leave the rest working.
        DispatcherUnhandledException += (_, a) => {
            Log.Write($"error on the UI thread: {a.Exception}");
            a.Handled = true;
        };
        TaskScheduler.UnobservedTaskException += (_, a) => Log.Write($"unobserved task exception: {a.Exception}");
        Log.Write($"starting Contrail {Bundle.AppVersion} ({Bundle.BuildNumber}) (shadowsocks-rust {Bundle.ShadowsocksRustVersion}, " +
                  $"v2ray-plugin {Bundle.V2rayPluginVersion}, Xray {Bundle.XrayVersion}) {(e.Args.Contains("--startup") ? "at login" : "by hand")} from {Environment.ProcessPath}");

        // One copy at a time. Opening it again brings up the running copy's Settings window.
        instance = new Mutex(true, InstanceName, out bool first);
        showRequest = new EventWaitHandle(false, EventResetMode.AutoReset, InstanceName + ".Show");
        if (!first) {
            Log.Write("another copy is already running; asking it to show Settings");
            // This copy was just started by the user, so it may bring a window to the front; pass that on.
            Native.AllowSetForegroundWindow(Native.ASFW_ANY);
            showRequest.Set();
            Shutdown();
            return;
        }
        ThreadPool.RegisterWaitForSingleObject(showRequest,
            (_, _) => Dispatcher.BeginInvoke(() => ShowSettings(null)), null, Timeout.Infinite, false);

        var settings = Settings.Load();
        Settings.RefreshStartupPath();
        // A previous copy that crashed may have left sslocal or Xray running or the system proxy pointing at it.
        Runner.CleanUpLeftovers(settings.LocalPort);
        Bundle.Extract();

        controller = new Controller(settings) { ShowServers = ShowSettings };
        tray = new Tray(controller, ShowSettings, Quit);
        // Don't leave the system proxy pointing at a port nothing listens on after sign-out or shutdown.
        SessionEnding += (_, a) => {
            Log.Write($"session ending ({a.ReasonSessionEnding})");
            controller.Shutdown();
        };
        controller.Launch();

        // Started by hand rather than at login (--startup), or nothing set up yet: show Settings, since
        // Windows often hides new tray icons in the overflow area.
        if (!e.Args.Contains("--startup") || settings.Servers.Count == 0) ShowSettings(null);
    }

    void RestoreProxyAfterCrash() {
        try { SystemProxy.ClearIfOurs(SystemProxy.SnapshotPort ?? controller?.Settings.LocalPort ?? 1080); } catch { }
    }

    void ShowSettings(Guid? server) {
        if (quitting) return;
        if (window == null) {
            window = new SettingsWindow(controller);
            window.Closed += (_, _) => window = null;
            window.Show();
        }
        if (server != null || controller.Settings.Servers.Count == 0) window.ShowServers(server);
        if (window.WindowState == WindowState.Minimized) window.WindowState = WindowState.Normal;
        window.Activate();
    }

    void Quit() {
        if (quitting) return;
        quitting = true;
        Log.Write("quit");
        window?.Close();
        controller.Shutdown();
        tray.Dispose();
        Shutdown();
    }

    protected override void OnExit(ExitEventArgs e) {
        Log.Write($"exit (code {e.ApplicationExitCode})");
        instance?.Dispose();
        base.OnExit(e);
    }
}

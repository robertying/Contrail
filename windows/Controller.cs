using System;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Threading;

namespace Contrail;

/// What the tray menu and the Settings window change: settings, the running engine and the rule lists.
/// Used on the UI thread only.
sealed class Controller {
    public readonly Settings Settings;
    public readonly Runner Runner;
    /// Raised after anything shown in the menu or Settings changes (status, servers, rule lists).
    public event Action? Changed;
    /// Asks the app to show Settings → Servers, with this server selected if given.
    public Action<Guid?> ShowServers = _ => { };

    readonly DispatcherTimer saveTimer = new() { Interval = TimeSpan.FromMilliseconds(400) };
    readonly DispatcherTimer ruleTimer = new() { Interval = TimeSpan.FromHours(6) };

    public Controller(Settings settings) {
        Settings = settings;
        Runner = new Runner(settings);
        Runner.Changed += () => Changed?.Invoke();
        saveTimer.Tick += (_, _) => FlushSave();
        ruleTimer.Tick += (_, _) => UpdateRulesIfDue();
    }

    public string Status => Runner.Status;
    public string RulesStatus => Rules.Status(Settings, t => $"Updated {t:d}");

    public void Launch() {
        if (Settings.Enabled) Runner.Start();
        ruleTimer.Start();
        UpdateRulesIfDue();
    }

    public void Shutdown() {
        FlushSave();
        Runner.Stop();
    }

    // MARK: Menu actions

    public void SetEnabled(bool on) {
        if (on && Settings.Servers.Count == 0) { ShowServers(null); return; }
        Settings.Enabled = on;
        if (on && Settings.Selected == null) Settings.SelectedServer = Settings.Servers[0].Id;
        Save();
        Log.Write(on ? "turned on" : "turned off");
        if (on) Runner.Apply(); else Runner.Stop();
    }

    public void Select(Guid id) {
        if (Settings.SelectedServer == id) return;
        Settings.SelectedServer = id;
        Save();
        if (Settings.Enabled) Runner.Apply(); else Changed?.Invoke();
    }

    public void SetRouting(Routing routing) {
        if (Settings.Routing == routing) return;
        Settings.Routing = routing;
        Save();
        if (Settings.Enabled) Runner.Apply(); else Changed?.Invoke();
    }

    public void SetSystemProxy(bool on) {
        Settings.SystemProxy = on;
        Save();
        Runner.SystemProxyChanged();
        Changed?.Invoke();
    }

    public async void UpdateRules() {
        if (Rules.Updating) return;
        Rules.Updating = true;
        Changed?.Invoke();   // shows "Updating…"
        try {
            // Right after launch the engine may still be starting; give it a moment so the download can go through it.
            for (int i = 0; i < 30 && Settings.Enabled && !Runner.Running && Runner.Status == "Starting…"; i++)
                await Task.Delay(500);
            var result = await Rules.Update(Settings, Runner.Running ? Settings.LocalPort : null);
            // The engines read the data at startup, so restart only if the running engine's data changed
            // (open connections drop on a restart).
            if (Settings.Enabled && Settings.Selected is Server server) {
                bool affected = server.IsVless ? result.GeoChanged : result.ChangedLists.Contains(RoutingInfo.AclName(Settings.Routing));
                if (affected) Runner.Apply(force: true);
            }
        } catch (Exception e) {
            Log.Write($"rule update failed: {e.Message}");
        } finally {
            Rules.Updating = false;
            Changed?.Invoke();
        }
    }

    void UpdateRulesIfDue() {
        if (Rules.Due(Settings)) UpdateRules();
    }

    public string TerminalProxyCommand {
        get {
            int p = Settings.LocalPort;
            return $"$env:HTTPS_PROXY=\"http://127.0.0.1:{p}\"; $env:HTTP_PROXY=\"http://127.0.0.1:{p}\"; $env:ALL_PROXY=\"socks5h://127.0.0.1:{p}\"";
        }
    }

    // MARK: Servers

    public Server AddServer() {
        var server = new Server();
        Settings.Servers.Add(server);
        Settings.SelectedServer ??= server.Id;
        Save();
        Changed?.Invoke();
        return server;
    }

    public void RemoveServer(Guid id) {
        int index = Settings.Servers.FindIndex(s => s.Id == id);
        if (index < 0) return;
        Settings.Servers.RemoveAt(index);
        Credentials.Delete(id);
        bool wasSelected = Settings.SelectedServer == id;
        if (wasSelected) Settings.SelectedServer = Settings.Servers.FirstOrDefault()?.Id;
        Save();
        if (wasSelected && Settings.Enabled) {
            Runner.Apply();   // with no server left, shows "No Server Selected"
        } else Changed?.Invoke();
    }

    /// After a server's fields (or password) changed in Settings: saves them. The engine picks the change up
    /// when the edit is finished (CommitEdits), not per keystroke.
    public void ServerEdited() {
        ScheduleSave();
        Changed?.Invoke();
    }

    /// Raised when edits in progress in Settings should be finished, e.g. as the tray menu opens.
    public event Action? FinishEditingRequested;
    public void FinishEditing() => FinishEditingRequested?.Invoke();

    /// Applies finished edits; restarts the engine only if something it uses changed.
    public void CommitEdits() {
        if (Settings.Enabled) Runner.Apply();
    }

    /// After the local port or LAN setting changed (the port field applies on Return or when left).
    public void LocalProxyEdited() {
        Save();
        if (Settings.Enabled) Runner.Apply();
        Changed?.Invoke();
    }

    public void SettingEdited() {
        Save();
        Changed?.Invoke();
    }

    /// Adds the servers from the ss:// and vless:// links on the clipboard, then shows them in Settings.
    public void ImportFromClipboard() {
        string text = "";
        try { if (Clipboard.ContainsText()) text = Clipboard.GetText(); } catch (Exception e) { Log.Write($"could not read the clipboard: {e.Message}"); }
        var links = ServerLinks.ParseAll(text, out var skipped);
        if (links.Count == 0) {
            if (skipped.VlessSettings.Count > 0)
                MessageBox.Show($"These links use {string.Join(", ", skipped.VlessSettings)}. Only VLESS with REALITY over TCP is supported.",
                                "Unsupported VLESS Settings", MessageBoxButton.OK, MessageBoxImage.Information);
            else if (skipped.Plugins.Count > 0)
                MessageBox.Show($"These links use {string.Join(", ", skipped.Plugins)}. Only v2ray-plugin is included.",
                                "Unsupported Plugin", MessageBoxButton.OK, MessageBoxImage.Information);
            else if (skipped.Methods.Count > 0)
                MessageBox.Show($"These links use {string.Join(", ", skipped.Methods)}, which isn't offered.",
                                "Unsupported Encryption", MessageBoxButton.OK, MessageBoxImage.Information);
            else if (skipped.Invalid > 0)
                MessageBox.Show("The links on the clipboard are incomplete or in a format Contrail doesn't recognize. " +
                                "VLESS links need the REALITY server name and public key.",
                                "Couldn't Read These Links", MessageBoxButton.OK, MessageBoxImage.Information);
            else
                MessageBox.Show("Copy one or more ss:// or vless:// links, then try again.",
                                "No Server Links Found", MessageBoxButton.OK, MessageBoxImage.Information);
            return;
        }

        Guid? first = null;
        int added = 0;
        var existing = Settings.Servers.Select(s => (Server: s, Secret: Credentials.Get(s.Id) ?? "")).ToList();
        foreach (var link in links) {
            var match = existing.FirstOrDefault(e => ServerLinks.SameServer(e.Server, e.Secret, link.Server, link.Secret));
            if (match.Server != null) { first ??= match.Server.Id; continue; }
            Settings.Servers.Add(link.Server);
            if (!Credentials.Set(link.Server.Id, link.Secret))
                Log.Write("could not save the imported server's password or UUID");
            existing.Add((link.Server, link.Secret));
            first ??= link.Server.Id;
            added++;
        }
        if (added == 0) {
            // Everything on the clipboard is already in the list, as the Mac app reports it.
            MessageBox.Show("The servers on the clipboard are already in the list.", "Already Added",
                            MessageBoxButton.OK, MessageBoxImage.Information);
            return;
        }
        int unsupported = skipped.Plugins.Count + skipped.VlessSettings.Count + skipped.Methods.Count;
        Log.Write($"imported {added} server(s) from the clipboard ({links.Count - added} already present, " +
                  $"{unsupported} unsupported kind(s), {skipped.Invalid} unreadable)");
        if (Settings.SelectedServer == null && first != null) Settings.SelectedServer = first;
        Save();
        Changed?.Invoke();
        ShowServers(first);
    }

    public string? LinkFor(Server server) {
        string secret = server.NeedsPassword ? Credentials.Get(server.Id) ?? "" : "";
        return ServerLinks.Make(server, secret);
    }

    // MARK: Saving

    void Save() {
        saveTimer.Stop();
        Settings.Clamp();
        Settings.Save();
    }

    void ScheduleSave() {
        saveTimer.Stop();
        saveTimer.Start();
    }

    void FlushSave() {
        if (!saveTimer.IsEnabled) return;
        Save();
    }
}

using System;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;

namespace Contrail;

/// The Settings window, laid out like the macOS app's. Every change is saved and applied immediately;
/// there is no OK or Apply button.
public partial class SettingsWindow : Window {
    readonly Controller controller;
    Settings S => controller.Settings;
    Server? editing;
    bool loading;
    bool passwordDirty;
    Guid[] shownIds = Array.Empty<Guid>();
    readonly DispatcherTimer copiedTimer = new() { Interval = TimeSpan.FromSeconds(2) };

    internal SettingsWindow(Controller controller) {
        this.controller = controller;
        InitializeComponent();

        AddButton.Content = Glyph(IconFont.Add);
        RemoveButton.Content = Glyph(IconFont.Remove);
        MethodBox.ItemsSource = Server.Methods;
        BuildServerMenu();
        FlowBox.ItemsSource = Server.Flows.Select(FlowLabel).ToArray();
        VersionText.Text = $"Contrail {Bundle.AppVersion} ({Bundle.BuildNumber})\nshadowsocks-rust {Bundle.ShadowsocksRustVersion} · " +
                           $"v2ray-plugin {Bundle.V2rayPluginVersion} · Xray {Bundle.XrayVersion}";

        // Servers
        ServerList.SelectionChanged += (_, _) => { if (!loading) Edit(ServerList.SelectedItem as Server); };
        AddButton.Click += (_, _) => AddServer();
        EmptyAddButton.Click += (_, _) => AddServer();
        RemoveButton.Click += (_, _) => RemoveServer();
        ImportButton.Click += (_, _) => Import();
        EmptyImportButton.Click += (_, _) => Import();
        CopyLinkButton.Click += (_, _) => CopyLink();
        copiedTimer.Tick += (_, _) => { copiedTimer.Stop(); CopiedText.Visibility = Visibility.Collapsed; };

        ShadowsocksOption.Checked += (_, _) => EditField(s => s.Protocol = Protocol.Shadowsocks, refreshList: true);
        VlessOption.Checked += (_, _) => EditField(s => s.Protocol = Protocol.Vless, refreshList: true);
        NameBox.TextChanged += (_, _) => EditField(s => s.Name = NameBox.Text, refreshList: true);
        HostBox.TextChanged += (_, _) => EditField(s => s.Host = HostBox.Text.Trim(), refreshList: true);
        PortField.ValueChanged += v => EditField(s => s.Port = (int)v, refreshList: true);
        MethodBox.SelectionChanged += (_, _) => EditField(s => s.Method = MethodBox.SelectedItem as string ?? Server.DefaultMethod);
        PluginBox.Click += (_, _) => EditField(s => s.PluginEnabled = PluginBox.IsChecked == true);
        PluginModeBox.ItemsSource = PluginOptions.Modes.Select(PluginOptions.Title).ToArray();
        PluginModeBox.SelectionChanged += (_, _) => EditPluginOptions();
        PluginTlsBox.Click += (_, _) => EditPluginOptions();
        PluginHostBox.TextChanged += (_, _) => EditPluginOptions();
        PluginPathBox.TextChanged += (_, _) => EditPluginOptions();
        PluginMuxBox.Click += (_, _) => EditPluginOptions();
        PluginOtherBox.TextChanged += (_, _) => EditPluginOptions();
        SniBox.TextChanged += (_, _) => EditField(s => s.Sni = SniBox.Text.Trim());
        PublicKeyBox.TextChanged += (_, _) => EditField(s => s.PublicKey = PublicKeyBox.Text.Trim());
        ShortIdBox.TextChanged += (_, _) => EditField(s => s.ShortId = ShortIdBox.Text.Trim());
        SpiderXBox.TextChanged += (_, _) => EditField(s => s.SpiderX = SpiderXBox.Text.Trim());
        FingerprintBox.SelectionChanged += (_, _) => EditField(s => s.Fingerprint = FingerprintBox.SelectedItem as string ?? Server.DefaultFingerprint);
        FlowBox.SelectionChanged += (_, _) => EditField(s => s.Flow = FlowValue(FlowBox.SelectedItem as string));
        PasswordField.PasswordChanged += (_, _) => { if (!loading) passwordDirty = true; };
        PasswordField.LostKeyboardFocus += (_, _) => SavePassword();
        // Every change (typed, picked, or toggled) is saved as it's made, but the running engine only picks
        // changes up when Enter is pressed or the editor is left: focus leaves it (moving between its fields
        // doesn't count), another server or the General tab is shown, or the window closes. So a
        // half-entered server is never tried.
        Editor.IsKeyboardFocusWithinChanged += (_, e) => { if (e.NewValue is false) FinishEditing(); };
        Editor.PreviewKeyDown += (_, e) => {
            // After the key is handled, so a number field has stored its value first.
            if (e.Key == Key.Enter && e.OriginalSource is TextBox or PasswordBox) Dispatcher.BeginInvoke(FinishEditing);
        };
        Tabs.SelectionChanged += (_, e) => {
            // SelectionChanged also bubbles up from the pickers inside the tabs.
            if (e.OriginalSource == Tabs && e.RemovedItems.Contains(ServersTab)) FinishEditing();
        };
        foreach (var (box, hint) in new[] { (NameBox, NameHint), (HostBox, HostHint), (PluginHostBox, PluginHostHint),
                                            (PluginPathBox, PluginPathHint), (PluginOtherBox, PluginOtherHint),
                                            (SniBox, SniHint), (ShortIdBox, ShortIdHint), (SpiderXBox, SpiderXHint) })
            box.TextChanged += (_, _) => hint.Visibility = box.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;

        // General
        LocalPortField.ValueChanged += v => ChangeGeneral(() => S.LocalPort = (int)v, localProxy: true);
        LanBox.Click += (_, _) => ChangeGeneral(() => S.AllowLan = LanBox.IsChecked == true, localProxy: true);
        SystemProxyBox.Click += (_, _) => { if (!loading) controller.SetSystemProxy(SystemProxyBox.IsChecked == true); };
        AutoUpdateBox.Click += (_, _) => ChangeGeneral(() => S.AutoUpdateRules = AutoUpdateBox.IsChecked == true);
        UpdateNowButton.Click += (_, _) => controller.UpdateRules();
        LoginBox.Click += (_, _) => {
            try { Settings.LaunchAtLogin = LoginBox.IsChecked == true; } catch (Exception e) { Log.Write($"could not change launch at login: {e.Message}"); }
            controller.SettingEdited();
        };

        controller.Changed += Refresh;
        Closing += (_, _) => { PortField.Commit(); LocalPortField.Commit(); FinishEditing(); };
        Closed += (_, _) => controller.Changed -= Refresh;
        controller.FinishEditingRequested += FinishEditing;
        Closed += (_, _) => controller.FinishEditingRequested -= FinishEditing;

        loading = true;
        LocalPortField.Value = S.LocalPort;
        loading = false;
        ReloadList(S.SelectedServer ?? S.Servers.FirstOrDefault()?.Id);
        Refresh();
    }

    /// The Flow picker shows "None" for no flow.
    static string FlowLabel(string flow) => flow.Length == 0 ? "None" : flow;
    static string FlowValue(string? label) => label is null or "None" ? "" : label;

    static TextBlock Glyph(string glyph) => new() { Text = glyph, FontFamily = new FontFamily(IconFont.Name), FontSize = 12 };

    /// Shows the Servers tab, with this server selected if given.
    public void ShowServers(Guid? id) {
        Tabs.SelectedItem = ServersTab;
        ReloadList(id ?? editing?.Id);
    }

    // MARK: Servers

    void ReloadList(Guid? select) {
        SavePassword();
        loading = true;
        ServerList.ItemsSource = null;
        ServerList.ItemsSource = S.Servers;
        shownIds = S.Servers.Select(s => s.Id).ToArray();
        var server = S.Servers.FirstOrDefault(s => s.Id == select) ?? S.Servers.FirstOrDefault();
        ServerList.SelectedItem = server;
        loading = false;
        if (server != null) ServerList.ScrollIntoView(server);
        Edit(server);
    }

    void Edit(Server? server) {
        PortField.Commit();
        FinishEditing();
        editing = server;
        bool has = server != null;
        Editor.Visibility = has ? Visibility.Visible : Visibility.Collapsed;
        EmptyState.Visibility = S.Servers.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        RemoveButton.IsEnabled = has;
        if (server == null) return;

        loading = true;
        ShadowsocksOption.IsChecked = !server.IsVless;
        VlessOption.IsChecked = server.IsVless;
        NameBox.Text = server.Name;
        HostBox.Text = server.Host;
        PortField.Value = server.Port;
        PasswordField.Password = Credentials.Get(server.Id) ?? "";
        // A method that isn't one of the usual choices still shows.
        MethodBox.ItemsSource = Server.Methods.Contains(server.Method) ? Server.Methods : Server.Methods.Append(server.Method).ToArray();
        MethodBox.SelectedItem = server.Method;
        PluginBox.IsChecked = server.PluginEnabled;
        var plugin = PluginOptions.Parse(server.PluginOptions);
        // A mode from an imported link that isn't one of the usual choices still shows.
        PluginModeBox.ItemsSource = (PluginOptions.Modes.Contains(plugin.Mode) ? PluginOptions.Modes : PluginOptions.Modes.Append(plugin.Mode))
            .Select(PluginOptions.Title).ToArray();
        PluginModeBox.SelectedItem = PluginOptions.Title(plugin.Mode);
        PluginTlsBox.IsChecked = plugin.Tls;
        PluginHostBox.Text = plugin.Host;
        PluginPathBox.Text = plugin.Path;
        PluginMuxBox.IsChecked = plugin.Mux;
        PluginOtherBox.Text = plugin.Other;
        SniBox.Text = server.Sni;
        PublicKeyBox.Text = server.PublicKey;
        ShortIdBox.Text = server.ShortId;
        SpiderXBox.Text = server.SpiderX;
        // A value from an imported link that isn't one of the usual choices still shows.
        FingerprintBox.ItemsSource = Server.Fingerprints.Contains(server.Fingerprint)
            ? Server.Fingerprints : Server.Fingerprints.Append(server.Fingerprint).ToArray();
        FingerprintBox.SelectedItem = server.Fingerprint;
        FlowBox.ItemsSource = (Server.Flows.Contains(server.Flow) ? Server.Flows : Server.Flows.Append(server.Flow)).Select(FlowLabel).ToArray();
        FlowBox.SelectedItem = FlowLabel(server.Flow);
        passwordDirty = false;
        loading = false;
        UpdateEditorState();
    }

    /// Saves a change to the server being edited. The running engine picks it up when the edit is finished
    /// (see FinishEditing), whether it was typed, picked, or toggled.
    void EditField(Action<Server> apply, bool refreshList = false) {
        if (loading || editing == null) return;
        apply(editing);
        controller.ServerEdited();
        UpdateEditorState();
        if (refreshList) {
            // The list shows each server's name and address; redraw it without losing the selection.
            loading = true;
            var keep = editing;
            ServerList.Items.Refresh();
            ServerList.SelectedItem = keep;
            loading = false;
        }
    }

    /// Writes the plugin fields back into the server's options string. The text boxes keep what was typed.
    void EditPluginOptions() => EditField(s => {
        string title = PluginModeBox.SelectedItem as string ?? "WebSocket";
        s.PluginOptions = new PluginOptions {
            Mode = PluginOptions.Modes.FirstOrDefault(m => PluginOptions.Title(m) == title) ?? title,
            Tls = PluginTlsBox.IsChecked == true,
            Host = PluginHostBox.Text,
            Path = PluginPathBox.Text,
            Mux = PluginMuxBox.IsChecked == true,
            Other = PluginOtherBox.Text,
        }.ToString();
    });

    void UpdateEditorState() {
        if (editing == null) return;
        bool vless = editing.IsVless;
        MethodRows.Visibility = vless ? Visibility.Collapsed : Visibility.Visible;
        PluginSection.Visibility = vless ? Visibility.Collapsed : Visibility.Visible;
        RealitySection.Visibility = vless ? Visibility.Visible : Visibility.Collapsed;
        SecretLabel.Text = vless ? "UUID" : "Password";
        PluginFields.IsEnabled = editing.PluginEnabled;
        PluginFields.Opacity = editing.PluginEnabled ? 1 : 0.5;
        // QUIC always uses TLS.
        bool quic = PluginOptions.Parse(editing.PluginOptions).Mode == "quic";
        if (quic) PluginTlsBox.IsChecked = true;
        PluginTlsBox.IsEnabled = !quic;
        PasswordField.IsEnabled = editing.NeedsPassword;
    }

    /// Applies the finished edits to the running engine; it restarts only if something it uses changed.
    void FinishEditing() {
        // A number typed but not yet confirmed counts too.
        PortField.Commit();
        LocalPortField.Commit();
        SavePassword();
        controller.CommitEdits();
    }

    void SavePassword() {
        if (!passwordDirty || editing == null) return;
        passwordDirty = false;
        if (!Credentials.Set(editing.Id, PasswordField.Password))
            MessageBox.Show(this, $"The {(editing.IsVless ? "UUID" : "password")} couldn't be saved to Windows Credential Manager.",
                            editing.IsVless ? "Couldn't Save UUID" : "Couldn't Save Password",
                            MessageBoxButton.OK, MessageBoxImage.Warning);
        controller.ServerEdited();
    }

    void AddServer() {
        var server = controller.AddServer();
        Tabs.SelectedItem = ServersTab;
        ReloadList(server.Id);
        HostBox.Focus();
    }

    void RemoveServer() {
        if (editing == null) return;
        var answer = MessageBox.Show(this, $"Delete \u201c{editing.DisplayName}\u201d?\n\nIts {(editing.IsVless ? "UUID" : "password")} is removed from Windows Credential Manager.",
                                     "Delete Server", MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No);
        if (answer != MessageBoxResult.Yes) return;
        int index = S.Servers.IndexOf(editing);
        var id = editing.Id;
        passwordDirty = false;
        editing = null;
        controller.RemoveServer(id);
        ReloadList(S.Servers.Count == 0 ? null : S.Servers[Math.Min(index, S.Servers.Count - 1)].Id);
    }

    void Import() {
        SavePassword();
        controller.ImportFromClipboard();   // shows the imported server through App.ShowSettings
    }

    void CopyLink() {
        SavePassword();
        if (editing == null) return;
        if (controller.LinkFor(editing) is string link) {
            Tray.CopySecretText(link);
            CopiedText.Visibility = Visibility.Visible;
            copiedTimer.Stop();
            copiedTimer.Start();
        }
    }

    // MARK: General

    void ChangeGeneral(Action apply, bool localProxy = false) {
        if (loading) return;
        apply();
        if (localProxy) controller.LocalProxyEdited(); else controller.SettingEdited();
    }

    /// Where other devices can connect, and a warning: the proxy has no password.
    string LanNote() {
        var ips = System.Net.NetworkInformation.NetworkInterface.GetAllNetworkInterfaces()
            .Where(n => n.OperationalStatus == System.Net.NetworkInformation.OperationalStatus.Up
                     && n.NetworkInterfaceType is System.Net.NetworkInformation.NetworkInterfaceType.Ethernet
                                               or System.Net.NetworkInformation.NetworkInterfaceType.Wireless80211)
            .SelectMany(n => n.GetIPProperties().UnicastAddresses)
            .Where(a => a.Address.AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork && !a.Address.ToString().StartsWith("169.254."))
            .Select(a => $"{a.Address}:{S.LocalPort}").ToArray();
        string where = ips.Length == 0 ? " Other devices on your network can connect to this computer's IP address."
                                       : $" Other devices on your network can connect to {string.Join(" or ", ips)}.";
        return where + " There's no password, so anyone on the same network can use your server, including on public Wi-Fi.";
    }

    /// Right-click menu on the server list, as on the Mac.
    void BuildServerMenu() {
        var use = new MenuItem { Header = "Use This Server" };
        var copy = new MenuItem { Header = "Copy Link" };
        var delete = new MenuItem { Header = "Delete…" };
        use.Click += (_, _) => { if (editing != null) { FinishEditing(); controller.Select(editing.Id); } };
        copy.Click += (_, _) => CopyLink();
        delete.Click += (_, _) => RemoveServer();
        var menu = new ContextMenu();
        menu.Items.Add(use);
        menu.Items.Add(copy);
        menu.Items.Add(new Separator());
        menu.Items.Add(delete);
        menu.Opened += (_, _) => {
            bool has = editing != null;
            use.IsEnabled = has && S.SelectedServer != editing!.Id;
            copy.IsEnabled = has;
            delete.IsEnabled = has;
        };
        ServerList.ContextMenu = menu;
    }

    /// Keeps up with changes made from the tray menu (or by the app) while the window is open.
    void Refresh() {
        if (!S.Servers.Select(s => s.Id).SequenceEqual(shownIds)) ReloadList(editing?.Id);

        loading = true;
        LanBox.IsChecked = S.AllowLan;
        SystemProxyBox.IsChecked = S.SystemProxy;
        AutoUpdateBox.IsChecked = S.AutoUpdateRules;
        LoginBox.IsChecked = Settings.LaunchAtLogin;
        loading = false;
        RulesText.Text = Rules.Status(S, t => t.ToString("g"));
        UpdateNowButton.IsEnabled = !Rules.Updating;
        LocalNote.Text = "Contrail accepts SOCKS5 and HTTP connections on this port." + (S.AllowLan ? LanNote() : "");
    }
}

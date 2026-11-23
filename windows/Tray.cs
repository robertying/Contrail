using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Forms;
using System.Windows.Threading;
using Microsoft.Win32;

namespace Contrail;

/// Notification area icon and menu, with the same items as the macOS menu bar menu.
/// The menu is a standard Win32 popup menu, so it uses the system's own menu style and follows
/// Windows' light or dark app mode.
sealed class Tray : IDisposable {
    readonly NotifyIcon icon = new();
    readonly NativeWindow owner = new();
    readonly Controller controller;
    readonly Action<Guid?> showSettings;
    readonly Action quit;
    bool shownActive;

    const int CmdToggle = 1, CmdImport = 2, CmdUpdateRules = 3, CmdSystemProxy = 4, CmdCopyCommand = 5,
              CmdSettings = 6, CmdLogin = 7, CmdLog = 8, CmdQuit = 9,
              CmdServerBase = 1000, CmdRoutingBase = 2000;

    public Tray(Controller controller, Action<Guid?> showSettings, Action quit) {
        this.controller = controller;
        this.showSettings = showSettings;
        this.quit = quit;
        owner.CreateHandle(new CreateParams());
        Menus.AllowDarkMode();

        shownActive = controller.Runner.Active;
        icon.Icon = TrayIcon.Render(shownActive);
        icon.MouseUp += (_, e) => {
            if (e.Button == MouseButtons.Left) showSettings(null);
            else if (e.Button == MouseButtons.Right) ShowMenu();
        };
        UpdateTooltip();
        icon.Visible = true;
        controller.Changed += Refresh;

        // Redraw the glyph when the taskbar theme or the display scaling (and so the icon size) may have changed.
        var dispatcher = Dispatcher.CurrentDispatcher;
        SystemEvents.UserPreferenceChanged += (_, e) => {
            if (e.Category is UserPreferenceCategory.General or UserPreferenceCategory.Color or UserPreferenceCategory.VisualStyle)
                dispatcher.BeginInvoke(() => SetIcon(controller.Runner.Active));
        };
    }

    void Refresh() {
        if (controller.Runner.Active != shownActive) SetIcon(controller.Runner.Active);
        UpdateTooltip();
    }

    void SetIcon(bool active) {
        shownActive = active;
        var old = icon.Icon;
        icon.Icon = TrayIcon.Render(active);
        old?.Dispose();
    }

    void UpdateTooltip() {
        string text = $"Contrail: {controller.Status}";
        icon.Text = text.Length > 127 ? text[..126] + "…" : text;   // NotifyIcon's limit
    }

    void ShowMenu() {
        // Opening the menu counts as leaving Settings: apply edits in progress, so the menu shows (and
        // its actions use) the finished server.
        controller.FinishEditing();
        var s = controller.Settings;
        var items = new List<Menus.Item> {
            new(CmdToggle, "Contrail", Checked: s.Enabled),
            new(0, controller.Status, Disabled: true),
            Menus.Item.Separator,
            new(0, "Server", Disabled: true),
        };
        if (s.Servers.Count == 0) items.Add(new(0, "No Servers", Disabled: true));
        for (int i = 0; i < s.Servers.Count; i++)
            items.Add(new(CmdServerBase + i, s.Servers[i].DisplayName, Checked: s.Servers[i].Id == s.SelectedServer, Radio: true));
        items.Add(new(CmdImport, "Import from Clipboard"));
        items.Add(Menus.Item.Separator);
        items.Add(new(0, "Routing", Disabled: true));
        for (int i = 0; i < RoutingInfo.All.Length; i++)
            items.Add(new(CmdRoutingBase + i, RoutingInfo.Label(RoutingInfo.All[i]), Checked: s.Routing == RoutingInfo.All[i], Radio: true));
        items.AddRange(new Menus.Item[] {
            new(CmdUpdateRules, "Update Rule Lists", Disabled: Rules.Updating),
            new(0, controller.RulesStatus, Disabled: true),
            Menus.Item.Separator,
            new(CmdSystemProxy, "Set as System Proxy", Checked: s.SystemProxy),
            new(CmdCopyCommand, "Copy Terminal Proxy Command"),
            Menus.Item.Separator,
            new(CmdSettings, "Settings…"),
            new(CmdLogin, "Launch at Login", Checked: Settings.LaunchAtLogin),
            new(CmdLog, "Open Log"),
            Menus.Item.Separator,
            new(CmdQuit, "Quit Contrail"),
        });

        int command = Menus.Show(owner.Handle, items);
        // The list may have changed while the menu was open (Settings edits it too).
        if (command >= CmdServerBase && command < CmdServerBase + s.Servers.Count) {
            controller.Select(s.Servers[command - CmdServerBase].Id);
            return;
        }
        if (command >= CmdRoutingBase && command < CmdRoutingBase + RoutingInfo.All.Length) {
            controller.SetRouting(RoutingInfo.All[command - CmdRoutingBase]);
            return;
        }
        switch (command) {
            case CmdToggle: controller.SetEnabled(!s.Enabled); break;
            case CmdImport: controller.ImportFromClipboard(); break;
            case CmdUpdateRules: controller.UpdateRules(); break;
            case CmdSystemProxy: controller.SetSystemProxy(!s.SystemProxy); break;
            case CmdCopyCommand: CopyText(controller.TerminalProxyCommand); break;
            case CmdSettings: showSettings(null); break;
            case CmdLogin:
                try { Settings.LaunchAtLogin = !Settings.LaunchAtLogin; } catch (Exception e) { Log.Write($"could not change launch at login: {e.Message}"); }
                controller.SettingEdited();
                break;
            case CmdLog: Log.Open(); break;
            case CmdQuit: quit(); break;
        }
    }

    public static void CopyText(string text) => Copy(new System.Windows.DataObject(System.Windows.DataFormats.UnicodeText, text));

    /// Copies text that contains a password or UUID, marked so that clipboard history (Win+V), cloud
    /// clipboard sync, and clipboard monitors leave it out.
    public static void CopySecretText(string text) {
        var data = new System.Windows.DataObject(System.Windows.DataFormats.UnicodeText, text);
        static System.IO.MemoryStream Dword(int value) => new(BitConverter.GetBytes(value));
        data.SetData("ExcludeClipboardContentFromMonitorProcessing", Dword(0));
        data.SetData("CanIncludeInClipboardHistory", Dword(0));
        data.SetData("CanUploadToCloudClipboard", Dword(0));
        Copy(data);
    }

    /// The clipboard can be briefly locked by another app; try a few times.
    static void Copy(System.Windows.DataObject data) {
        for (int attempt = 0; attempt < 5; attempt++) {
            try { System.Windows.Clipboard.SetDataObject(data, true); return; } catch (System.Runtime.InteropServices.COMException) { System.Threading.Thread.Sleep(50); }
        }
        Log.Write("could not copy to the clipboard");
    }

    public void Dispose() {
        controller.Changed -= Refresh;
        icon.Visible = false;
        icon.Dispose();
        owner.DestroyHandle();
    }
}

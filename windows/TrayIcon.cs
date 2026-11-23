using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Windows.Forms;
using Microsoft.Win32;

namespace Contrail;

/// The notification area glyph: the app icon's paper plane and speed lines, drawn at the system's small icon size in
/// white on a dark taskbar or black on a light one, and faded while Contrail is off.
static class TrayIcon {
    // The paper plane outline, in the coordinates of the 1024 px app icon.
    static readonly PointF[] Body = { new(205, 531), new(806, 228), new(697, 686), new(468, 617), new(667, 375), new(390, 593) };
    static readonly PointF[] Tail = { new(469, 669), new(539, 692), new(467, 800) };
    /// The three speed lines behind the plane, as in icon/contrail.svg.
    static readonly (PointF, PointF)[] SpeedLines = {
        (new(150, 702), new(300, 626)), (new(190, 796), new(400, 690)), (new(300, 858), new(420, 797)),
    };
    // The artwork's bounds, including the speed lines' round ends.
    const float MinX = 140, MaxX = 806, MinY = 228, MaxY = 868;

    public static Icon Render(bool active) {
        int size = SystemInformation.SmallIconSize.Width;
        using var bitmap = new Bitmap(size, size, PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(bitmap)) {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            float scale = size * 0.94f / Math.Max(MaxX - MinX, MaxY - MinY);
            float dx = (size - (MaxX - MinX) * scale) / 2 - MinX * scale;
            float dy = (size - (MaxY - MinY) * scale) / 2 - MinY * scale;
            g.TranslateTransform(dx, dy);
            g.ScaleTransform(scale, scale);
            var color = LightTaskbar() ? Color.Black : Color.White;
            using var brush = new SolidBrush(Color.FromArgb(active ? 255 : 102, color));
            g.FillPolygon(brush, Body);
            g.FillPolygon(brush, Tail);
            // About 7% of the icon size wide, the same proportion as the menu bar glyph on the Mac.
            using var pen = new Pen(brush.Color, size * 0.07f / scale) { StartCap = LineCap.Round, EndCap = LineCap.Round };
            foreach (var (a, b) in SpeedLines) g.DrawLine(pen, a, b);
        }
        IntPtr handle = bitmap.GetHicon();
        var icon = (Icon)Icon.FromHandle(handle).Clone();
        Native.DestroyIcon(handle);
        return icon;
    }

    /// Whether the taskbar uses the light theme (Settings → Personalization → Colors → Windows mode).
    static bool LightTaskbar() {
        try {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            return key?.GetValue("SystemUsesLightTheme") is int v && v != 0;
        } catch {
            return false;
        }
    }
}

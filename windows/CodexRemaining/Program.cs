using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace CodexRemaining;

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        Application.Run(new TrayContext());
    }
}

internal sealed class TrayContext : ApplicationContext
{
    private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string RunValue = "CodexRemaining";
    private readonly NotifyIcon tray;
    private readonly Icon trayIcon;
    private readonly ContextMenuStrip menu = new();
    private readonly System.Windows.Forms.Timer timer = new() { Interval = 300_000 };
    private readonly ToolStripMenuItem fiveHour = Label("5h      --");
    private readonly ToolStripMenuItem fiveHourReset = Label("        reset unavailable");
    private readonly ToolStripMenuItem weekly = Label("Weekly  --");
    private readonly ToolStripMenuItem weeklyReset = Label("        reset unavailable");
    private readonly ToolStripMenuItem updated = Label("Last updated --");
    private readonly ToolStripMenuItem failure = Label("");
    private readonly ToolStripMenuItem startAtLogin = new("Launch at Login");
    private readonly ToolStripMenuItem startupNotice = Label("");
    private UsageSnapshot? snapshot;
    private DateTimeOffset? lastSuccess;
    private DateTimeOffset? lastAttempt;
    private bool refreshing;

    internal TrayContext()
    {
        menu.Items.Add(Label("Codex Remaining"));
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(fiveHour);
        menu.Items.Add(fiveHourReset);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(weekly);
        menu.Items.Add(weeklyReset);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(updated);
        menu.Items.Add(failure);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(new ToolStripMenuItem("Refresh", null, (_, _) => Refresh()));
        menu.Items.Add(new ToolStripSeparator());
        startAtLogin.Click += (_, _) => ToggleStartup();
        menu.Items.Add(startAtLogin);
        menu.Items.Add(startupNotice);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(new ToolStripMenuItem("Quit Codex Remaining", null, (_, _) => ExitThread()));
        menu.Opening += (_, _) =>
        {
            UpdateStartup();
            UpdateDisplay();
            if (lastAttempt is null || DateTimeOffset.Now - lastAttempt >= TimeSpan.FromMinutes(5))
                Refresh();
        };
        failure.Visible = false;
        startupNotice.Visible = false;

        trayIcon = CreateIcon();
        tray = new NotifyIcon
        {
            Icon = trayIcon,
            Text = "Codex Remaining: 5h --  W --",
            Visible = true,
            ContextMenuStrip = menu
        };
        tray.MouseClick += (_, e) =>
        {
            if (e.Button == MouseButtons.Left)
                menu.Show(Cursor.Position);
        };
        timer.Tick += (_, _) => Refresh();
        timer.Start();

        // Initial refresh once the WinForms message loop is running.
        Application.Idle += FirstRefresh;
    }

    private void FirstRefresh(object? sender, EventArgs e)
    {
        Application.Idle -= FirstRefresh;
        Refresh();
    }

    private async void Refresh()
    {
        if (refreshing) return;
        refreshing = true;
        lastAttempt = DateTimeOffset.Now;
        try
        {
            snapshot = await Task.Run(() => CodexClient.FetchAsync());
            lastSuccess = DateTimeOffset.Now;
            failure.Visible = false;
        }
        catch (Exception e)
        {
            // Preserve the previous successful snapshot in memory.
            failure.Text = "⚠ " + (e.Message.Length > 180 ? e.Message[..180] : e.Message);
            failure.Visible = true;
        }
        finally
        {
            refreshing = false;
            UpdateDisplay();
        }
    }

    private void UpdateDisplay()
    {
        var a = snapshot?.FiveHour;
        var b = snapshot?.Weekly;
        fiveHour.Text = "5h      " + Usage.Bar(a);
        weekly.Text = "Weekly  " + Usage.Bar(b);
        fiveHourReset.Text = "        " + Usage.Countdown(a?.ResetsAt);
        weeklyReset.Text = "        " + Usage.Countdown(b?.ResetsAt);
        updated.Text = "Last updated " + (lastSuccess?.ToLocalTime().ToString("T") ?? "--");
        tray.Text = $"Codex Remaining: 5h {Usage.Percent(a)}  W {Usage.Percent(b)}\n" +
                    Usage.Countdown(a?.ResetsAt);
    }

    private void ToggleStartup()
    {
        try
        {
            using var key = Registry.CurrentUser.CreateSubKey(RunKey, writable: true)
                            ?? throw new IOException("Cannot access current user's startup settings");
            if (startAtLogin.Checked)
                key.DeleteValue(RunValue, throwOnMissingValue: false);
            else
                key.SetValue(RunValue, $"\"{Application.ExecutablePath}\"", RegistryValueKind.String);
            startupNotice.Visible = false;
        }
        catch (Exception e)
        {
            startupNotice.Text = "⚠ " + e.Message;
            startupNotice.Visible = true;
        }
        UpdateStartup();
    }

    private void UpdateStartup()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunKey, writable: false);
            startAtLogin.Checked = string.Equals(
                key?.GetValue(RunValue) as string,
                $"\"{Application.ExecutablePath}\"",
                StringComparison.OrdinalIgnoreCase);
            startAtLogin.Enabled = true;
        }
        catch (Exception e)
        {
            startAtLogin.Enabled = false;
            startupNotice.Text = "⚠ " + e.Message;
            startupNotice.Visible = true;
        }
    }

    private static ToolStripMenuItem Label(string text) => new(text) { Enabled = false };

    private static Icon CreateIcon()
    {
        using var bitmap = new Bitmap(32, 32);
        using (var graphics = Graphics.FromImage(bitmap))
        {
            graphics.SmoothingMode = SmoothingMode.AntiAlias;
            using var background = new SolidBrush(Color.FromArgb(36, 46, 64));
            using var bolt = new SolidBrush(Color.Gold);
            graphics.FillEllipse(background, 1, 1, 30, 30);
            graphics.FillPolygon(bolt, new[]
            {
                new Point(18, 4), new Point(9, 17), new Point(16, 17),
                new Point(12, 28), new Point(24, 13), new Point(17, 13)
            });
        }
        var handle = bitmap.GetHicon();
        try { return (Icon)Icon.FromHandle(handle).Clone(); }
        finally { DestroyIcon(handle); }
    }

    [DllImport("user32.dll")]
    private static extern bool DestroyIcon(IntPtr handle);

    protected override void ExitThreadCore()
    {
        timer.Stop();
        timer.Dispose();
        tray.Visible = false;
        tray.Dispose();
        trayIcon.Dispose();
        menu.Dispose();
        base.ExitThreadCore();
    }
}

// WinResearch.exe - native Windows front-end for the WinResearch engine (WinResearch.ps1).
// The window is plain .NET WinForms (ships with every Windows 10 / 11), so the UI never freezes
// and dialogs always surface in front. Every action runs the embedded engine in a hidden
// powershell.exe child process and streams its log lines back into the window.
//
// Build: build.cmd  (uses the C# compiler that ships with .NET Framework 4.x - no SDK needed)
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Reflection;
using System.Text;
using System.Windows.Forms;

[assembly: AssemblyTitle("WinResearch")]
[assembly: AssemblyProduct("WinResearch - research VM toolkit")]
[assembly: AssemblyVersion("2.0.0.0")]
[assembly: AssemblyFileVersion("2.0.0.0")]

namespace WinResearch
{
    class Item
    {
        public string Key, Text;
        public CheckBox Box;
        public Item(string k, string t) { Key = k; Text = t; }
    }

    class MainForm : Form
    {
        // keys MUST match $modules / $apps in WinResearch.ps1
        readonly Item[] Modules = {
            new Item("bloat",    "Remove bloat apps + all Start pins (Xbox, Teams, LinkedIn...)"),
            new Item("debloat",  "Debloat: telemetry, app permissions OFF, services + tasks"),
            new Item("atlas",    "Tweaks: performance, privacy, Win11 shell, power, boot menu"),
            new Item("quick",    "Remove Quick Access, show file extensions + hidden items"),
            new Item("onedrive", "Remove OneDrive"),
            new Item("cleanup",  "Remove upgrade leftovers + clean component store"),
            new Item("noupdate", "Stop Windows Update (no auto-updates on this lab VM)"),
            new Item("dark",     "Dark theme (apps + system)"),
            new Item("copilot",  "Remove Copilot + Recall + Windows AI"),
            new Item("nowm",     "Hide 'Activate Windows' watermark"),
        };
        readonly Item[] Apps = {
            new Item("app_7zip",    "7-Zip  -  archiver"),
            new Item("app_python",  "Python 3.12  -  python.org, on PATH"),
            new Item("app_npp",     "Notepad++  -  text editor"),
            new Item("app_sublime", "Sublime Text  -  code editor"),
            new Item("app_hxd",     "HxD  -  hex editor"),
            new Item("app_die",     "Detect It Easy  -  packer / format ID"),
            new Item("app_exeinfo", "Exeinfo PE  -  PE identifier"),
            new Item("app_pebear",  "PE-bear  -  PE structure viewer"),
            new Item("app_floss",   "FLOSS  -  string deobfuscator"),
            new Item("app_cff",     "CFF Explorer  -  PE editor"),
            new Item("app_x64dbg",  "x64dbg  -  x64/x86 debugger"),
            new Item("app_vs",      "Visual Studio Community  -  C++ / cl.exe (~GBs)"),
            new Item("app_sysint",  "Sysinternals Suite  -  pinned to This PC (~360 MB)"),
        };

        // palette: monochrome brushed steel on black (same as the PowerShell GUI)
        static readonly Color C_BG = Color.FromArgb(10, 11, 13), C_PANE = Color.FromArgb(18, 20, 25),
            C_PANE2 = Color.FromArgb(24, 27, 33), C_LOG = Color.FromArgb(7, 8, 10),
            C_TXT = Color.FromArgb(231, 235, 240), C_MUT = Color.FromArgb(148, 156, 168),
            C_BORD = Color.FromArgb(36, 40, 48), C_ACC = Color.FromArgb(176, 186, 198),
            C_HOV = Color.FromArgb(32, 36, 43), C_GRN = Color.FromArgb(60, 107, 82),
            C_RED = Color.FromArgb(143, 62, 54), H_GRN = Color.FromArgb(76, 130, 101),
            H_RED = Color.FromArgb(170, 78, 69);

        RichTextBox log;
        Label statusLbl, busyLbl;
        readonly List<Control> busyCtrls = new List<Control>();
        Process proc;
        string engine;
        const string Root = @"C:\ProgramData\WinResearch";

        public MainForm()
        {
            Text = "WinResearch - research VM setup";
            ClientSize = new Size(890, 712);
            MinimumSize = new Size(760, 600);
            StartPosition = FormStartPosition.CenterScreen;
            BackColor = C_BG; ForeColor = C_TXT;
            Font = new Font("Segoe UI", 9f);
            AutoScroll = true;
            try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }
            BuildUi();
            Shown += delegate { Init(); };
            FormClosing += OnClosing;
        }

        // ---------------------------------------------------------------- UI
        Button Btn(string text, int w, Color back, Color hover, Color fore, int border, Color borderCol)
        {
            var b = new Button();
            b.Text = text; b.Height = 30; b.Width = w;
            b.FlatStyle = FlatStyle.Flat; b.FlatAppearance.BorderSize = border;
            if (border > 0) b.FlatAppearance.BorderColor = borderCol;
            b.BackColor = back; b.ForeColor = fore;
            b.FlatAppearance.MouseOverBackColor = hover; b.FlatAppearance.MouseDownBackColor = back;
            b.Font = new Font("Segoe UI", 9f, FontStyle.Bold);
            b.Cursor = Cursors.Hand; b.UseVisualStyleBackColor = false;
            // visible keyboard focus (R-32): white 2px border while focused, restore on leave
            int bw = border; Color bc = border > 0 ? borderCol : back;
            b.GotFocus += delegate { b.FlatAppearance.BorderSize = 2; b.FlatAppearance.BorderColor = Color.White; };
            b.LostFocus += delegate { b.FlatAppearance.BorderSize = bw; b.FlatAppearance.BorderColor = bc; };
            return b;
        }
        Button Primary(string t, int w) { return Btn(t, w, C_PANE2, C_HOV, C_TXT, 1, C_ACC); }
        Button Ghost(string t, int w) { return Btn(t, w, C_PANE, C_PANE2, C_MUT, 1, C_BORD); }
        Button Add(Button b, int x, int y, Control parent)
        {
            b.Location = new Point(x, y); parent.Controls.Add(b); busyCtrls.Add(b); return b;
        }
        void Kicker(string text, int x, int y)
        {
            var l = new Label(); l.Text = text; l.Font = new Font("Segoe UI Semibold", 10.5f); l.ForeColor = C_ACC;
            l.Location = new Point(x - 10, y - 2); l.AutoSize = true; Controls.Add(l);
        }
        Label Note(string text, int x, int y, int w)
        {
            var l = new Label(); l.Text = text; l.Location = new Point(x, y); l.Size = new Size(w, 16);
            l.ForeColor = C_MUT; l.Font = new Font("Segoe UI", 8.5f); Controls.Add(l); return l;
        }

        void BuildUi()
        {
            // header
            var band = new Panel(); band.Location = new Point(0, 0); band.Size = new Size(890, 48);
            band.BackColor = C_PANE2; band.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right; Controls.Add(band);
            var hdr = new Label(); hdr.Text = "WinResearch"; hdr.Font = new Font("Segoe UI", 16f, FontStyle.Bold);
            hdr.ForeColor = C_TXT; hdr.Location = new Point(16, 10); hdr.AutoSize = true; band.Controls.Add(hdr);
            var tag = new Label(); tag.Text = "lab VM setup"; tag.Font = new Font("Segoe UI", 9f);
            tag.ForeColor = C_MUT; tag.Location = new Point(162, 19); tag.AutoSize = true; band.Controls.Add(tag);
            statusLbl = new Label(); statusLbl.Text = "ADMIN  -  " + OsLabel(); statusLbl.Location = new Point(470, 16);
            statusLbl.Size = new Size(402, 16); statusLbl.ForeColor = C_MUT; statusLbl.Font = new Font("Segoe UI", 8.5f);
            statusLbl.TextAlign = ContentAlignment.MiddleRight; statusLbl.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            band.Controls.Add(statusLbl);
            var rule = new Panel(); rule.Location = new Point(0, 48); rule.Size = new Size(890, 1); rule.BackColor = C_BORD;
            rule.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right; Controls.Add(rule);

            Kicker("System tweaks", 28, 58);
            Kicker("Apps", 470, 58);
            Note("Installed to Desktop\\Tools. Sysinternals gets its own folder.", 510, 59, 362);

            // tweaks (default ON)
            var panel = new Panel(); panel.Location = new Point(18, 78); panel.Size = new Size(424, 250); panel.BackColor = C_PANE; Controls.Add(panel);
            int y = 12;
            foreach (var m in Modules) { m.Box = Check(m.Text, 12, y, 400, 20, true); panel.Controls.Add(m.Box); y += 24; }
            // apps (opt-in)
            var ap = new Panel(); ap.Location = new Point(460, 78); ap.Size = new Size(412, 250); ap.BackColor = C_PANE; Controls.Add(ap);
            y = 8;
            foreach (var a in Apps) { a.Box = Check(a.Text, 12, y, 388, 17, false); ap.Controls.Add(a.Box); y += 18; }

            // action row
            Add(Ghost("All", 46), 18, 338, this).Click += delegate { SetAll(Modules, true); };
            Add(Ghost("None", 50), 68, 338, this).Click += delegate { SetAll(Modules, false); };
            Add(Ghost("Re-check status", 128), 122, 338, this).Click += delegate { RunEngine("-Status", null); };
            Add(Primary("Run tweaks", 106), 336, 338, this).Click += delegate { RunSelected(Modules, "No tweaks ticked."); };
            Add(Ghost("All", 46), 460, 338, this).Click += delegate { SetAll(Apps, true); };
            Add(Ghost("None", 50), 510, 338, this).Click += delegate { SetAll(Apps, false); };
            Add(Primary("Install apps", 128), 744, 338, this).Click += delegate { RunSelected(Apps, "No apps ticked."); };

            // Defender
            Kicker("Windows Defender", 28, 378);
            Note("Turn Tamper Protection off first, then reboot to apply.", 160, 380, 400);
            var dp = new Panel(); dp.Location = new Point(18, 398); dp.Size = new Size(854, 46); dp.BackColor = C_PANE; Controls.Add(dp);
            Add(Btn("Defender OFF", 124, C_RED, H_RED, Color.White, 0, C_RED), 12, 8, dp).Click += delegate { RunEngine("-Defender off", null); };
            Add(Btn("Defender ON", 116, C_GRN, H_GRN, Color.White, 0, C_GRN), 144, 8, dp).Click += delegate { RunEngine("-Defender on", null); };
            Add(Ghost("Status", 84), 268, 8, dp).Click += delegate { RunEngine("-Defender status", null); };
            Add(Ghost("Open Tamper Protection", 182), 360, 8, dp).Click += delegate
            {
                try { Process.Start("windowsdefender://threatsettings"); } catch { }
                Append("Opened Windows Security - set Tamper Protection = Off, then click Defender OFF.", Color.Aqua);
            };

            // log
            Kicker("Activity log", 28, 456);
            busyLbl = new Label(); busyLbl.Location = new Point(130, 457); busyLbl.Size = new Size(742, 17);
            busyLbl.ForeColor = Color.Khaki; busyLbl.Font = new Font("Segoe UI", 9f); busyLbl.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right;
            Controls.Add(busyLbl);
            log = new RichTextBox();
            log.Location = new Point(18, 476); log.Size = new Size(854, 184); log.ReadOnly = true; log.BorderStyle = BorderStyle.None;
            log.BackColor = C_LOG; log.ForeColor = Color.FromArgb(206, 210, 216); log.Font = new Font("Consolas", 9.5f);
            log.WordWrap = false; log.DetectUrls = false;
            log.Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right;
            Controls.Add(log);

            // bottom bar
            var full = Primary("Full setup (all boxes)", 200); full.Anchor = AnchorStyles.Bottom | AnchorStyles.Left;
            Add(full, 18, 670, this).Click += delegate { FullSetup(); };
            var logBtn = Ghost("Open log file", 120); logBtn.Anchor = AnchorStyles.Bottom | AnchorStyles.Left;
            Add(logBtn, 228, 670, this).Click += delegate
            {
                string f = Path.Combine(Root, "WinResearch.log");
                if (File.Exists(f)) { try { Process.Start("notepad.exe", "\"" + f + "\""); } catch { } }
            };
            var rst = Btn("Restart Windows", 160, C_RED, H_RED, Color.White, 0, C_RED); rst.Anchor = AnchorStyles.Bottom | AnchorStyles.Right;
            Add(rst, 712, 670, this).Click += delegate
            {
                if (Ask("Restart Windows now?", MessageBoxIcon.Question))
                {
                    Append("Restarting in 5 seconds...", Color.Yellow);
                    try { Process.Start("shutdown.exe", "/r /t 5 /c \"WinResearch restart\""); } catch { }
                }
            };
        }

        CheckBox Check(string text, int x, int y, int w, int h, bool on)
        {
            var c = new CheckBox(); c.Text = text; c.Location = new Point(x, y); c.Size = new Size(w, h);
            c.Checked = on; c.ForeColor = C_TXT; c.BackColor = C_PANE; c.Cursor = Cursors.Hand; busyCtrls.Add(c); return c;
        }
        static void SetAll(Item[] items, bool on) { foreach (var i in items) i.Box.Checked = on; }
        bool Ask(string msg, MessageBoxIcon icon)
        {
            // owner = this -> the dialog is always in front of the main window
            return MessageBox.Show(this, msg, "WinResearch", MessageBoxButtons.YesNo, icon) == DialogResult.Yes;
        }

        static string OsLabel()
        {
            try
            {
                using (var k = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\Windows NT\CurrentVersion"))
                {
                    string name = Convert.ToString(k.GetValue("ProductName", "Windows"));
                    string ver = Convert.ToString(k.GetValue("DisplayVersion", k.GetValue("ReleaseId", "")));
                    int build; int.TryParse(Convert.ToString(k.GetValue("CurrentBuild", "0")), out build);
                    if (build >= 22000) name = name.Replace("Windows 10", "Windows 11");
                    return (name + " " + ver + " (build " + build + ")").Trim();
                }
            }
            catch { return "Windows"; }
        }

        // ---------------------------------------------------------------- actions
        void Init()
        {
            try
            {
                Directory.CreateDirectory(Root);
                engine = Path.Combine(Root, "engine.ps1");
                using (var s = Assembly.GetExecutingAssembly().GetManifestResourceStream("WinResearch.ps1"))
                using (var f = File.Create(engine)) { s.CopyTo(f); }
            }
            catch (Exception ex)
            {
                Append("Could not unpack the engine: " + ex.Message, Color.Orange);
                return;
            }
            Append("Engine ready: " + engine, Color.Gray);
            RunEngine("-Startup", null);
        }

        void RunSelected(Item[] items, string none)
        {
            var keys = new List<string>();
            foreach (var i in items) if (i.Box.Checked) keys.Add(i.Key);
            if (keys.Count == 0) { Append(none, Color.Khaki); return; }
            Append("Running: " + string.Join(", ", keys.ToArray()), Color.DeepSkyBlue);
            RunEngine("-Run " + string.Join(",", keys.ToArray()), null);
        }

        void FullSetup()
        {
            if (!Ask("Full setup will apply ALL system tweaks and install ALL apps (7-Zip, Python, Notepad++, Sublime, HxD, DIE, " +
                     "Exeinfo, PE-bear, FLOSS, CFF, x64dbg, Visual Studio, Sysinternals).\n\nThis downloads several GB and can take " +
                     "30-60 min (Visual Studio is most of it). Continue?", MessageBoxIcon.Warning)) return;
            SetAll(Modules, true); SetAll(Apps, true);
            var keys = new List<string>();
            foreach (var m in Modules) keys.Add(m.Key);
            foreach (var a in Apps) keys.Add(a.Key);
            Append("Full setup started.", Color.DeepSkyBlue);
            RunEngine("-Run " + string.Join(",", keys.ToArray()), null);
        }

        void RunEngine(string args, Action done)
        {
            if (proc != null) { Append("A run is already in progress.", Color.Khaki); return; }
            if (engine == null || !File.Exists(engine)) { Append("Engine missing - restart WinResearch.", Color.Orange); return; }
            var psi = new ProcessStartInfo();
            psi.FileName = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + engine + "\" " + args;
            psi.UseShellExecute = false; psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
            psi.StandardOutputEncoding = new UTF8Encoding(false);
            psi.StandardErrorEncoding = Encoding.Default;
            psi.WorkingDirectory = Root;
            var p = new Process(); p.StartInfo = psi; p.EnableRaisingEvents = true;
            p.OutputDataReceived += (s, e) => { if (e.Data != null) Ui(delegate { OnLine(e.Data); }); };
            p.ErrorDataReceived += (s, e) => { if (!string.IsNullOrEmpty(e.Data)) Ui(delegate { Append("  " + e.Data.Trim(), Color.DarkGray); }); };
            p.Exited += delegate
            {
                // drain the async stdout/stderr readers before reporting "done"
                try { p.WaitForExit(); } catch { }
                Ui(delegate
                {
                    proc = null; SetBusy(false);
                    try { p.Dispose(); } catch { }
                    if (done != null) done();
                });
            };
            try
            {
                SetBusy(true);
                p.Start(); proc = p;
                p.BeginOutputReadLine(); p.BeginErrorReadLine();
            }
            catch (Exception ex) { proc = null; SetBusy(false); Append("Could not start PowerShell: " + ex.Message, Color.Orange); }
        }

        void Ui(MethodInvoker a) { try { if (!IsDisposed) BeginInvoke(a); } catch { } }

        // engine protocol: "L|Color|text" = log line, "S|key|0/1|when" = status; anything else = raw output
        void OnLine(string line)
        {
            if (line.StartsWith("L|"))
            {
                int bar = line.IndexOf('|', 2);
                if (bar > 0) { Append(line.Substring(bar + 1), ColorOf(line.Substring(2, bar - 2))); return; }
            }
            else if (line.StartsWith("S|"))
            {
                string[] f = line.Split(new[] { '|' }, 4);
                if (f.Length >= 3) { ApplyStatus(f[1], f[2] == "1", f.Length > 3 ? f[3] : ""); return; }
            }
            if (line.Trim().Length > 0) Append("  " + line, Color.Gray);
        }

        void ApplyStatus(string key, bool done, string when)
        {
            foreach (var m in Modules) if (m.Key == key)
            {
                m.Box.Checked = !done;
                Append(done ? string.Format("  {0,-12} ALREADY DONE ({1})", key, when) : string.Format("  {0,-12} not applied yet", key),
                       done ? Color.Khaki : Color.Gainsboro);
                return;
            }
            foreach (var a in Apps) if (a.Key == key)
            {
                if (done) a.Box.Checked = false;
                Append(done ? string.Format("  {0,-12} INSTALLED", key) : string.Format("  {0,-12} not installed (opt-in)", key),
                       done ? Color.Khaki : Color.Gray);
                return;
            }
        }

        static Color ColorOf(string n)
        {
            var c = Color.FromName(n);
            return (c.IsKnownColor || c.A > 0) && c.ToArgb() != 0 ? c : Color.Gainsboro;
        }

        void Append(string text, Color c)
        {
            log.SelectionStart = log.TextLength; log.SelectionLength = 0;
            log.SelectionColor = c;
            log.AppendText(text + "\r\n");
            log.SelectionColor = log.ForeColor;
            log.ScrollToCaret();
        }

        void SetBusy(bool on)
        {
            foreach (var c in busyCtrls) c.Enabled = !on;
            Text = on ? "WinResearch - working..." : "WinResearch - research VM setup";
            busyLbl.Text = on ? "Working. Buttons unlock when this run finishes. Large installs like Visual Studio can take 30+ minutes." : "";
            UseWaitCursor = false;
        }

        void OnClosing(object sender, FormClosingEventArgs e)
        {
            if (proc == null) return;
            if (!Ask("A run is still in progress. Close anyway and stop it?\n(Installers already started may keep running.)", MessageBoxIcon.Warning))
            { e.Cancel = true; return; }
            try { Process.Start(new ProcessStartInfo("taskkill.exe", "/T /F /PID " + proc.Id) { CreateNoWindow = true, UseShellExecute = false }); } catch { }
        }
    }

    static class Program
    {
        [STAThread]
        static void Main()
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new MainForm());
        }
    }
}

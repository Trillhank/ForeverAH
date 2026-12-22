// ForeverAH Sync v2.0 - Native C# (.NET Framework 4.x) Windows System Tray Companion
// Zero PyInstaller, zero %TEMP% extraction, tiny native executable with live API health
// monitoring, SavedVariables parsing, atomic SharedData.lua sync, and toast alerts.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Linq;
using System.Net;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Win32;

namespace ForeverAHSync
{
    public class AppConfig
    {
        public string wow_forever_dir { get; set; }
        public string account { get; set; }
        public string username { get; set; }
        public string saved_vars_path { get; set; }
        public string shared_data_lua { get; set; }
        public string api_base { get; set; }
        public int poll_seconds { get; set; }
    }

    public class AgentState
    {
        public List<string> uploaded_scans { get; set; }
        public List<string> sent_alerts { get; set; }
        public AgentState()
        {
            uploaded_scans = new List<string>();
            sent_alerts = new List<string>();
        }
    }

    internal static class LuaParser
    {
        // Minimal recursive-descent Lua table parser tailored for WoW SavedVariables.
        private struct Token
        {
            public readonly string Kind;
            public readonly string Value;
            public Token(string kind, string value) { Kind = kind; Value = value; }
        }

        public static Dictionary<string, object> ParseForeverAHDB(string source)
        {
            var m = Regex.Match(source ?? "", @"ForeverAHDB\s*=\s*(\{.*)", RegexOptions.Singleline);
            if (!m.Success) return null;
            var tokens = Tokenize(m.Groups[1].Value);
            int pos = 0;
            var val = ParseValue(tokens, ref pos);
            return val as Dictionary<string, object>;
        }

        private static List<Token> Tokenize(string src)
        {
            var list = new List<Token>();
            int i = 0, n = src.Length;
            while (i < n)
            {
                char c = src[i];
                if (char.IsWhiteSpace(c)) { i++; continue; }
                if (c == '-' && i + 1 < n && src[i + 1] == '-')
                {
                    while (i < n && src[i] != '\n') i++;
                    continue;
                }
                if (c == '{' || c == '}' || c == '[' || c == ']' || c == '=' || c == ',')
                {
                    list.Add(new Token(c.ToString(), c.ToString()));
                    i++;
                    continue;
                }
                if (c == '"' || c == '\'')
                {
                    char quote = c;
                    i++;
                    var sb = new StringBuilder();
                    while (i < n && src[i] != quote)
                    {
                        if (src[i] == '\\' && i + 1 < n)
                        {
                            i++;
                            char e = src[i];
                            if (e == 'n') sb.Append('\n');
                            else if (e == 'r') sb.Append('\r');
                            else if (e == 't') sb.Append('\t');
                            else sb.Append(e);
                        }
                        else sb.Append(src[i]);
                        i++;
                    }
                    if (i < n) i++;
                    list.Add(new Token("STR", sb.ToString()));
                    continue;
                }
                if (char.IsDigit(c) || (c == '-' && i + 1 < n && char.IsDigit(src[i + 1])))
                {
                    int start = i;
                    if (src[i] == '-') i++;
                    while (i < n && (char.IsDigit(src[i]) || src[i] == '.' || src[i] == 'e' || src[i] == 'E' || src[i] == '+' || src[i] == '-'))
                        i++;
                    list.Add(new Token("NUM", src.Substring(start, i - start)));
                    continue;
                }
                if (char.IsLetter(c) || c == '_')
                {
                    int start = i;
                    while (i < n && (char.IsLetterOrDigit(src[i]) || src[i] == '_')) i++;
                    list.Add(new Token("ID", src.Substring(start, i - start)));
                    continue;
                }
                i++;
            }
            return list;
        }

        private static object ParseValue(List<Token> tokens, ref int pos)
        {
            if (pos >= tokens.Count) return null;
            var tok = tokens[pos];
            if (tok.Kind == "{") return ParseTable(tokens, ref pos);
            pos++;
            if (tok.Kind == "STR") return tok.Value;
            if (tok.Kind == "NUM")
            {
                double d;
                if (double.TryParse(tok.Value, System.Globalization.NumberStyles.Any, System.Globalization.CultureInfo.InvariantCulture, out d))
                    return d;
                return 0.0;
            }
            if (tok.Kind == "ID")
            {
                if (tok.Value == "true") return true;
                if (tok.Value == "false") return false;
                if (tok.Value == "nil") return null;
                return tok.Value;
            }
            return null;
        }

        private static Dictionary<string, object> ParseTable(List<Token> tokens, ref int pos)
        {
            var dict = new Dictionary<string, object>(StringComparer.Ordinal);
            pos++; // skip '{'
            int arrayIdx = 1;
            while (pos < tokens.Count && tokens[pos].Kind != "}")
            {
                if (tokens[pos].Kind == ",") { pos++; continue; }
                string key = null;
                if (tokens[pos].Kind == "[")
                {
                    pos++;
                    var kObj = ParseValue(tokens, ref pos);
                    key = ConvertToKey(kObj);
                    if (pos < tokens.Count && tokens[pos].Kind == "]") pos++;
                    if (pos < tokens.Count && tokens[pos].Kind == "=") pos++;
                }
                else if (tokens[pos].Kind == "ID" && pos + 1 < tokens.Count && tokens[pos + 1].Kind == "=")
                {
                    key = tokens[pos].Value;
                    pos += 2;
                }
                else
                {
                    key = arrayIdx.ToString();
                    arrayIdx++;
                }
                var val = ParseValue(tokens, ref pos);
                if (key != null) dict[key] = val;
            }
            if (pos < tokens.Count && tokens[pos].Kind == "}") pos++;
            return dict;
        }

        private static string ConvertToKey(object k)
        {
            if (k == null) return null;
            if (k is double) return ((long)Math.Round((double)k)).ToString();
            return k.ToString();
        }
    }

    internal static class SharedDataWriter
    {
        public static string LuaQuote(string text)
        {
            if (text == null) return "\"\"";
            return "\"" + text
                .Replace("\\", "\\\\")
                .Replace("\"", "\\\"")
                .Replace("\r", "")
                .Replace("\n", "\\n") + "\"";
        }

        private const int MaxSeriesPoints = 20;

        private static string FormatStat(Dictionary<string, object> stat)
        {
            if (stat == null) return null;
            if (!stat.ContainsKey("min") || !stat.ContainsKey("avg") || !stat.ContainsKey("high")) return null;
            long mn = ToLong(stat["min"]), av = ToLong(stat["avg"]), hi = ToLong(stat["high"]);
            return "{min=" + mn + ",avg=" + av + ",high=" + hi + "}";
        }

        public static long ToLong(object o)
        {
            if (o == null) return 0;
            if (o is int) return (int)o;
            if (o is long) return (long)o;
            if (o is double) return (long)Math.Round((double)o);
            if (o is decimal) return (long)Math.Round((decimal)o);
            long res;
            return long.TryParse(o.ToString(), out res) ? res : 0;
        }

        public static string Render(Dictionary<string, Dictionary<string, object>> markets)
        {
            long overall = 0;
            foreach (var p in markets.Values)
            {
                if (p.ContainsKey("updatedAt"))
                    overall = Math.Max(overall, ToLong(p["updatedAt"]));
            }
            if (overall <= 0) overall = DateTimeOffset.UtcNow.ToUnixTimeSeconds();

            var sb = new StringBuilder();
            sb.AppendLine("-- Auto-generated by ForeverAH Sync v2.0 (Native C# Companion).");
            sb.AppendLine("-- Do not edit manually; overwritten automatically with community AH prices.");
            sb.AppendLine("ForeverAH_SharedData = {");
            sb.AppendLine("    updatedAt = " + overall + ",");
            sb.AppendLine("    markets = {");

            foreach (var mktKey in markets.Keys.OrderBy(k => k, StringComparer.Ordinal))
            {
                var payload = markets[mktKey];
                long mktUpdated = payload.ContainsKey("updatedAt") ? ToLong(payload["updatedAt"]) : 0;
                sb.AppendLine("        [" + LuaQuote(mktKey) + "] = {");
                sb.AppendLine("            updatedAt = " + mktUpdated + ",");
                sb.AppendLine("            items = {");

                var items = payload.ContainsKey("items") ? payload["items"] as Dictionary<string, object> : null;
                if (items != null)
                {
                    var sorted = new List<KeyValuePair<long, Dictionary<string, object>>>();
                    foreach (var kv in items)
                    {
                        long id;
                        var itemObj = kv.Value as Dictionary<string, object>;
                        if (long.TryParse(kv.Key, out id) && itemObj != null)
                            sorted.Add(new KeyValuePair<long, Dictionary<string, object>>(id, itemObj));
                    }
                    sorted.Sort((a, b) => a.Key.CompareTo(b.Key));

                    foreach (var pair in sorted)
                    {
                        var it = pair.Value;
                        var fields = new List<string>();
                        if (it.ContainsKey("name") && it["name"] != null)
                            fields.Add("n=" + LuaQuote(it["name"].ToString()));
                        fields.Add("c=" + ToLong(it.ContainsKey("current") ? it["current"] : 0));
                        fields.Add("q=" + ToLong(it.ContainsKey("qty") ? it["qty"] : 0));
                        fields.Add("ts=" + ToLong(it.ContainsKey("ts") ? it["ts"] : mktUpdated));

                        foreach (var win in new[] { "h24", "d7", "d30" })
                        {
                            if (it.ContainsKey(win) && it[win] is Dictionary<string, object>)
                            {
                                var sl = FormatStat((Dictionary<string, object>)it[win]);
                                if (sl != null) fields.Add(win + "=" + sl);
                            }
                        }

                        if (it.ContainsKey("series") && it["series"] is System.Collections.ArrayList)
                        {
                            var arr = (System.Collections.ArrayList)it["series"];
                            if (arr.Count > 0)
                            {
                                var pts = new List<string>();
                                int count = arr.Count;
                                if (count <= MaxSeriesPoints)
                                {
                                    for (int i = 0; i < count; i++)
                                    {
                                        var pt = arr[i] as Dictionary<string, object>;
                                        if (pt != null && pt.ContainsKey("t") && pt.ContainsKey("p"))
                                            pts.Add("{t=" + ToLong(pt["t"]) + ",p=" + ToLong(pt["p"]) + "}");
                                    }
                                }
                                else
                                {
                                    for (int i = 0; i < MaxSeriesPoints; i++)
                                    {
                                        int idx = (int)Math.Round(i * (count - 1.0) / (MaxSeriesPoints - 1.0));
                                        var pt = arr[idx] as Dictionary<string, object>;
                                        if (pt != null && pt.ContainsKey("t") && pt.ContainsKey("p"))
                                            pts.Add("{t=" + ToLong(pt["t"]) + ",p=" + ToLong(pt["p"]) + "}");
                                    }
                                }
                                if (pts.Count > 0)
                                    fields.Add("series={" + string.Join(",", pts) + "}");
                            }
                        }

                        sb.AppendLine("[" + pair.Key + "]={" + string.Join(",", fields) + "},");
                    }
                }
                sb.AppendLine("            },");
                sb.AppendLine("        },");
            }

            sb.AppendLine("    },");
            sb.AppendLine("}");
            return sb.ToString();
        }

        public static void WriteAtomic(string targetPath, string content)
        {
            var dir = Path.GetDirectoryName(targetPath);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            var tmp = Path.Combine(dir ?? ".", "SharedData_" + Guid.NewGuid().ToString("N") + ".tmp");
            File.WriteAllText(tmp, content, new UTF8Encoding(false));
            if (File.Exists(targetPath)) File.Delete(targetPath);
            File.Move(tmp, targetPath);
        }
    }

    internal sealed class TrayApp : ApplicationContext
    {
        private const string DefaultApiBase = "https://thompson-gloves-lots-clearance.trycloudflare.com";
        private const string StartupRegPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
        private const string StartupRegName = "ForeverAH_Sync_v2";

        private readonly string _baseDir;
        private readonly string _configPath;
        private readonly string _statePath;
        private readonly string _logPath;
        private readonly JavaScriptSerializer _json = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };

        private AppConfig _config;
        private AgentState _state;
        private readonly object _logLock = new object();
        private readonly List<string> _logs = new List<string>();

        private NotifyIcon _tray;
        private ToolStripMenuItem _apiItem;
        private ToolStripMenuItem _statusItem;
        private ToolStripMenuItem _startupItem;
        private Form _logForm;

        private bool? _apiOnline;
        private string _statusLine = "Starting...";
        private readonly ManualResetEventSlim _wakeEvent = new ManualResetEventSlim(false);
        private volatile bool _running = true;
        private volatile bool _manualSyncRequested = false;
        private readonly Dictionary<string, string> _marketEtags = new Dictionary<string, string>(StringComparer.Ordinal);
        private readonly Dictionary<string, long> _marketUpdatedAt = new Dictionary<string, long>(StringComparer.Ordinal);
        private readonly Dictionary<string, Dictionary<string, object>> _marketDataCache = new Dictionary<string, Dictionary<string, object>>(StringComparer.Ordinal);
        private Thread _worker;

        public TrayApp(bool forceSetup)
        {
            ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12;
            _baseDir = AppDomain.CurrentDomain.BaseDirectory;
            _configPath = Path.Combine(_baseDir, "foreverah_config.json");
            _statePath = Path.Combine(_baseDir, "foreverah_agent_state.json");
            _logPath = Path.Combine(_baseDir, "foreverah_sync.log");

            _config = LoadConfig();
            _state = LoadState();

            if (forceSetup || _config == null || string.IsNullOrWhiteSpace(_config.saved_vars_path) || string.IsNullOrWhiteSpace(_config.shared_data_lua))
            {
                if (!RunSetupWizard(true))
                {
                    Environment.Exit(0);
                    return;
                }
            }
            else if (string.IsNullOrWhiteSpace(_config.username))
            {
                PromptUsername(true);
            }

            InitTray();
            Log("ForeverAH Sync v2.0 (Native C#) started.");
            Log("  Username:       " + (string.IsNullOrWhiteSpace(_config.username) ? "(not set)" : _config.username));
            Log("  SavedVariables: " + _config.saved_vars_path);
            Log("  SharedData.lua: " + _config.shared_data_lua);
            Log("  API Base:       " + _config.api_base);

            _worker = new Thread(PollLoop) { IsBackground = true };
            _worker.Start();
        }

        private void Log(string msg)
        {
            var line = DateTime.Now.ToString("HH:mm:ss") + " [ForeverAH-Sync v2] " + msg;
            lock (_logLock)
            {
                _logs.Add(line);
                if (_logs.Count > 250) _logs.RemoveAt(0);
            }
            try { File.AppendAllText(_logPath, line + Environment.NewLine); } catch { }
        }

        private AppConfig LoadConfig()
        {
            if (!File.Exists(_configPath)) return null;
            try { return _json.Deserialize<AppConfig>(File.ReadAllText(_configPath)); }
            catch { return null; }
        }

        private void SaveConfig(AppConfig cfg)
        {
            File.WriteAllText(_configPath, _json.Serialize(cfg), new UTF8Encoding(false));
        }

        private AgentState LoadState()
        {
            if (!File.Exists(_statePath)) return new AgentState();
            try { return _json.Deserialize<AgentState>(File.ReadAllText(_statePath)) ?? new AgentState(); }
            catch { return new AgentState(); }
        }

        private void SaveState()
        {
            try
            {
                if (_state.uploaded_scans.Count > 500)
                    _state.uploaded_scans = _state.uploaded_scans.Skip(_state.uploaded_scans.Count - 500).ToList();
                if (_state.sent_alerts.Count > 2000)
                    _state.sent_alerts = _state.sent_alerts.Skip(_state.sent_alerts.Count - 2000).ToList();
                File.WriteAllText(_statePath, _json.Serialize(_state), new UTF8Encoding(false));
            }
            catch { }
        }

        private static Icon BuildBadgeIcon(string status)
        {
            using (var bmp = new Bitmap(64, 64))
            using (var g = Graphics.FromImage(bmp))
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.Clear(Color.Transparent);

                using (var bg = new SolidBrush(Color.FromArgb(15, 23, 42)))
                using (var rim = new Pen(Color.FromArgb(56, 189, 248), 4f))
                {
                    g.FillEllipse(bg, 3, 3, 57, 57);
                    g.DrawEllipse(rim, 3, 3, 57, 57);
                }

                using (var gold = new SolidBrush(Color.FromArgb(250, 204, 21)))
                {
                    g.FillRectangle(gold, 20, 14, 8, 36);
                    g.FillRectangle(gold, 20, 14, 26, 8);
                    g.FillRectangle(gold, 20, 29, 21, 8);
                }

                Color dotColor = Color.FromArgb(251, 191, 36);
                if (status == "online") dotColor = Color.FromArgb(74, 222, 128);
                else if (status == "offline") dotColor = Color.FromArgb(239, 68, 68);
                else if (status == "syncing") dotColor = Color.FromArgb(56, 189, 248);

                using (var dot = new SolidBrush(dotColor))
                using (var border = new Pen(Color.FromArgb(15, 23, 42), 2f))
                {
                    g.FillEllipse(dot, 41, 41, 19, 19);
                    g.DrawEllipse(border, 41, 41, 19, 19);
                }

                var hIcon = bmp.GetHicon();
                return (Icon)Icon.FromHandle(hIcon).Clone();
            }
        }

        private void InitTray()
        {
            var menu = new ContextMenuStrip();
            _apiItem = new ToolStripMenuItem("API: Checking...") { Enabled = false };
            _statusItem = new ToolStripMenuItem("Status: Starting...") { Enabled = false };
            _startupItem = new ToolStripMenuItem("Start with Windows", null, (s, e) => ToggleStartup())
            {
                Checked = IsStartupEnabled()
            };

            menu.Items.Add(_apiItem);
            menu.Items.Add(_statusItem);
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("Sync Now", null, (s, e) => { Log("Manual sync requested."); _manualSyncRequested = true; _wakeEvent.Set(); });
            menu.Items.Add("View Status & Logs", null, (s, e) => ShowLogWindow());
            menu.Items.Add("Set Username...", null, (s, e) => { if (PromptUsername(false)) Log("Username updated to: " + _config.username); });
            menu.Items.Add("Change WoW Folder / Account...", null, (s, e) => { if (RunSetupWizard(false)) _wakeEvent.Set(); });
            menu.Items.Add("Open Config Folder", null, (s, e) => Process.Start("explorer.exe", _baseDir));
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add(_startupItem);
            menu.Items.Add("Quit", null, (s, e) => QuitApp());

            _tray = new NotifyIcon
            {
                Icon = BuildBadgeIcon("waiting"),
                ContextMenuStrip = menu,
                Text = "ForeverAH Sync v2.0 — Starting...",
                Visible = true
            };
            _tray.DoubleClick += (s, e) => ShowLogWindow();
        }

        private void UpdateTray(string badge)
        {
            if (_tray == null) return;
            try
            {
                var apiTxt = _apiOnline == true ? "Online" : (_apiOnline == false ? "OFFLINE" : "Checking");
                _apiItem.Text = "API: " + apiTxt + " (" + (_config != null ? _config.api_base : "") + ")";
                _statusItem.Text = "Status: " + _statusLine;
                var tip = "ForeverAH v2 — API: " + apiTxt + " | " + _statusLine;
                _tray.Text = tip.Length > 63 ? tip.Substring(0, 63) : tip;
                _tray.Icon = BuildBadgeIcon(badge);
            }
            catch { }
        }

        private void Notify(string title, string message)
        {
            Log("ALERT -> " + title + " | " + message);
            try { _tray.ShowBalloonTip(8000, title, message, ToolTipIcon.Info); } catch { }
        }

        private static bool IsStartupEnabled()
        {
            try
            {
                using (var key = Registry.CurrentUser.OpenSubKey(StartupRegPath, false))
                    return key != null && key.GetValue(StartupRegName) != null;
            }
            catch { return false; }
        }

        private void ToggleStartup()
        {
            try
            {
                bool enable = !IsStartupEnabled();
                using (var key = Registry.CurrentUser.OpenSubKey(StartupRegPath, true))
                {
                    if (enable) key.SetValue(StartupRegName, "\"" + Application.ExecutablePath + "\"");
                    else key.DeleteValue(StartupRegName, false);
                }
                _startupItem.Checked = enable;
            }
            catch (Exception ex) { Log("Startup toggle failed: " + ex.Message); }
        }

        private static string ResolveForeverDir(string selected)
        {
            if (string.IsNullOrWhiteSpace(selected) || !Directory.Exists(selected)) return null;
            var child = Path.Combine(selected, "_forever_");
            if (Directory.Exists(child)) return child;

            var dir = new DirectoryInfo(selected);
            while (dir != null)
            {
                if (dir.Name.Equals("_forever_", StringComparison.OrdinalIgnoreCase)) return dir.FullName;
                if (Directory.Exists(Path.Combine(dir.FullName, "WTF")) && Directory.Exists(Path.Combine(dir.FullName, "Interface")))
                    return dir.FullName;
                dir = dir.Parent;
            }
            if (Directory.Exists(Path.Combine(selected, "WTF")) || Directory.Exists(Path.Combine(selected, "Interface")))
                return selected;
            return null;
        }

        private static List<string> DetectForeverDirs()
        {
            var roots = new[]
            {
                @"Program Files (x86)\World of Warcraft\_forever_",
                @"Program Files\World of Warcraft\_forever_",
                @"World of Warcraft\_forever_",
                @"Games\World of Warcraft\_forever_"
            };
            var found = new List<string>();
            foreach (var d in new[] { "C:\\", "D:\\", "E:\\", "F:\\", "G:\\" })
            {
                if (!Directory.Exists(d)) continue;
                foreach (var r in roots)
                {
                    var p = Path.Combine(d, r);
                    if (Directory.Exists(p) && !found.Contains(p)) found.Add(p);
                }
            }
            return found;
        }

        private static string AskUsernameDialog(string current)
        {
            using (var f = new Form { Text = "ForeverAH Username", Width = 360, Height = 165, StartPosition = FormStartPosition.CenterScreen, FormBorderStyle = FormBorderStyle.FixedDialog, MaximizeBox = false, MinimizeBox = false, TopMost = true })
            {
                var lbl = new Label { Text = "Enter your username (shown in backend upload logs):", Left = 14, Top = 14, Width = 320 };
                var tb = new TextBox { Left = 14, Top = 38, Width = 316, MaxLength = 64, Text = string.IsNullOrWhiteSpace(current) ? Environment.UserName : current };
                var ok = new Button { Text = "Save", Left = 154, Top = 76, Width = 84, DialogResult = DialogResult.OK };
                var cancel = new Button { Text = "Cancel", Left = 246, Top = 76, Width = 84, DialogResult = DialogResult.Cancel };
                f.Controls.AddRange(new Control[] { lbl, tb, ok, cancel });
                f.AcceptButton = ok;
                f.CancelButton = cancel;
                while (true)
                {
                    if (f.ShowDialog() != DialogResult.OK) return null;
                    var val = (tb.Text ?? "").Trim();
                    if (val.Length > 0) return val;
                    MessageBox.Show("Please enter a username (at least 1 character).", "Username Required", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                }
            }
        }

        private bool PromptUsername(bool firstRun)
        {
            var current = _config != null ? _config.username : "";
            var name = AskUsernameDialog(current);
            if (string.IsNullOrWhiteSpace(name))
            {
                if (firstRun && _config != null && string.IsNullOrWhiteSpace(_config.username))
                    return false;
                return false;
            }
            if (_config != null)
            {
                _config.username = name;
                SaveConfig(_config);
            }
            return true;
        }

        private bool RunSetupWizard(bool firstRun)
        {
            string foreverDir = null;
            var detected = DetectForeverDirs();
            if (detected.Count > 0)
            {
                var ans = MessageBox.Show(
                    "Detected World of Warcraft: Forever at:\n\n" + detected[0] + "\n\nUse this folder?",
                    "ForeverAH Sync v2 Setup",
                    MessageBoxButtons.YesNo,
                    MessageBoxIcon.Question);
                if (ans == DialogResult.Yes) foreverDir = detected[0];
            }

            while (foreverDir == null)
            {
                using (var dlg = new FolderBrowserDialog())
                {
                    dlg.Description = "Select your World of Warcraft or _forever_ installation folder";
                    if (dlg.ShowDialog() != DialogResult.OK) return false;
                    foreverDir = ResolveForeverDir(dlg.SelectedPath);
                    if (foreverDir == null)
                        MessageBox.Show("Could not find _forever_, WTF, or Interface inside that folder.", "Invalid Folder", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                }
            }

            var acctRoot = Path.Combine(foreverDir, "WTF", "Account");
            var accounts = new List<string>();
            if (Directory.Exists(acctRoot))
            {
                accounts = Directory.GetDirectories(acctRoot)
                    .Select(Path.GetFileName)
                    .Where(n => !n.Equals("SavedVariables", StringComparison.OrdinalIgnoreCase))
                    .OrderBy(n => File.Exists(Path.Combine(acctRoot, n, "SavedVariables", "ForeverAH.lua")) ? 0 : 1)
                    .ThenBy(n => n)
                    .ToList();
            }

            string account = accounts.Count == 1 ? accounts[0] : (accounts.Count > 1 ? PickAccount(accounts) : "YOUR_ACCOUNT");
            if (string.IsNullOrWhiteSpace(account)) return false;

            string username = AskUsernameDialog(_config != null ? _config.username : "");
            if (string.IsNullOrWhiteSpace(username)) return false;

            var cfg = new AppConfig
            {
                wow_forever_dir = foreverDir,
                account = account,
                username = username,
                saved_vars_path = Path.Combine(acctRoot, account, "SavedVariables", "ForeverAH.lua"),
                shared_data_lua = Path.Combine(foreverDir, "Interface", "AddOns", "ForeverAH", "SharedData.lua"),
                api_base = (_config != null && !string.IsNullOrWhiteSpace(_config.api_base)) ? _config.api_base : DefaultApiBase,
                poll_seconds = (_config != null && _config.poll_seconds >= 5) ? _config.poll_seconds : 30
            };
            _config = cfg;
            SaveConfig(cfg);
            if (firstRun)
                MessageBox.Show("ForeverAH Sync v2 is configured and will now run quietly in your Windows System Tray!", "Setup Complete", MessageBoxButtons.OK, MessageBoxIcon.Information);
            return true;
        }

        private static string PickAccount(List<string> accounts)
        {
            using (var f = new Form { Text = "Select WoW Account", Width = 340, Height = 220, StartPosition = FormStartPosition.CenterScreen, FormBorderStyle = FormBorderStyle.FixedDialog, MaximizeBox = false, MinimizeBox = false })
            {
                var lb = new ListBox { Left = 14, Top = 14, Width = 296, Height = 110 };
                foreach (var a in accounts) lb.Items.Add(a);
                lb.SelectedIndex = 0;
                var ok = new Button { Text = "Continue", Left = 220, Top = 136, Width = 90, DialogResult = DialogResult.OK };
                f.Controls.Add(lb);
                f.Controls.Add(ok);
                f.AcceptButton = ok;
                return f.ShowDialog() == DialogResult.OK ? lb.SelectedItem.ToString() : null;
            }
        }

        private void PollLoop()
        {
            while (_running)
            {
                try { RunCycle(); }
                catch (Exception ex) { Log("Sync error: " + ex.Message); }
                int waitSec = (_config != null && _config.poll_seconds >= 5) ? _config.poll_seconds : 30;
                _wakeEvent.Wait(TimeSpan.FromSeconds(waitSec));
                _wakeEvent.Reset();
            }
        }

        private static string HttpGetText(string url, int timeoutMs)
        {
            var req = (HttpWebRequest)WebRequest.Create(url);
            req.Method = "GET";
            req.Timeout = timeoutMs;
            req.ReadWriteTimeout = timeoutMs;
            req.AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate;
            using (var resp = (HttpWebResponse)req.GetResponse())
            using (var sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
            {
                return sr.ReadToEnd();
            }
        }

        private static string HttpGetMarket(string url, string ifNoneMatch, out string newEtag, out bool notModified, int timeoutMs)
        {
            newEtag = ifNoneMatch;
            notModified = false;
            var req = (HttpWebRequest)WebRequest.Create(url);
            req.Method = "GET";
            req.Timeout = timeoutMs;
            req.ReadWriteTimeout = timeoutMs;
            req.AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate;
            if (!string.IsNullOrEmpty(ifNoneMatch))
                req.Headers["If-None-Match"] = ifNoneMatch;
            try
            {
                using (var resp = (HttpWebResponse)req.GetResponse())
                {
                    var et = resp.Headers["ETag"];
                    if (!string.IsNullOrEmpty(et)) newEtag = et;
                    using (var sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
                    {
                        return sr.ReadToEnd();
                    }
                }
            }
            catch (WebException wex)
            {
                var hr = wex.Response as HttpWebResponse;
                if (hr != null && hr.StatusCode == HttpStatusCode.NotModified)
                {
                    notModified = true;
                    return null;
                }
                throw;
            }
        }

        private void RunCycle()
        {
            bool manual = _manualSyncRequested;
            _manualSyncRequested = false;

            UpdateTray("syncing");
            string api = _config.api_base.TrimEnd('/');
            string clock = DateTime.Now.ToString("HH:mm:ss");

            try
            {
                HttpGetText(api + "/health", 10000);
            }
            catch (Exception ex)
            {
                bool wasOnline = _apiOnline != false;
                _apiOnline = false;
                _statusLine = "API Offline (" + clock + ")";
                UpdateTray("offline");
                Log("API offline at " + api + " (" + ex.Message + ")");
                if (wasOnline) Notify("ForeverAH API Offline", "Cannot reach " + api);
                return;
            }

            if (_apiOnline == false) Notify("ForeverAH API Connected", "Reconnected to " + api);
            _apiOnline = true;

            if (!File.Exists(_config.saved_vars_path))
            {
                _statusLine = "Waiting for first WoW scan (/reload)";
                UpdateTray("waiting");
                return;
            }

            var db = LuaParser.ParseForeverAHDB(File.ReadAllText(_config.saved_vars_path));
            if (db == null)
            {
                _statusLine = "Waiting for ForeverAHDB";
                UpdateTray("waiting");
                return;
            }

            // Upload pending scans
            UploadPending(db, api);

            // Discover markets
            var markets = new HashSet<string>(StringComparer.Ordinal);
            if (db.ContainsKey("lastMarket") && db["lastMarket"] is string)
            {
                var lm = (string)db["lastMarket"];
                if (!string.IsNullOrWhiteSpace(lm) && !lm.StartsWith("-")) markets.Add(lm);
            }
            if (db.ContainsKey("knownMarkets") && db["knownMarkets"] is Dictionary<string, object>)
            {
                var km = (Dictionary<string, object>)db["knownMarkets"];
                foreach (var kv in km)
                    if (kv.Value is bool && (bool)kv.Value && !kv.Key.StartsWith("-")) markets.Add(kv.Key);
            }

            bool anyChanged = false;
            int activeCount = 0;
            bool fileMissing = !File.Exists(_config.shared_data_lua);

            foreach (var mkt in markets)
            {
                try
                {
                    string prevEtag = null;
                    _marketEtags.TryGetValue(mkt, out prevEtag);
                    string url = api + "/api/prices/" + Uri.EscapeDataString(mkt);
                    long prevTs = 0;
                    if (!manual && !fileMissing && _marketUpdatedAt.TryGetValue(mkt, out prevTs) && prevTs > 0)
                    {
                        url += "?since=" + prevTs;
                    }

                    string newEtag;
                    bool notModified;
                    var body = HttpGetMarket(url, (manual || fileMissing) ? null : prevEtag, out newEtag, out notModified, 25000);
                    if (notModified)
                    {
                        if (_marketDataCache.ContainsKey(mkt)) activeCount++;
                        continue;
                    }

                    var data = _json.Deserialize<Dictionary<string, object>>(body);
                    if (data != null)
                    {
                        long newTs = data.ContainsKey("updatedAt") ? SharedDataWriter.ToLong(data["updatedAt"]) : 0;
                        long oldTs = 0;
                        _marketUpdatedAt.TryGetValue(mkt, out oldTs);
                        if (newTs != oldTs || !_marketDataCache.ContainsKey(mkt) || manual || fileMissing)
                            anyChanged = true;

                        _marketDataCache[mkt] = data;
                        _marketUpdatedAt[mkt] = newTs;
                        if (!string.IsNullOrEmpty(newEtag)) _marketEtags[mkt] = newEtag;
                        activeCount++;
                        CheckAlerts(db, mkt, data);
                    }
                }
                catch (Exception ex) { Log("Fetch failed for " + mkt + ": " + ex.Message); }
            }

            if (activeCount > 0 && (anyChanged || manual || fileMissing))
            {
                var toWrite = new Dictionary<string, Dictionary<string, object>>(StringComparer.Ordinal);
                foreach (var mkt in markets)
                {
                    Dictionary<string, object> d;
                    if (_marketDataCache.TryGetValue(mkt, out d)) toWrite[mkt] = d;
                }
                var lua = SharedDataWriter.Render(toWrite);
                SharedDataWriter.WriteAtomic(_config.shared_data_lua, lua);
                Log("Synced " + toWrite.Count + " market(s) -> SharedData.lua (" + lua.Length + " bytes)");
                _statusLine = "Synced " + toWrite.Count + " market(s) at " + clock;
            }
            else if (activeCount > 0)
            {
                _statusLine = "Up to date (" + activeCount + " market(s)) at " + clock;
            }
            else
            {
                _statusLine = "No market data yet at " + clock;
            }

            SaveState();
            UpdateTray("online");
        }

        private void UploadPending(Dictionary<string, object> db, string api)
        {
            if (!db.ContainsKey("pendingScans")) return;
            var pending = db["pendingScans"] as Dictionary<string, object>;
            if (pending == null) return;

            foreach (var kv in pending)
            {
                var scan = kv.Value as Dictionary<string, object>;
                if (scan == null || !scan.ContainsKey("market") || !scan.ContainsKey("ts") || !scan.ContainsKey("items")) continue;
                var market = scan["market"].ToString();
                var ts = SharedDataWriter.ToLong(scan["ts"]);
                var scanId = scan.ContainsKey("id") ? scan["id"].ToString() : market + "-" + ts;
                if (_state.uploaded_scans.Contains(scanId)) continue;

                var itemsDict = scan["items"] as Dictionary<string, object>;
                if (itemsDict == null || itemsDict.Count == 0) { _state.uploaded_scans.Add(scanId); continue; }

                var itemsList = new List<Dictionary<string, object>>();
                foreach (var iv in itemsDict)
                {
                    long itemId;
                    if (!long.TryParse(iv.Key, out itemId) || itemId <= 0) continue;
                    var rec = iv.Value as Dictionary<string, object>;
                    if (rec == null) continue;
                    long p = SharedDataWriter.ToLong(rec.ContainsKey("p") ? rec["p"] : 0);
                    long q = SharedDataWriter.ToLong(rec.ContainsKey("q") ? rec["q"] : 0);
                    if (p <= 0) continue;
                    var entry = new Dictionary<string, object> { { "item_id", itemId }, { "min_price", p }, { "qty", q } };
                    if (rec.ContainsKey("n") && rec["n"] != null) entry["name"] = rec["n"].ToString();
                    itemsList.Add(entry);
                }
                if (itemsList.Count == 0) { _state.uploaded_scans.Add(scanId); continue; }

                var uploadBody = new Dictionary<string, object> { { "market", market }, { "ts", ts }, { "items", itemsList } };
                if (_config != null && !string.IsNullOrWhiteSpace(_config.username))
                    uploadBody["username"] = _config.username.Trim();
                var payload = _json.Serialize(uploadBody);
                try
                {
                    var req = (HttpWebRequest)WebRequest.Create(api + "/api/upload");
                    req.Method = "POST";
                    req.ContentType = "application/json";
                    if (_config != null && !string.IsNullOrWhiteSpace(_config.username))
                        req.Headers["X-ForeverAH-User"] = _config.username.Trim();
                    var bytes = Encoding.UTF8.GetBytes(payload);
                    req.ContentLength = bytes.Length;
                    using (var st = req.GetRequestStream()) st.Write(bytes, 0, bytes.Length);
                    using (var resp = (HttpWebResponse)req.GetResponse())
                    {
                        _state.uploaded_scans.Add(scanId);
                        Log("Uploaded scan " + scanId + " (" + itemsList.Count + " items)");
                    }
                }
                catch (WebException wex)
                {
                    var hr = wex.Response as HttpWebResponse;
                    if (hr != null && hr.StatusCode == HttpStatusCode.BadRequest)
                    {
                        _state.uploaded_scans.Add(scanId);
                        Log("Skipped expired/rejected scan " + scanId + " (HTTP 400)");
                    }
                    else Log("Upload failed for " + scanId + ": " + wex.Message);
                }
            }
        }

        private void CheckAlerts(Dictionary<string, object> db, string market, Dictionary<string, object> payload)
        {
            if (!db.ContainsKey("watchlist")) return;
            var allWl = db["watchlist"] as Dictionary<string, object>;
            if (allWl == null || !allWl.ContainsKey(market)) return;
            var mktWl = allWl[market] as Dictionary<string, object>;
            var items = payload.ContainsKey("items") ? payload["items"] as Dictionary<string, object> : null;
            if (mktWl == null || items == null) return;

            long mktTs = payload.ContainsKey("updatedAt") ? SharedDataWriter.ToLong(payload["updatedAt"]) : 0;
            foreach (var w in mktWl)
            {
                var cfg = w.Value as Dictionary<string, object>;
                if (cfg == null || !items.ContainsKey(w.Key)) continue;
                var data = items[w.Key] as Dictionary<string, object>;
                if (data == null) continue;
                long cur = SharedDataWriter.ToLong(data.ContainsKey("current") ? data["current"] : 0);
                if (cur <= 0) continue;
                long ts = data.ContainsKey("ts") ? SharedDataWriter.ToLong(data["ts"]) : mktTs;

                var hits = new List<string>();
                foreach (var pair in new[] { Tuple.Create("h24", "24h HIGH"), Tuple.Create("d7", "7d HIGH"), Tuple.Create("d30", "30d HIGH") })
                {
                    if (cfg.ContainsKey(pair.Item1) && cfg[pair.Item1] is bool && (bool)cfg[pair.Item1] && data.ContainsKey(pair.Item1) && data[pair.Item1] is Dictionary<string, object>)
                    {
                        var st = (Dictionary<string, object>)data[pair.Item1];
                        long hi = SharedDataWriter.ToLong(st.ContainsKey("high") ? st["high"] : 0);
                        if (hi > 0 && cur >= hi) hits.Add(pair.Item2);
                    }
                }
                if (hits.Count == 0) continue;
                var key = market + ":" + w.Key + ":" + ts + ":" + string.Join(",", hits);
                if (_state.sent_alerts.Contains(key)) continue;
                _state.sent_alerts.Add(key);
                var name = data.ContainsKey("name") && data["name"] != null ? data["name"].ToString() : ("Item #" + w.Key);
                Notify("ForeverAH Price High (" + market + ")", name + " hit " + string.Join(", ", hits) + "! (" + FormatGold(cur) + ")");
            }
        }

        private static string FormatGold(long copper)
        {
            long g = copper / 10000, s = (copper % 10000) / 100, c = copper % 100;
            if (g > 0) return g + "g " + s.ToString("00") + "s " + c.ToString("00") + "c";
            if (s > 0) return s + "s " + c.ToString("00") + "c";
            return c + "c";
        }

        private void ShowLogWindow()
        {
            if (_logForm != null && !_logForm.IsDisposed) { _logForm.BringToFront(); return; }
            _logForm = new Form
            {
                Text = "ForeverAH Sync v2.0 — Status & Logs",
                Width = 720,
                Height = 420,
                BackColor = Color.FromArgb(11, 17, 32),
                StartPosition = FormStartPosition.CenterScreen
            };

            var apiLbl = new Label { Left = 12, Top = 10, Width = 680, Font = new Font("Segoe UI", 10, FontStyle.Bold), ForeColor = Color.FromArgb(251, 191, 36) };
            var statusLbl = new Label { Left = 12, Top = 32, Width = 680, Font = new Font("Segoe UI", 9), ForeColor = Color.FromArgb(203, 213, 225) };
            var box = new TextBox
            {
                Left = 12, Top = 60, Width = 680, Height = 275,
                Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical,
                BackColor = Color.FromArgb(15, 23, 42), ForeColor = Color.FromArgb(226, 232, 240),
                Font = new Font("Consolas", 9), Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right
            };
            var syncBtn = new Button { Text = "Sync Now", Left = 12, Top = 345, Width = 100, BackColor = Color.FromArgb(30, 41, 59), ForeColor = Color.White, FlatStyle = FlatStyle.Flat };
            syncBtn.Click += (s, e) => { Log("Manual sync requested."); _manualSyncRequested = true; _wakeEvent.Set(); };
            var closeBtn = new Button { Text = "Close", Left = 592, Top = 345, Width = 100, BackColor = Color.FromArgb(30, 41, 59), ForeColor = Color.White, FlatStyle = FlatStyle.Flat };
            closeBtn.Click += (s, e) => _logForm.Close();

            Action refresh = () =>
            {
                if (_apiOnline == true) { apiLbl.Text = "API Server: ONLINE (" + _config.api_base + ")"; apiLbl.ForeColor = Color.FromArgb(74, 222, 128); }
                else if (_apiOnline == false) { apiLbl.Text = "API Server: OFFLINE (" + _config.api_base + ")"; apiLbl.ForeColor = Color.FromArgb(248, 113, 113); }
                else { apiLbl.Text = "API Server: CHECKING (" + _config.api_base + ")"; apiLbl.ForeColor = Color.FromArgb(251, 191, 36); }
                statusLbl.Text = "Status: " + _statusLine;
                lock (_logLock) box.Text = string.Join(Environment.NewLine, _logs);
                box.SelectionStart = box.Text.Length;
                box.ScrollToCaret();
            };

            var timer = new System.Windows.Forms.Timer { Interval = 2000 };
            timer.Tick += (s, e) => { if (!_logForm.IsDisposed) refresh(); };
            _logForm.FormClosed += (s, e) => timer.Stop();

            _logForm.Controls.AddRange(new Control[] { apiLbl, statusLbl, box, syncBtn, closeBtn });
            refresh();
            timer.Start();
            _logForm.Show();
        }

        private void QuitApp()
        {
            _running = false;
            _wakeEvent.Set();
            _tray.Visible = false;
            ExitThread();
        }
    }

    internal static class Program
    {
        [STAThread]
        private static void Main(string[] args)
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            bool forceSetup = args.Any(a => a.Equals("--setup", StringComparison.OrdinalIgnoreCase) || a.Equals("--reconfigure", StringComparison.OrdinalIgnoreCase));
            Application.Run(new TrayApp(forceSetup));
        }
    }
}

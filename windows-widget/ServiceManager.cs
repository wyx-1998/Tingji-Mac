using System.Diagnostics;
using System.IO;
using System.Net.Sockets;
using System.Text;
using System.Text.RegularExpressions;

namespace YajiMeeting;

public enum ServiceStatusKind
{
    Stopped,
    Starting,
    Running,
    Stopping,
    Error
}

public sealed record ServiceState(ServiceStatusKind Kind, int? Pid = null, string? ErrorMessage = null)
{
    public bool IsRunning => Kind == ServiceStatusKind.Running;
    public bool IsBusy => Kind is ServiceStatusKind.Starting or ServiceStatusKind.Stopping;
}

public sealed record ServerEndpoint(string Scheme, string Host, int Port)
{
    public string OpenHost =>
        (Host == "0.0.0.0" || Host == "::" || string.IsNullOrWhiteSpace(Host)) ? "localhost" : Host;

    public string BaseUrl => $"{Scheme}://{OpenHost}:{Port}";
    public string LiveUrl => $"{Scheme}://{OpenHost}:{Port}/live";
    public string LiveAutoStartUrl => $"{Scheme}://{OpenHost}:{Port}/live?autostart=1";
}

public sealed class ServiceManager : IDisposable
{
    public string ProjectDir { get; }
    public bool IsInstalledMode { get; }
    public string UserHomeDir { get; }
    public string ConfigFilePath { get; }
    public ServiceState State { get; private set; } = new(ServiceStatusKind.Stopped);
    public ServerEndpoint Endpoint { get; private set; }
    public string? LastMessage { get; private set; }

    public event Action? StateChanged;

    private readonly System.Threading.Timer _pollTimer;
    private readonly object _sync = new();
    private bool _disposed;

    public ServiceManager(string projectDir)
    {
        ProjectDir = projectDir;
        UserHomeDir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "YajiMeeting"
        );
        IsInstalledMode = File.Exists(Path.Combine(projectDir, "python", "python.exe"))
            && !Directory.Exists(Path.Combine(projectDir, ".git"));
        ConfigFilePath = IsInstalledMode
            ? Path.Combine(UserHomeDir, "config.yaml")
            : Path.Combine(projectDir, "config.yaml");

        if (IsInstalledMode)
        {
            EnsureInstalledUserConfig();
        }

        Endpoint = ReadEndpoint(ConfigFilePath);
        RefreshStatus();
        _pollTimer = new System.Threading.Timer(_ => RefreshStatus(), null, TimeSpan.FromSeconds(2.5), TimeSpan.FromSeconds(2.5));
    }

    private string LogsDir => IsInstalledMode
        ? Path.Combine(UserHomeDir, "logs")
        : Path.Combine(ProjectDir, "logs");

    private string PidFilePath => Path.Combine(LogsDir, "tingji.pid");
    private string LogFilePath => Path.Combine(LogsDir, "tingji.out");

    private void EnsureInstalledUserConfig()
    {
        try
        {
            Directory.CreateDirectory(UserHomeDir);
            Directory.CreateDirectory(Path.Combine(UserHomeDir, "data"));
            Directory.CreateDirectory(Path.Combine(UserHomeDir, "models"));
            Directory.CreateDirectory(LogsDir);

            if (File.Exists(ConfigFilePath)) return;
            var examplePath = Path.Combine(ProjectDir, "config.yaml.example");
            if (!File.Exists(examplePath)) return;

            var text = File.ReadAllText(examplePath, Encoding.UTF8);
            var dataDirYaml = Path.Combine(UserHomeDir, "data").Replace("\\", "/");
            var modelsDirYaml = Path.Combine(UserHomeDir, "models").Replace("\\", "/");
            text = Regex.Replace(text, @"(?m)^(\s+data_dir:\s*).*$", $"$1\"{dataDirYaml}\"");
            text = Regex.Replace(text, @"(?m)^(\s+cache_dir:\s*).*$", $"$1\"{modelsDirYaml}\"");
            File.WriteAllText(ConfigFilePath, text, Encoding.UTF8);
        }
        catch
        {
            // Backend will still fall back to config.yaml.example if needed
        }
    }

    private string? ResolvePythonExecutable()
    {
        var candidates = new[]
        {
            Path.Combine(ProjectDir, ".venv", "Scripts", "python.exe"),
            Path.Combine(ProjectDir, "venv", "Scripts", "python.exe"),
            Path.Combine(ProjectDir, "python", "python.exe"),
        };
        foreach (var c in candidates)
        {
            if (File.Exists(c)) return c;
        }
        return null;
    }

    private void SetState(ServiceState next, string? message = null)
    {
        bool changed;
        lock (_sync)
        {
            changed = State != next || LastMessage != message;
            State = next;
            LastMessage = message;
        }
        if (changed)
        {
            StateChanged?.Invoke();
        }
    }

    public void RefreshStatus()
    {
        if (_disposed || State.IsBusy) return;
        Endpoint = ReadEndpoint(ConfigFilePath);

        var pid = ReadRunningPid();
        if (pid.HasValue)
        {
            SetState(new ServiceState(ServiceStatusKind.Running, pid.Value));
            return;
        }

        if (IsPortListening(Endpoint.Port))
        {
            SetState(new ServiceState(ServiceStatusKind.Running));
            return;
        }

        if (State.Kind != ServiceStatusKind.Error)
        {
            SetState(new ServiceState(ServiceStatusKind.Stopped));
        }
    }

    public void ToggleService()
    {
        if (State.IsBusy) return;
        if (State.IsRunning) StopService();
        else StartService();
    }

    public void StartService(Action? onReady = null)
    {
        if (_disposed || State.IsBusy) return;
        Endpoint = ReadEndpoint(ConfigFilePath);

        var existingPid = ReadRunningPid();
        if (existingPid.HasValue || IsPortListening(Endpoint.Port))
        {
            SetState(new ServiceState(ServiceStatusKind.Running, existingPid));
            onReady?.Invoke();
            return;
        }

        SetState(new ServiceState(ServiceStatusKind.Starting));

        _ = Task.Run(async () =>
        {
            var py = ResolvePythonExecutable();
            if (py == null)
            {
                SetState(
                    new ServiceState(ServiceStatusKind.Error, ErrorMessage: "未找到 .venv\\Scripts\\python.exe，请先运行 scripts\\windows\\setup.ps1"),
                    "未找到 Python 虚拟环境"
                );
                return;
            }

            try
            {
                Directory.CreateDirectory(LogsDir);

                var args = new StringBuilder();
                args.Append("-m uvicorn app.main:app");
                args.Append($" --host {Endpoint.Host} --port {Endpoint.Port}");

                // Pass SSL cert/key if configured in config.yaml
                var (sslEnabled, certPath, keyPath) = ReadSslConfig(ConfigFilePath);
                if (sslEnabled && !string.IsNullOrEmpty(certPath) && !string.IsNullOrEmpty(keyPath))
                {
                    var certBase = IsInstalledMode ? UserHomeDir : ProjectDir;
                    var absCert = Path.IsPathRooted(certPath) ? certPath : Path.Combine(certBase, certPath);
                    var absKey = Path.IsPathRooted(keyPath) ? keyPath : Path.Combine(certBase, keyPath);
                    if (File.Exists(absCert) && File.Exists(absKey))
                    {
                        args.Append($" --ssl-certfile \"{absCert}\" --ssl-keyfile \"{absKey}\"");
                    }
                }

                var psi = new ProcessStartInfo
                {
                    FileName = py,
                    Arguments = args.ToString(),
                    WorkingDirectory = ProjectDir,
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true,
                    StandardOutputEncoding = Encoding.UTF8,
                    StandardErrorEncoding = Encoding.UTF8,
                };
                psi.Environment["PYTHONUTF8"] = "1";
                psi.Environment["PYTHONIOENCODING"] = "utf-8";
                psi.Environment["PYTHONNOUSERSITE"] = "1";
                psi.Environment["NUMBA_THREADING_LAYER"] = "workqueue";
                if (IsInstalledMode)
                {
                    psi.Environment["YAJI_CONFIG"] = ConfigFilePath;
                }

                // Prepend bundled bin/ folder so ffmpeg.exe is discovered automatically
                var binDir = Path.Combine(ProjectDir, "bin");
                if (Directory.Exists(binDir))
                {
                    var existingPath = Environment.GetEnvironmentVariable("PATH") ?? "";
                    psi.Environment["PATH"] = binDir + ";" + existingPath;
                }

                var proc = new Process { StartInfo = psi, EnableRaisingEvents = true };
                var logLock = new object();
                File.WriteAllText(LogFilePath, $"[{DateTime.Now:yyyy-MM-dd HH:mm:ss}] Starting Yaji backend: {py} {args}\r\n", Encoding.UTF8);

                void AppendLog(string? line)
                {
                    if (line == null) return;
                    lock (logLock)
                    {
                        try { File.AppendAllText(LogFilePath, line + "\r\n", Encoding.UTF8); } catch { }
                    }
                }

                proc.OutputDataReceived += (_, e) => AppendLog(e.Data);
                proc.ErrorDataReceived += (_, e) => AppendLog(e.Data);

                if (!proc.Start())
                {
                    SetState(new ServiceState(ServiceStatusKind.Error, ErrorMessage: "无法启动 Python 后台进程"));
                    return;
                }

                proc.BeginOutputReadLine();
                proc.BeginErrorReadLine();

                int pid = proc.Id;
                File.WriteAllText(PidFilePath, pid.ToString());

                bool ready = false;
                for (int i = 0; i < 40; i++)
                {
                    await Task.Delay(500);
                    if (proc.HasExited) break;
                    if (IsPortListening(Endpoint.Port))
                    {
                        ready = true;
                        break;
                    }
                }

                if (!proc.HasExited)
                {
                    SetState(
                        new ServiceState(ServiceStatusKind.Running, pid),
                        ready ? null : "进程已启动，端口初始化中"
                    );
                    onReady?.Invoke();
                }
                else
                {
                    var tail = ReadLastLogLine() ?? "启动后异常退出，请查看日志";
                    TryDeleteFile(PidFilePath);
                    SetState(new ServiceState(ServiceStatusKind.Error, ErrorMessage: tail), tail);
                }
            }
            catch (Exception ex)
            {
                SetState(new ServiceState(ServiceStatusKind.Error, ErrorMessage: ex.Message), ex.Message);
            }
        });
    }

    public void StopService(Action? onStopped = null)
    {
        if (State.IsBusy)
        {
            onStopped?.Invoke();
            return;
        }

        int? knownPid = State.Pid ?? ReadRunningPid();
        SetState(new ServiceState(ServiceStatusKind.Stopping));

        _ = Task.Run(async () =>
        {
            var candidates = new HashSet<int>();
            if (knownPid.HasValue) candidates.Add(knownPid.Value);
            var filePid = ReadPidFile();
            if (filePid.HasValue) candidates.Add(filePid.Value);

            foreach (var pid in candidates)
            {
                if (!IsYajiProcess(pid)) continue;
                try
                {
                    using var p = Process.GetProcessById(pid);
                    p.Kill(entireProcessTree: true);
                    p.WaitForExit(3000);
                }
                catch
                {
                    // Process already exited
                }
            }

            await Task.Delay(200);
            TryDeleteFile(PidFilePath);
            SetState(new ServiceState(ServiceStatusKind.Stopped));
            onStopped?.Invoke();
        });
    }

    public void StopServiceSync()
    {
        var pid = State.Pid ?? ReadPidFile();
        if (pid.HasValue && IsYajiProcess(pid.Value))
        {
            try
            {
                using var p = Process.GetProcessById(pid.Value);
                p.Kill(entireProcessTree: true);
                p.WaitForExit(2000);
            }
            catch { }
        }
        TryDeleteFile(PidFilePath);
    }

    public void OpenLogFile()
    {
        try
        {
            if (!File.Exists(LogFilePath))
            {
                Directory.CreateDirectory(Path.GetDirectoryName(LogFilePath)!);
                File.WriteAllText(LogFilePath, "暂无日志输出\r\n", Encoding.UTF8);
            }
            Process.Start(new ProcessStartInfo(LogFilePath) { UseShellExecute = true });
        }
        catch { }
    }

    public void OpenProjectFolder()
    {
        try
        {
            var dir = IsInstalledMode ? UserHomeDir : ProjectDir;
            Directory.CreateDirectory(dir);
            Process.Start(new ProcessStartInfo("explorer.exe", $"\"{dir}\"") { UseShellExecute = true });
        }
        catch { }
    }

    private int? ReadPidFile()
    {
        try
        {
            if (!File.Exists(PidFilePath)) return null;
            var text = File.ReadAllText(PidFilePath).Trim();
            return int.TryParse(text, out int pid) && pid > 0 ? pid : null;
        }
        catch
        {
            return null;
        }
    }

    private int? ReadRunningPid()
    {
        var pid = ReadPidFile();
        if (!pid.HasValue) return null;
        return IsYajiProcess(pid.Value) ? pid : null;
    }

    private bool IsYajiProcess(int pid)
    {
        try
        {
            using var p = Process.GetProcessById(pid);
            if (p.HasExited) return false;
            var name = p.ProcessName.ToLowerInvariant();
            if (name is not ("python" or "pythonw" or "uvicorn")) return false;

            var exePath = NativeInterop.TryGetProcessExecutablePath(pid);
            if (!string.IsNullOrEmpty(exePath))
            {
                var normProject = Path.GetFullPath(ProjectDir).TrimEnd('\\') + "\\";
                var normExe = Path.GetFullPath(exePath);
                if (normExe.StartsWith(normProject, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
            // Fallback when using global uv python outside .venv
            return true;
        }
        catch
        {
            return false;
        }
    }

    private static bool IsPortListening(int port)
    {
        try
        {
            using var tcp = new TcpClient();
            var task = tcp.ConnectAsync("127.0.0.1", port);
            return task.Wait(350) && tcp.Connected;
        }
        catch
        {
            return false;
        }
    }

    private string? ReadLastLogLine()
    {
        try
        {
            if (!File.Exists(LogFilePath)) return null;
            var lines = File.ReadAllLines(LogFilePath);
            for (int i = lines.Length - 1; i >= 0; i--)
            {
                var trimmed = lines[i].Trim();
                if (!string.IsNullOrEmpty(trimmed)) return trimmed;
            }
        }
        catch { }
        return null;
    }

    private static void TryDeleteFile(string path)
    {
        try { if (File.Exists(path)) File.Delete(path); } catch { }
    }

    public static string DiscoverProjectDir(string? savedDir)
    {
        static bool LooksLikeProject(string? dir) =>
            !string.IsNullOrWhiteSpace(dir)
            && File.Exists(Path.Combine(dir, "app", "main.py"))
            && File.Exists(Path.Combine(dir, "pyproject.toml"));

        var env = Environment.GetEnvironmentVariable("YAJI_PROJECT_DIR")
            ?? Environment.GetEnvironmentVariable("TINGJI_PROJECT_DIR");
        if (LooksLikeProject(env)) return Path.GetFullPath(env!);

        // Installed bundle always owns its adjacent app/ + python/ runtime
        var baseDir = AppContext.BaseDirectory;
        if (LooksLikeProject(baseDir) && File.Exists(Path.Combine(baseDir, "python", "python.exe")))
        {
            return Path.GetFullPath(baseDir);
        }

        if (LooksLikeProject(savedDir)) return Path.GetFullPath(savedDir!);

        var dir = baseDir;
        for (int i = 0; i < 6 && !string.IsNullOrEmpty(dir); i++)
        {
            if (LooksLikeProject(dir)) return Path.GetFullPath(dir);
            dir = Directory.GetParent(dir.TrimEnd('\\', '/'))?.FullName;
        }

        var cwd = Environment.CurrentDirectory;
        if (LooksLikeProject(cwd)) return Path.GetFullPath(cwd);

        return AppContext.BaseDirectory;
    }

    private static ServerEndpoint ReadEndpoint(string configPath)
    {
        string host = "0.0.0.0";
        int port = 8000;
        bool sslEnabled = false;
        try
        {
            if (File.Exists(configPath))
            {
                var text = File.ReadAllText(configPath);
                var serverBlock = ExtractSection(text, "server");
                if (!string.IsNullOrEmpty(serverBlock))
                {
                    var hm = Regex.Match(serverBlock, @"(?m)^\s+host:\s*[""']?([^""'#\r\n]+)[""']?");
                    if (hm.Success) host = hm.Groups[1].Value.Trim();

                    var pm = Regex.Match(serverBlock, @"(?m)^\s+port:\s*(\d+)");
                    if (pm.Success && int.TryParse(pm.Groups[1].Value, out int parsedPort) && parsedPort > 0)
                        port = parsedPort;

                    var sslBlock = Regex.Match(serverBlock, @"(?ms)^\s+ssl:\s*\r?\n((?:\s{4,}.*\r?\n?)*)");
                    if (sslBlock.Success)
                    {
                        var em = Regex.Match(sslBlock.Groups[1].Value, @"(?m)^\s+enabled:\s*(true|false)", RegexOptions.IgnoreCase);
                        if (em.Success) sslEnabled = string.Equals(em.Groups[1].Value, "true", StringComparison.OrdinalIgnoreCase);
                    }
                }
            }
        }
        catch { }

        return new ServerEndpoint(sslEnabled ? "https" : "http", host, port);
    }

    private static (bool enabled, string? cert, string? key) ReadSslConfig(string configPath)
    {
        try
        {
            if (!File.Exists(configPath)) return (false, null, null);
            var serverBlock = ExtractSection(File.ReadAllText(configPath), "server");
            if (string.IsNullOrEmpty(serverBlock)) return (false, null, null);
            var sslBlock = Regex.Match(serverBlock, @"(?ms)^\s+ssl:\s*\r?\n((?:\s{4,}.*\r?\n?)*)");
            if (!sslBlock.Success) return (false, null, null);
            var body = sslBlock.Groups[1].Value;
            var em = Regex.Match(body, @"(?m)^\s+enabled:\s*(true|false)", RegexOptions.IgnoreCase);
            bool enabled = em.Success && string.Equals(em.Groups[1].Value, "true", StringComparison.OrdinalIgnoreCase);
            var cm = Regex.Match(body, @"(?m)^\s+cert:\s*[""']?([^""'#\r\n]+)[""']?");
            var km = Regex.Match(body, @"(?m)^\s+key:\s*[""']?([^""'#\r\n]+)[""']?");
            return (enabled, cm.Success ? cm.Groups[1].Value.Trim() : null, km.Success ? km.Groups[1].Value.Trim() : null);
        }
        catch
        {
            return (false, null, null);
        }
    }

    private static string ExtractSection(string yaml, string sectionName)
    {
        var m = Regex.Match(yaml, $@"(?ms)^{Regex.Escape(sectionName)}:\s*\r?\n((?:(?:[ \t]+.*|)\r?\n?)*)");
        return m.Success ? m.Groups[1].Value : "";
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _pollTimer.Dispose();
    }
}

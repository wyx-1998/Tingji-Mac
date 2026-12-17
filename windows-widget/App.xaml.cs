using System.Threading;
using System.Windows;
using WinForms = System.Windows.Forms;

namespace YajiMeeting;

public partial class App : System.Windows.Application
{
    private const string MutexName = "Local\\YajiMeeting_SingleInstance_v1";
    private const string RevealEventName = "Local\\YajiMeeting_RevealEvent_v1";

    private Mutex? _singleInstanceMutex;
    private EventWaitHandle? _revealEvent;
    private CancellationTokenSource? _revealCts;

    private AppSettings _settings = null!;
    private ServiceManager _manager = null!;
    private MainWebWindow _mainWindow = null!;
    private WidgetWindow _widgetWindow = null!;
    private WinForms.NotifyIcon? _trayIcon;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        _singleInstanceMutex = new Mutex(true, MutexName, out bool isFirstInstance);
        if (!isFirstInstance)
        {
            try
            {
                using var ev = EventWaitHandle.OpenExisting(RevealEventName);
                ev.Set();
            }
            catch { }
            Shutdown();
            return;
        }

        _revealEvent = new EventWaitHandle(false, EventResetMode.AutoReset, RevealEventName);
        _revealCts = new CancellationTokenSource();
        StartRevealListener(_revealCts.Token);

        _settings = AppSettings.Load();
        var projectDir = ServiceManager.DiscoverProjectDir(_settings.ProjectDir);
        if (_settings.ProjectDir != projectDir)
        {
            _settings.ProjectDir = projectDir;
            _settings.Save();
        }

        _manager = new ServiceManager(projectDir);
        _mainWindow = new MainWebWindow(_manager);
        _widgetWindow = new WidgetWindow(
            _manager,
            _settings,
            onOpenLive: () => OpenLive(),
            onOpenHome: () => OpenHome(),
            onHideToTray: () => _widgetWindow.Hide(),
            onQuit: () => QuitApp()
        );

        SetupTrayIcon();
        _manager.StateChanged += () => Dispatcher.BeginInvoke(UpdateTrayMenuAndTooltip);

        _widgetWindow.Show();
        UpdateTrayMenuAndTooltip();
    }

    private void StartRevealListener(CancellationToken token)
    {
        _ = Task.Run(() =>
        {
            while (!token.IsCancellationRequested)
            {
                if (_revealEvent != null && _revealEvent.WaitOne(500))
                {
                    Dispatcher.BeginInvoke(() =>
                    {
                        _widgetWindow.Show();
                        _widgetWindow.Activate();
                    });
                }
            }
        }, token);
    }

    private void OpenLive()
    {
        _mainWindow.Open(_manager.Endpoint.LiveAutoStartUrl, MainWindowMode.Companion);
    }

    private void OpenHome()
    {
        _mainWindow.Open(_manager.Endpoint.BaseUrl, MainWindowMode.Full);
    }

    private void SetupTrayIcon()
    {
        _trayIcon = new WinForms.NotifyIcon
        {
            Icon = NativeInterop.CreateBrandIcon(32),
            Text = "伢记 · 小伢儿的会议助手",
            Visible = true
        };
        _trayIcon.DoubleClick += (_, _) => Dispatcher.BeginInvoke(() =>
        {
            if (_widgetWindow.IsVisible)
            {
                _widgetWindow.Activate();
            }
            else
            {
                _widgetWindow.Show();
                _widgetWindow.Activate();
            }
        });
    }

    private void UpdateTrayMenuAndTooltip()
    {
        if (_trayIcon == null) return;

        var st = _manager.State;
        _trayIcon.Text = st.Kind switch
        {
            ServiceStatusKind.Running => $"伢记 · 运行中 (:{_manager.Endpoint.Port})",
            ServiceStatusKind.Starting => "伢记 · 正在启动…",
            ServiceStatusKind.Stopping => "伢记 · 正在停止…",
            ServiceStatusKind.Error => "伢记 · 启动异常",
            _ => "伢记 · 待机中"
        };

        var menu = new WinForms.ContextMenuStrip();
        menu.Items.Add("● 开始实时记录", null, (_, _) => Dispatcher.BeginInvoke(OpenLive));
        menu.Items.Add("历史会议", null, (_, _) => Dispatcher.BeginInvoke(OpenHome));
        menu.Items.Add(new WinForms.ToolStripSeparator());

        var toggleWidgetLabel = _widgetWindow.IsVisible ? "隐藏桌面小组件" : "显示桌面小组件";
        menu.Items.Add(toggleWidgetLabel, null, (_, _) => Dispatcher.BeginInvoke(() =>
        {
            if (_widgetWindow.IsVisible) _widgetWindow.Hide();
            else { _widgetWindow.Show(); _widgetWindow.Activate(); }
            UpdateTrayMenuAndTooltip();
        }));

        var svcItem = new WinForms.ToolStripMenuItem(st.IsRunning ? "停止后台服务" : "启动后台服务")
        {
            Enabled = !st.IsBusy
        };
        svcItem.Click += (_, _) => _manager.ToggleService();
        menu.Items.Add(svcItem);

        var autoEnabled = AutoStartManager.IsEnabled();
        var autoItem = new WinForms.ToolStripMenuItem("开机自动进驻桌面") { Checked = autoEnabled };
        autoItem.Click += (_, _) =>
        {
            AutoStartManager.SetEnabled(!autoEnabled);
            UpdateTrayMenuAndTooltip();
        };
        menu.Items.Add(autoItem);

        menu.Items.Add(new WinForms.ToolStripSeparator());
        menu.Items.Add("查看运行日志", null, (_, _) => _manager.OpenLogFile());
        menu.Items.Add("打开项目目录", null, (_, _) => _manager.OpenProjectFolder());
        menu.Items.Add(new WinForms.ToolStripSeparator());
        menu.Items.Add("退出伢记", null, (_, _) => Dispatcher.BeginInvoke(QuitApp));

        var old = _trayIcon.ContextMenuStrip;
        _trayIcon.ContextMenuStrip = menu;
        old?.Dispose();
    }

    private void QuitApp()
    {
        _revealCts?.Cancel();
        _mainWindow.CloseForQuit();
        _widgetWindow.Close();
        _manager.StopServiceSync();
        _manager.Dispose();

        if (_trayIcon != null)
        {
            _trayIcon.Visible = false;
            _trayIcon.Dispose();
            _trayIcon = null;
        }

        _revealEvent?.Dispose();
        try { _singleInstanceMutex?.ReleaseMutex(); } catch { }
        _singleInstanceMutex?.Dispose();
        Shutdown();
    }
}

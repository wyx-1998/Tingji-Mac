using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using WpfColor = System.Windows.Media.Color;

namespace YajiMeeting;

public partial class WidgetWindow : Window
{
    private readonly ServiceManager _manager;
    private readonly AppSettings _settings;
    private readonly Action _onOpenLive;
    private readonly Action _onOpenHome;
    private readonly Action _onHideToTray;
    private readonly Action _onQuit;

    private WidgetPlacementMode _placementMode;
    private bool _isDark;

    public WidgetWindow(
        ServiceManager manager,
        AppSettings settings,
        Action onOpenLive,
        Action onOpenHome,
        Action onHideToTray,
        Action onQuit)
    {
        InitializeComponent();
        _manager = manager;
        _settings = settings;
        _onOpenLive = onOpenLive;
        _onOpenHome = onOpenHome;
        _onHideToTray = onHideToTray;
        _onQuit = onQuit;
        _placementMode = settings.GetPlacementMode();

        SourceInitialized += (_, _) =>
        {
            NativeInterop.SetToolWindowStyle(this);
            ApplyPlacementMode();
        };

        Loaded += (_, _) =>
        {
            RestorePosition();
            ApplyTheme();
            RefreshUi();
            BuildContextMenu();
        };

        _manager.StateChanged += () => Dispatcher.BeginInvoke(() =>
        {
            RefreshUi();
            BuildContextMenu();
        });
    }

    public WidgetPlacementMode PlacementMode => _placementMode;

    public void TogglePlacementMode()
    {
        _placementMode = _placementMode == WidgetPlacementMode.Desktop
            ? WidgetPlacementMode.Floating
            : WidgetPlacementMode.Desktop;
        _settings.SetPlacementMode(_placementMode);
        _settings.Save();
        ApplyPlacementMode();
        RefreshUi();
        BuildContextMenu();
    }

    public void ResetPosition()
    {
        var wa = SystemParameters.WorkArea;
        Left = wa.Right - Width - 20;
        Top = wa.Top + 20;
        SavePosition();
    }

    private void RestorePosition()
    {
        var wa = SystemParameters.WorkArea;
        if (_settings.WidgetX.HasValue && _settings.WidgetY.HasValue)
        {
            double x = Math.Clamp(_settings.WidgetX.Value, wa.Left, Math.Max(wa.Left, wa.Right - Width));
            double y = Math.Clamp(_settings.WidgetY.Value, wa.Top, Math.Max(wa.Top, wa.Bottom - Height));
            Left = x;
            Top = y;
        }
        else
        {
            ResetPosition();
        }
    }

    private void SavePosition()
    {
        _settings.WidgetX = Left;
        _settings.WidgetY = Top;
        _settings.Save();
    }

    private void ApplyPlacementMode()
    {
        NativeInterop.SetWidgetZOrder(this, _placementMode);
    }

    private void ApplyTheme()
    {
        _isDark = NativeInterop.IsSystemDarkTheme();
        if (_isDark)
        {
            CardBorder.Background = new SolidColorBrush(WpfColor.FromArgb(238, 28, 28, 32));
            CardBorder.BorderBrush = new SolidColorBrush(WpfColor.FromArgb(46, 255, 255, 255));
            TitleText.Foreground = new SolidColorBrush(WpfColor.FromRgb(244, 244, 246));
            SubtitleText.Foreground = new SolidColorBrush(WpfColor.FromRgb(161, 161, 170));
            LiveButton.Background = new SolidColorBrush(WpfColor.FromRgb(245, 245, 248));
            LiveButton.Foreground = new SolidColorBrush(WpfColor.FromRgb(18, 18, 22));
            HistoryButton.Background = new SolidColorBrush(WpfColor.FromArgb(24, 255, 255, 255));
            HistoryButton.Foreground = new SolidColorBrush(WpfColor.FromRgb(228, 228, 232));
        }
        else
        {
            CardBorder.Background = new SolidColorBrush(WpfColor.FromArgb(244, 255, 255, 255));
            CardBorder.BorderBrush = new SolidColorBrush(WpfColor.FromArgb(36, 0, 0, 0));
            TitleText.Foreground = new SolidColorBrush(WpfColor.FromRgb(24, 24, 27));
            SubtitleText.Foreground = new SolidColorBrush(WpfColor.FromRgb(110, 110, 115));
            LiveButton.Background = new SolidColorBrush(WpfColor.FromRgb(23, 23, 28));
            LiveButton.Foreground = new SolidColorBrush(WpfColor.FromRgb(255, 255, 255));
            HistoryButton.Background = new SolidColorBrush(WpfColor.FromArgb(16, 0, 0, 0));
            HistoryButton.Foreground = new SolidColorBrush(WpfColor.FromRgb(39, 39, 42));
        }
    }

    public void RefreshUi()
    {
        var st = _manager.State;
        WpfColor dotColor = st.Kind switch
        {
            ServiceStatusKind.Running => WpfColor.FromRgb(23, 163, 74),
            ServiceStatusKind.Starting or ServiceStatusKind.Stopping => WpfColor.FromRgb(217, 119, 6),
            ServiceStatusKind.Error => WpfColor.FromRgb(220, 38, 38),
            _ => WpfColor.FromRgb(148, 148, 156)
        };
        StatusDot.Fill = new SolidColorBrush(dotColor);
        StatusHalo.Fill = new SolidColorBrush(WpfColor.FromArgb(56, dotColor.R, dotColor.G, dotColor.B));

        SubtitleText.Text = st.Kind switch
        {
            ServiceStatusKind.Running => $"运行中 · :{_manager.Endpoint.Port}",
            ServiceStatusKind.Starting => "正在启动本地引擎…",
            ServiceStatusKind.Stopping => "正在停止服务…",
            ServiceStatusKind.Error => "启动异常，点击查看日志",
            _ => "待机中 · 点击自动启动"
        };
        SubtitleText.Cursor = st.Kind == ServiceStatusKind.Error ? System.Windows.Input.Cursors.Hand : System.Windows.Input.Cursors.Arrow;

        PowerButton.Visibility = (st.IsRunning || st.Kind == ServiceStatusKind.Stopping)
            ? Visibility.Visible
            : Visibility.Collapsed;
        PowerButton.IsEnabled = !st.IsBusy;

        LiveButton.Content = st.Kind == ServiceStatusKind.Starting ? "正在启动…" : "开始实时记录";
        LiveButton.IsEnabled = st.Kind != ServiceStatusKind.Stopping;

        bool floating = _placementMode == WidgetPlacementMode.Floating;
        PinButton.Background = new SolidColorBrush(_isDark
            ? WpfColor.FromArgb((byte)(floating ? 42 : 16), 255, 255, 255)
            : WpfColor.FromArgb((byte)(floating ? 28 : 10), 0, 0, 0));
        PinButton.BorderBrush = new SolidColorBrush(_isDark
            ? WpfColor.FromArgb((byte)(floating ? 68 : 26), 255, 255, 255)
            : WpfColor.FromArgb((byte)(floating ? 48 : 20), 0, 0, 0));
        PinButton.ToolTip = floating
            ? "当前悬浮置顶 · 点击切回贴在桌面"
            : "当前贴在桌面（不挡窗口）· 点击切换悬浮置顶";
    }

    private void BuildContextMenu()
    {
        var menu = new ContextMenu();

        var toggleSvc = new MenuItem
        {
            Header = _manager.State.IsRunning ? "停止后台服务" : "仅启动后台服务",
            IsEnabled = !_manager.State.IsBusy
        };
        toggleSvc.Click += (_, _) => _manager.ToggleService();
        menu.Items.Add(toggleSvc);

        menu.Items.Add(new Separator());

        var togglePlace = new MenuItem
        {
            Header = _placementMode == WidgetPlacementMode.Desktop ? "切换为悬浮置顶" : "切换为贴在桌面（不挡窗口）"
        };
        togglePlace.Click += (_, _) => TogglePlacementMode();
        menu.Items.Add(togglePlace);

        var resetPos = new MenuItem { Header = "归位到屏幕右上角" };
        resetPos.Click += (_, _) => ResetPosition();
        menu.Items.Add(resetPos);

        bool autoStart = AutoStartManager.IsEnabled();
        var autoItem = new MenuItem
        {
            Header = autoStart ? "✓ 开机自动进驻桌面" : "开机自动进驻桌面"
        };
        autoItem.Click += (_, _) =>
        {
            AutoStartManager.SetEnabled(!autoStart);
            BuildContextMenu();
        };
        menu.Items.Add(autoItem);

        menu.Items.Add(new Separator());

        var hideItem = new MenuItem { Header = "暂时隐藏到系统托盘" };
        hideItem.Click += (_, _) => _onHideToTray();
        menu.Items.Add(hideItem);

        menu.Items.Add(new Separator());

        var logItem = new MenuItem { Header = "查看运行日志" };
        logItem.Click += (_, _) => _manager.OpenLogFile();
        menu.Items.Add(logItem);

        var dirItem = new MenuItem { Header = "打开项目目录" };
        dirItem.Click += (_, _) => _manager.OpenProjectFolder();
        menu.Items.Add(dirItem);

        menu.Items.Add(new Separator());

        var quitItem = new MenuItem { Header = "退出伢记" };
        quitItem.Click += (_, _) => _onQuit();
        menu.Items.Add(quitItem);

        CardBorder.ContextMenu = menu;
    }

    private void CardBorder_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ButtonState != MouseButtonState.Pressed) return;
        try
        {
            DragMove();
            SavePosition();
            if (_placementMode == WidgetPlacementMode.Desktop)
            {
                ApplyPlacementMode();
            }
        }
        catch { }
    }

    private void SubtitleText_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (_manager.State.Kind == ServiceStatusKind.Error)
        {
            e.Handled = true;
            _manager.OpenLogFile();
        }
    }

    private void PowerButton_Click(object sender, RoutedEventArgs e) => _manager.StopService();
    private void PinButton_Click(object sender, RoutedEventArgs e) => TogglePlacementMode();
    private void LiveButton_Click(object sender, RoutedEventArgs e) => _onOpenLive();
    private void HistoryButton_Click(object sender, RoutedEventArgs e) => _onOpenHome();
}

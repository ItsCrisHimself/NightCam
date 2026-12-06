using System.Buffers;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using System.Windows.Threading;

namespace NightCamViewer;

/// Shows NightCam's live picture full size, with the phone's recording state and countdowns on top.
sealed class ViewerWindow : Window
{
    static readonly Brush Gold = Frozen(new SolidColorBrush(Color.FromRgb(255, 196, 99)));
    static readonly Brush Red = Frozen(new SolidColorBrush(Color.FromRgb(255, 92, 84)));
    static readonly Brush Pill = Frozen(new SolidColorBrush(Color.FromArgb(200, 0, 0, 0)));
    static readonly Brush Soft = Frozen(new SolidColorBrush(Color.FromArgb(170, 255, 255, 255)));

    readonly FrameDecoder decoder = new();
    readonly PhoneLink link;

    readonly Image picture = new() { Stretch = Stretch.Uniform };
    readonly Border messagePanel;
    readonly TextBlock messageTitle = Text(26, FontWeights.SemiBold, Brushes.White);
    readonly TextBlock messageDetail = Text(16, FontWeights.Normal, Soft);
    readonly Border recordingBadge;
    readonly TextBlock recordingTime = Text(18, FontWeights.Bold, Brushes.White);
    readonly StackPanel countdownPanel;
    readonly TextBlock countdownNumber = Text(220, FontWeights.Heavy, Brushes.White);
    readonly TextBlock countdownCaption = Text(30, FontWeights.SemiBold, Brushes.White);
    readonly Border hint;

    readonly Stopwatch recordingClock = new();
    readonly DispatcherTimer ticker;
    readonly DispatcherTimer cursorTimer;

    WriteableBitmap? bitmap;
    DecodedFrame? latest;
    int drawQueued;
    LinkState state = LinkState.NoPhone;
    WindowState stateBeforeFullScreen = WindowState.Normal;

    public ViewerWindow()
    {
        link = new PhoneLink(decoder);
        Title = "NightCam Viewer";
        Width = 1280;
        Height = 760;
        MinWidth = 480;
        MinHeight = 300;
        Background = Brushes.Black;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        RenderOptions.SetBitmapScalingMode(picture, BitmapScalingMode.HighQuality);

        messagePanel = new Border
        {
            Background = Pill,
            CornerRadius = new CornerRadius(18),
            Padding = new Thickness(32, 22, 32, 24),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Child = Stack(messageTitle, messageDetail, Spaced(Text(13, FontWeights.Normal, Soft,
                "USB cable only. Nothing goes over Wi-Fi or the internet."), 14)),
        };
        messageDetail.Margin = new Thickness(0, 8, 0, 0);

        var dot = new Ellipse { Width = 14, Height = 14, Fill = Red, Margin = new Thickness(0, 0, 10, 0), VerticalAlignment = VerticalAlignment.Center };
        var blink = new DoubleAnimation(1, 0.25, TimeSpan.FromSeconds(0.8)) { AutoReverse = true, RepeatBehavior = RepeatBehavior.Forever };
        dot.BeginAnimation(OpacityProperty, blink);
        var badgeRow = new StackPanel { Orientation = Orientation.Horizontal };
        badgeRow.Children.Add(dot);
        badgeRow.Children.Add(recordingTime);
        recordingBadge = new Border
        {
            Background = Pill,
            CornerRadius = new CornerRadius(20),
            Padding = new Thickness(16, 8, 18, 8),
            Margin = new Thickness(24),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Top,
            Child = badgeRow,
            Visibility = Visibility.Collapsed,
        };

        countdownNumber.Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 24, ShadowDepth = 0, Opacity = 0.9 };
        countdownCaption.Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 14, ShadowDepth = 0, Opacity = 0.9 };
        countdownNumber.Margin = new Thickness(0, -40, 0, -30);
        countdownPanel = Stack(countdownNumber, countdownCaption);
        countdownPanel.HorizontalAlignment = HorizontalAlignment.Center;
        countdownPanel.VerticalAlignment = VerticalAlignment.Center;
        countdownPanel.Visibility = Visibility.Collapsed;
        countdownPanel.IsHitTestVisible = false;

        hint = new Border
        {
            Background = Pill,
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(16, 7, 16, 8),
            Margin = new Thickness(0, 0, 0, 28),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Bottom,
            Child = Text(14, FontWeights.SemiBold, Brushes.White, "Double-click or press F11 for full screen"),
            IsHitTestVisible = false,
        };

        var grid = new Grid();
        grid.Children.Add(picture);
        grid.Children.Add(messagePanel);
        grid.Children.Add(recordingBadge);
        grid.Children.Add(countdownPanel);
        grid.Children.Add(hint);
        Content = grid;

        ticker = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(250) };
        ticker.Tick += (_, _) => UpdateRecordingTime();
        cursorTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2.5) };
        cursorTimer.Tick += (_, _) =>
        {
            cursorTimer.Stop();
            if (IsFullScreen) Cursor = Cursors.None;
        };

        ShowState(LinkState.NoPhone);
        FadeHint(after: 6);

        decoder.Decoded += OnDecoded;
        link.StateChanged += newState => Dispatcher.InvokeAsync(() => ShowState(newState));
        link.StatusChanged += status => Dispatcher.InvokeAsync(() => ShowStatus(status));
        Loaded += (_, _) =>
        {
            decoder.Start();
            link.Start();
        };
        Closed += (_, _) => link.Stop();
        SourceInitialized += (_, _) =>
        {
            // A dark title bar, so the window frame doesn't glare around the picture.
            var handle = new System.Windows.Interop.WindowInteropHelper(this).Handle;
            int dark = 1;
            DwmSetWindowAttribute(handle, 20, ref dark, sizeof(int));
        };
        KeyDown += OnKey;
        MouseDoubleClick += (_, e) =>
        {
            if (e.ChangedButton == MouseButton.Left) ToggleFullScreen();
        };
        MouseMove += (_, _) => ShowCursor();
    }

    bool IsFullScreen => WindowStyle == WindowStyle.None;

    void OnKey(object sender, KeyEventArgs e)
    {
        switch (e.Key)
        {
            case Key.F11:
            case Key.F when Keyboard.Modifiers == ModifierKeys.None:
                ToggleFullScreen();
                e.Handled = true;
                break;
            case Key.Escape when IsFullScreen:
                ToggleFullScreen();
                e.Handled = true;
                break;
            case Key.T when Keyboard.Modifiers == ModifierKeys.None:
                Topmost = !Topmost;
                ShowHint(Topmost ? "Always on top: on (T to turn off)" : "Always on top: off");
                e.Handled = true;
                break;
        }
    }

    void ToggleFullScreen()
    {
        if (IsFullScreen)
        {
            WindowStyle = WindowStyle.SingleBorderWindow;
            ResizeMode = ResizeMode.CanResize;
            WindowState = WindowState.Normal;
            WindowState = stateBeforeFullScreen;
            ShowCursor();
        }
        else
        {
            stateBeforeFullScreen = WindowState;
            WindowState = WindowState.Normal;
            WindowStyle = WindowStyle.None;
            ResizeMode = ResizeMode.NoResize;
            WindowState = WindowState.Maximized;
            ShowCursor();
        }
    }

    void ShowCursor()
    {
        if (Cursor == Cursors.None) Cursor = null;
        cursorTimer.Stop();
        if (IsFullScreen) cursorTimer.Start();
    }

    void ShowHint(string message)
    {
        hint.Child = Text(14, FontWeights.SemiBold, Brushes.White, message);
        FadeHint(after: 2.5);
    }

    void FadeHint(double after)
    {
        hint.BeginAnimation(OpacityProperty, null);
        hint.Opacity = 1;
        var fade = new DoubleAnimation(1, 0, TimeSpan.FromSeconds(0.6)) { BeginTime = TimeSpan.FromSeconds(after) };
        hint.BeginAnimation(OpacityProperty, fade);
    }

    void ShowState(LinkState newState)
    {
        state = newState;
        if (newState == LinkState.Connected)
        {
            messagePanel.Visibility = bitmap is null ? Visibility.Visible : Visibility.Collapsed;
            messageTitle.Text = "Connected";
            messageDetail.Text = "Waiting for the camera…";
            picture.Opacity = 1;
            return;
        }
        messagePanel.Visibility = Visibility.Visible;
        picture.Opacity = 0.35;
        (messageTitle.Text, messageDetail.Text) = newState switch
        {
            LinkState.NoService => ("Apple's USB service isn't running",
                "Install Apple Devices from the Microsoft Store (or iTunes), then reopen NightCam Viewer."),
            LinkState.NoPhone => ("Plug in your iPhone",
                "Connect it to this computer with a cable. Unlock it and tap Trust if it asks."),
            _ => ("Open NightCam on your iPhone",
                "Keep it on screen. The picture appears here as soon as the camera starts."),
        };
    }

    void ShowStatus(PhoneStatus status)
    {
        if (status.Recording && !recordingClock.IsRunning) recordingClock.Restart();
        if (!status.Recording) recordingClock.Reset();
        recordingBadge.Visibility = status.Recording ? Visibility.Visible : Visibility.Collapsed;
        UpdateRecordingTime();
        if (status.Recording) ticker.Start(); else ticker.Stop();

        if (status.Countdown is int seconds)
        {
            countdownNumber.Text = seconds.ToString();
            countdownNumber.Visibility = Visibility.Visible;
        }
        else
        {
            countdownNumber.Visibility = Visibility.Collapsed;
        }
        countdownCaption.Text = status.Caption ?? "";
        var color = status.Alert ? Red : status.Caption == "Recording starts" ? Gold : Brushes.White;
        countdownNumber.Foreground = color;
        countdownCaption.Foreground = color;
        countdownPanel.Visibility = status.Countdown is not null || status.Caption is not null
            ? Visibility.Visible : Visibility.Collapsed;
    }

    void UpdateRecordingTime()
    {
        var elapsed = recordingClock.Elapsed;
        recordingTime.Text = elapsed.TotalHours >= 1
            ? $"REC  {(int)elapsed.TotalHours}:{elapsed.Minutes:00}:{elapsed.Seconds:00}"
            : $"REC  {elapsed.Minutes:00}:{elapsed.Seconds:00}";
    }

    // Runs on the decoding thread. Only the newest frame is drawn.
    void OnDecoded(DecodedFrame frame)
    {
        var skipped = Interlocked.Exchange(ref latest, frame);
        if (skipped is not null) ArrayPool<byte>.Shared.Return(skipped.Pixels);
        if (Interlocked.Exchange(ref drawQueued, 1) == 0)
        {
            Dispatcher.InvokeAsync(Draw, DispatcherPriority.Render);
        }
    }

    void Draw()
    {
        Volatile.Write(ref drawQueued, 0);
        var frame = Interlocked.Exchange(ref latest, null);
        if (frame is null) return;
        try
        {
            if (bitmap is null || bitmap.PixelWidth != frame.Width || bitmap.PixelHeight != frame.Height)
            {
                bitmap = new WriteableBitmap(frame.Width, frame.Height, 96, 96, PixelFormats.Bgr32, null);
                picture.Source = bitmap;
            }
            bitmap.WritePixels(new Int32Rect(0, 0, frame.Width, frame.Height), frame.Pixels, frame.Stride, 0);
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(frame.Pixels);
        }
        if (state == LinkState.Connected)
        {
            messagePanel.Visibility = Visibility.Collapsed;
            picture.Opacity = 1;
        }
    }

    static TextBlock Text(double size, FontWeight weight, Brush color, string text = "") => new()
    {
        Text = text,
        FontSize = size,
        FontWeight = weight,
        Foreground = color,
        FontFamily = new FontFamily("Segoe UI Variable Display, Segoe UI"),
        TextAlignment = TextAlignment.Center,
        TextWrapping = TextWrapping.Wrap,
        HorizontalAlignment = HorizontalAlignment.Center,
        MaxWidth = 620,
    };

    static TextBlock Spaced(TextBlock block, double top)
    {
        block.Margin = new Thickness(0, top, 0, 0);
        return block;
    }

    static StackPanel Stack(params UIElement[] children)
    {
        var panel = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center };
        foreach (var child in children) panel.Children.Add(child);
        return panel;
    }

    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr window, int attribute, ref int value, int size);

    static Brush Frozen(SolidColorBrush brush)
    {
        brush.Freeze();
        return brush;
    }
}

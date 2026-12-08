using System.Buffers;
using System.Collections.Concurrent;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;

namespace NightCamViewer;

/// Shows NightCam's live picture with the phone's recording state and countdowns on top.
sealed class ViewerWindow : Window
{
    readonly PhoneLink link = new();
    readonly WebView2 web = new() { DefaultBackgroundColor = System.Drawing.Color.Black };
    readonly ConcurrentQueue<VideoChunk> chunks = new();
    CoreWebView2Environment? environment;
    bool pageReady;
    int pumpQueued;
    bool skipToKey;
    string state = nameof(LinkState.NoPhone);
    PhoneStatus status = PhoneStatus.Idle;
    WindowState stateBeforeFullScreen = WindowState.Normal;

    // The session log: once a second, what arrived over the cable, what this PC drew, and what the phone
    // measured, so a freeze can be traced to the phone, the cable or the PC. It stays on this PC.
    readonly object statsLock = new();
    readonly System.Diagnostics.Stopwatch clock = System.Diagnostics.Stopwatch.StartNew();
    int arrived, arrivedKeys, droppedChunks, keyRequests;
    long arrivedBytes;
    double lastArrival = -1, maxArrivalGap;
    string? phoneStats;
    StreamWriter? log;

    public ViewerWindow()
    {
        Title = "NightCam Viewer";
        Width = 1280;
        Height = 760;
        MinWidth = 480;
        MinHeight = 300;
        Background = Brushes.Black;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        Content = web;

        link.StateChanged += newState => Dispatcher.InvokeAsync(() =>
        {
            state = newState.ToString();
            if (newState != LinkState.Connected) DropQueuedVideo();
            Post(new { kind = "state", state });
        });
        link.StatusChanged += newStatus => Dispatcher.InvokeAsync(() =>
        {
            status = newStatus;
            PostStatus();
        });
        link.NoticeReceived += (text, error) => Dispatcher.InvokeAsync(() => Post(new { kind = "notice", text, error }));
        link.VideoReceived += OnVideo;
        link.StatsReceived += json =>
        {
            lock (statsLock) phoneStats = json;
        };

        SourceInitialized += (_, _) =>
        {
            // A dark title bar, so the window frame doesn't glare around the picture.
            int dark = 1;
            DwmSetWindowAttribute(new WindowInteropHelper(this).Handle, 20, ref dark, sizeof(int));
        };
        Loaded += async (_, _) => await StartPage();
        Closed += (_, _) =>
        {
            link.Stop();
            log?.Dispose();
        };
    }

    bool IsFullScreen => WindowStyle == WindowStyle.None;

    async Task StartPage()
    {
        try
        {
            var data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "NightCamViewer");
            environment = await CoreWebView2Environment.CreateAsync(null, data);
            await web.EnsureCoreWebView2Async(environment);
        }
        catch (Exception error)
        {
            Content = new TextBlock
            {
                Text = "NightCam Viewer needs the Microsoft Edge WebView2 Runtime, which comes with Windows 11.\n\n" + error.Message,
                Foreground = Brushes.White,
                FontSize = 18,
                TextWrapping = TextWrapping.Wrap,
                TextAlignment = TextAlignment.Center,
                Margin = new Thickness(40),
                VerticalAlignment = VerticalAlignment.Center,
            };
            return;
        }

        var core = web.CoreWebView2;
        var settings = core.Settings;
        settings.AreDefaultContextMenusEnabled = false;
        settings.AreBrowserAcceleratorKeysEnabled = false;
        settings.IsStatusBarEnabled = false;
        settings.IsZoomControlEnabled = false;
        settings.IsPinchZoomEnabled = false;
        settings.IsSwipeNavigationEnabled = false;
        settings.IsPasswordAutosaveEnabled = false;
        settings.IsGeneralAutofillEnabled = false;
        settings.AreHostObjectsAllowed = false;
        settings.IsReputationCheckingRequired = false;
#if !DEBUG
        settings.AreDevToolsEnabled = false;
#endif
        // The page comes from memory, and it can't go anywhere else.
        core.AddWebResourceRequestedFilter(Page.Origin + "*", CoreWebView2WebResourceContext.All);
        core.WebResourceRequested += (_, e) =>
        {
            var html = new MemoryStream(Encoding.UTF8.GetBytes(Page.Html));
            e.Response = environment!.CreateWebResourceResponse(html, 200, "OK", "Content-Type: text/html; charset=utf-8");
        };
        core.NavigationStarting += (_, e) =>
        {
            if (!e.Uri.StartsWith(Page.Origin, StringComparison.OrdinalIgnoreCase)) e.Cancel = true;
        };
        core.NewWindowRequested += (_, e) => e.Handled = true;
        core.WebMessageReceived += OnPageMessage;
        core.Navigate(Page.Origin);
    }

    void OnPageMessage(object? sender, CoreWebView2WebMessageReceivedEventArgs e)
    {
        string? kind = null;
        try
        {
            using var message = JsonDocument.Parse(e.WebMessageAsJson);
            if (message.RootElement.TryGetProperty("kind", out var value)) kind = value.GetString();
        }
        catch (JsonException)
        {
            return;
        }
        switch (kind)
        {
            case "ready":
                bool first = !pageReady;
                pageReady = true;
                Post(new { kind = "state", state });
                PostStatus();
                if (first) link.Start();
                break;
            case "log":
#if DEBUG
                using (var message = JsonDocument.Parse(e.WebMessageAsJson))
                {
                    File.AppendAllText(Path.Combine(Path.GetTempPath(), "nightcam_viewer.log"),
                                       message.RootElement.GetProperty("text").GetString() + Environment.NewLine);
                }
#endif
                break;
            case "key":
                RequestKeyFrame();
                break;
            case "stats":
                WriteStats(e.WebMessageAsJson);
                break;
            case "fullscreen":
                ToggleFullScreen();
                break;
            case "leave":
                if (IsFullScreen) ToggleFullScreen();
                break;
            case "topmost":
                Topmost = !Topmost;
                Post(new { kind = "hint", text = Topmost ? "Always on top: on (T to turn off)" : "Always on top: off" });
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
        }
        else
        {
            stateBeforeFullScreen = WindowState;
            WindowState = WindowState.Normal;
            WindowStyle = WindowStyle.None;
            ResizeMode = ResizeMode.NoResize;
            WindowState = WindowState.Maximized;
        }
        Post(new { kind = "fullscreen", on = IsFullScreen });
    }

    void PostStatus() => Post(new
    {
        kind = "status",
        recording = status.Recording,
        countdown = status.Countdown,
        caption = status.Caption,
        alert = status.Alert,
    });

    void Post(object message)
    {
        if (!pageReady) return;
        web.CoreWebView2?.PostWebMessageAsJson(JsonSerializer.Serialize(message));
    }

    void RequestKeyFrame()
    {
        lock (statsLock) keyRequests++;
        link.RequestKeyFrame();
    }

    static string LogFolder => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "NightCamViewer", "logs");

    /// One line per second while connected. Logs older than two weeks are removed.
    void WriteStats(string pageJson)
    {
        string pc;
        string? phone;
        lock (statsLock)
        {
            pc = $"{{\"arrived\":{arrived},\"keys\":{arrivedKeys},\"kB\":{arrivedBytes / 1024},\"maxGapMs\":{Math.Round(maxArrivalGap)},\"dropped\":{droppedChunks},\"keyRequests\":{keyRequests}}}";
            phone = phoneStats;
            phoneStats = null;
            arrived = arrivedKeys = droppedChunks = keyRequests = 0;
            arrivedBytes = 0;
            maxArrivalGap = 0;
        }
        if (state != nameof(LinkState.Connected)) return;
        try
        {
            if (log is null)
            {
                Directory.CreateDirectory(LogFolder);
                foreach (var old in Directory.GetFiles(LogFolder, "viewer-*.log"))
                {
                    if (File.GetLastWriteTime(old) < DateTime.Now.AddDays(-14)) File.Delete(old);
                }
                log = new StreamWriter(Path.Combine(LogFolder, $"viewer-{DateTime.Now:yyyyMMdd-HHmmss}.log")) { AutoFlush = true };
            }
            log.WriteLine($"{{\"time\":\"{DateTime.Now:HH:mm:ss}\",\"pc\":{pc},\"page\":{pageJson},\"phone\":{phone ?? "null"}}}");
        }
        catch (Exception error)
        {
            DebugLog("log failed: " + error.Message);
        }
    }

    // Runs on the link's thread. Frames are handed to the page on the window's thread in arrival order.
    void OnVideo(VideoChunk chunk)
    {
        lock (statsLock)
        {
            double now = clock.Elapsed.TotalMilliseconds;
            if (lastArrival >= 0) maxArrivalGap = Math.Max(maxArrivalGap, now - lastArrival);
            lastArrival = now;
            arrived++;
            if (chunk.Key) arrivedKeys++;
            arrivedBytes += chunk.Length;
        }
        if (chunks.Count > 20) Dispatcher.InvokeAsync(DropQueuedVideo, DispatcherPriority.Send);
        chunks.Enqueue(chunk);
        if (Interlocked.Exchange(ref pumpQueued, 1) == 0)
        {
            Dispatcher.InvokeAsync(Pump, DispatcherPriority.Send);
        }
    }

    void Pump()
    {
        Volatile.Write(ref pumpQueued, 0);
        while (chunks.TryDequeue(out var chunk))
        {
            try
            {
                if (skipToKey && !chunk.Key) continue;
                skipToKey = false;
                Deliver(chunk);
            }
            catch (Exception error)
            {
                DebugLog("deliver failed: " + error);
                skipToKey = true;
                RequestKeyFrame();
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(chunk.Buffer);
            }
        }
    }

    void Deliver(VideoChunk chunk)
    {
        var core = web.CoreWebView2;
        if (!pageReady || core is null || environment is null) return;
        using var shared = environment.CreateSharedBuffer((ulong)chunk.Length);
        Marshal.Copy(chunk.Buffer, chunk.Offset, shared.Buffer, chunk.Length);
        string meta = $"{{\"length\":{chunk.Length},\"key\":{(chunk.Key ? "true" : "false")},\"turned\":{(chunk.Turned ? "true" : "false")},\"timestamp\":{chunk.Timestamp}}}";
        core.PostSharedBufferToScript(shared, CoreWebView2SharedBufferAccess.ReadOnly, meta);
    }

    // After a gap, the decoder can only pick up again at a keyframe. Runs on the window's thread.
    void DropQueuedVideo()
    {
        skipToKey = true;
        int dropped = 0;
        while (chunks.TryDequeue(out var chunk))
        {
            ArrayPool<byte>.Shared.Return(chunk.Buffer);
            dropped++;
        }
        lock (statsLock) droppedChunks += dropped;
        if (state == nameof(LinkState.Connected)) RequestKeyFrame();
    }

    [System.Diagnostics.Conditional("DEBUG")]
    static void DebugLog(string text) =>
        File.AppendAllText(Path.Combine(Path.GetTempPath(), "nightcam_viewer.log"), text + Environment.NewLine);

    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr window, int attribute, ref int value, int size);
}

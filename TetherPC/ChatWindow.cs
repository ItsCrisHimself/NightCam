using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;

namespace Tether;

/// The chat window: one conversation with the phone.
sealed class ChatWindow : Window
{
    const string Origin = "https://tether.app/";
    const string MediaHost = "tether.media";

    readonly Link link = new();
    readonly Chat chat;
    readonly WebView2 web = new() { DefaultBackgroundColor = System.Drawing.Color.Black };
    readonly DispatcherTimer progressTimer = new() { Interval = TimeSpan.FromMilliseconds(250) };
    readonly string html;
    CoreWebView2Environment? environment;
    bool pageReady;
    int shownProgress = -1;
    string state = "";

    public ChatWindow()
    {
        Title = "Tether";
        Width = 520;
        Height = 820;
        MinWidth = 360;
        MinHeight = 420;
        Background = Brushes.Black;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        Content = web;

        using (var resource = typeof(ChatWindow).Assembly.GetManifestResourceStream("page.html")!)
        using (var reader = new StreamReader(resource))
        {
            html = reader.ReadToEnd();
        }

        chat = new Chat(link);
        chat.Load();
        chat.Changed += () => Dispatcher.InvokeAsync(PostAll);
        link.StateChanged += newState => Dispatcher.InvokeAsync(() =>
        {
            state = newState.ToString();
            Post(new { kind = "state", state });
        });
        progressTimer.Tick += (_, _) => PostProgress();

        SourceInitialized += (_, _) =>
        {
            int dark = 1;
            DwmSetWindowAttribute(new WindowInteropHelper(this).Handle, 20, ref dark, sizeof(int));
        };
        Loaded += async (_, _) => await StartPage();
        Closed += (_, _) => link.Stop();
    }

    async Task StartPage()
    {
        try
        {
            // The page's own data (its cache) stays in Tether's folder, and is cleared when the chat is deleted.
            var data = Path.Combine(Chat.DataFolder, "web");
            environment = await CoreWebView2Environment.CreateAsync(null, data);
            await web.EnsureCoreWebView2Async(environment);
        }
        catch (Exception error)
        {
            Content = new TextBlock
            {
                Text = "Tether needs the Microsoft Edge WebView2 Runtime, which comes with Windows 11.\n\n" + error.Message,
                Foreground = Brushes.White,
                FontSize = 16,
                TextWrapping = TextWrapping.Wrap,
                TextAlignment = TextAlignment.Center,
                Margin = new Thickness(40),
                VerticalAlignment = VerticalAlignment.Center,
            };
            return;
        }

        var core = web.CoreWebView2;
        var settings = core.Settings;
        settings.AreDefaultContextMenusEnabled = true;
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
        await core.Profile.ClearBrowsingDataAsync();
        // Photos and videos come straight from Tether's folder; the page itself comes from memory.
        core.SetVirtualHostNameToFolderMapping(MediaHost, Chat.Files, CoreWebView2HostResourceAccessKind.Allow);
        core.AddWebResourceRequestedFilter(Origin + "*", CoreWebView2WebResourceContext.All);
        core.WebResourceRequested += (_, e) =>
        {
            var body = new MemoryStream(System.Text.Encoding.UTF8.GetBytes(html));
            e.Response = environment!.CreateWebResourceResponse(body, 200, "OK",
                "Content-Type: text/html; charset=utf-8\nCache-Control: no-store");
        };
        // Nothing leaves this window: no links, no other pages, no new windows.
        core.NavigationStarting += (_, e) =>
        {
            if (!e.Uri.StartsWith(Origin, StringComparison.OrdinalIgnoreCase)) e.Cancel = true;
        };
        core.NewWindowRequested += (_, e) => e.Handled = true;
        core.DownloadStarting += (_, e) => e.Cancel = true;
        core.WebMessageReceived += OnPageMessage;
        core.Navigate(Origin);
    }

    void OnPageMessage(object? sender, CoreWebView2WebMessageReceivedEventArgs e)
    {
        JsonElement message;
        try
        {
            using var document = JsonDocument.Parse(e.WebMessageAsJson);
            message = document.RootElement.Clone();
        }
        catch (JsonException)
        {
            return;
        }
        string? Text(string name) => message.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String
            ? value.GetString() : null;

        switch (Text("kind"))
        {
            case "ready":
                bool first = !pageReady;
                pageReady = true;
                if (state.Length > 0) Post(new { kind = "state", state });
                PostAll();
                if (first)
                {
                    link.Start();
                    progressTimer.Start();
                }
                break;
            case "send" when Text("text") is { } text:
                chat.SendText(text);
                break;
            case "attach":
                var dialog = new Microsoft.Win32.OpenFileDialog { Multiselect = true, Title = "Send to your phone" };
                if (dialog.ShowDialog(this) == true) SendFiles(dialog.FileNames);
                break;
            case "drop":
                var dropped = new List<string>();
                if (e.AdditionalObjects is { } objects)
                {
                    foreach (var item in objects)
                    {
                        if (item is CoreWebView2File file && File.Exists(file.Path)) dropped.Add(file.Path);
                    }
                }
                SendFiles(dropped);
                break;
            case "paste" when Text("data") is { } data:
                var name = Text("name") ?? "Pasted.png";
                try
                {
                    var bytes = Convert.FromBase64String(data);
                    Task.Run(() => chat.SendBytes(name, bytes));
                }
                catch (FormatException)
                {
                }
                break;
            case "copy" when Text("id") is { } copyId:
                if (chat.Find(copyId)?.Text is { } copied) Clipboard.SetText(copied);
                break;
            case "save" when Text("id") is { } saveId:
                SaveCopy(saveId);
                break;
            case "delete":
                _ = DeleteAll();
                break;
        }
    }

    void SendFiles(IEnumerable<string> paths)
    {
        var files = paths.ToList();
        if (files.Count == 0) return;
        Post(new { kind = "note", text = files.Count == 1 ? "Adding " + Path.GetFileName(files[0]) + "…" : $"Adding {files.Count} files…" });
        Task.Run(() =>
        {
            foreach (var path in files) chat.SendFile(path);
            Dispatcher.InvokeAsync(() => Post(new { kind = "note", text = "" }));
        });
    }

    void SaveCopy(string id)
    {
        var message = chat.Find(id);
        if (message is null) return;
        var source = Chat.FilePath(message);
        var dialog = new Microsoft.Win32.SaveFileDialog { FileName = message.Name ?? Chat.FileName(message), Title = "Save a copy" };
        var ext = Path.GetExtension(message.Name ?? "");
        if (ext.Length > 0) dialog.Filter = $"{ext.TrimStart('.').ToUpperInvariant()} file|*{ext}|All files|*.*";
        if (dialog.ShowDialog(this) != true) return;
        var target = dialog.FileName;
        Task.Run(() =>
        {
            try
            {
                File.Copy(source, target, overwrite: true);
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
                Dispatcher.InvokeAsync(() => Post(new { kind = "note", text = "Couldn't save: " + error.Message }));
            }
        });
    }

    async Task DeleteAll()
    {
        await Task.Run(chat.DeleteAll);
        if (web.CoreWebView2 is { } core) await core.Profile.ClearBrowsingDataAsync();
    }

    void PostAll()
    {
        if (!pageReady) return;
        var (messages, _) = chat.Snapshot();
        Post(new
        {
            kind = "all",
            me = Chat.Me,
            messages = messages.Select(m => new
            {
                id = m.Id,
                at = m.At,
                from = m.From,
                kind = m.Kind,
                text = m.Text,
                name = m.Name,
                size = m.Size,
                url = m.Kind == "text" ? null : $"https://{MediaHost}/{Uri.EscapeDataString(Chat.FileName(m))}",
            }),
        });
        shownProgress = -1;
        PostProgress();
    }

    void PostProgress()
    {
        if (!pageReady) return;
        int version = Volatile.Read(ref chat.ProgressVersion);
        if (version == shownProgress) return;
        shownProgress = version;
        var (sending, receiving) = chat.Progress();
        Post(new
        {
            kind = "progress",
            sending,
            receiving = receiving.Select(r => new { name = r.Name, fraction = r.Fraction }),
        });
    }

    void Post(object message)
    {
        if (!pageReady || web.CoreWebView2 is null) return;
        web.CoreWebView2.PostWebMessageAsJson(JsonSerializer.Serialize(message));
    }

    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr window, int attribute, ref int value, int size);
}

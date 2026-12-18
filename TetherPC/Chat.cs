using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Tether;

/// One message. The same fields go over the cable as JSON, so the PC and the phone read each other's.
sealed class ChatMessage
{
    public string Id { get; set; } = "";
    public double At { get; set; }
    public string From { get; set; } = "";
    public string Kind { get; set; } = "text";
    public string? Text { get; set; }
    public string? Name { get; set; }
    public long? Size { get; set; }
}

/// Keeps the chat and syncs it with the phone over the cable.
///
/// When they connect, each side lists what it has, and each sends what the other is missing, so messages
/// written while unplugged go across as soon as the cable is back. Deleting the chat records the moment it
/// was deleted; the other side erases everything up to then as soon as it hears about it.
///
/// Everything is kept in one folder, %LOCALAPPDATA%\Tether\chat. Deleting the chat empties it.
sealed class Chat
{
    public const string Me = "pc";

    /// %LOCALAPPDATA%\Tether. Test builds can use another folder, so tests never touch the real chat.
    public static string DataFolder
    {
        get
        {
#if DEBUG
            if (Environment.GetEnvironmentVariable("TETHER_DATA") is { Length: > 0 } test) return test;
#endif
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Tether");
        }
    }

    public static readonly string Root = Path.Combine(DataFolder, "chat");
    public static readonly string Files = Path.Combine(Root, "files");
    static readonly string Parts = Path.Combine(Root, "parts");
    static readonly string IndexPath = Path.Combine(Root, "chat.json");

    static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    };

    const byte Hello = 0, SyncFrame = 1, MessageFrame = 2, Chunk = 3, WipeFrame = 4;

    sealed class Incoming(ChatMessage message, string part, FileStream stream)
    {
        public ChatMessage Message { get; } = message;
        public string Part { get; } = part;
        public FileStream Stream { get; } = stream;
        public long Received { get; set; }
    }

    sealed class Index
    {
        public double WipedAt { get; set; }
        public List<ChatMessage> Messages { get; set; } = [];
    }

    sealed class Sync
    {
        public List<string> Ids { get; set; } = [];
        public double WipedAt { get; set; }
    }

    sealed class Wipe
    {
        public double At { get; set; }
    }

    readonly object gate = new();
    readonly Link link;
    List<ChatMessage> messages = [];
    double wipedAt;
    bool connected;
    readonly Dictionary<string, Incoming> incoming = [];
    readonly Dictionary<string, double> sending = [];

    /// The messages or the connection changed.
    public event Action? Changed;
    /// Counts up whenever a transfer moves on, so the window can refresh its progress now and then.
    public int ProgressVersion;

    public Chat(Link link)
    {
        this.link = link;
        link.Connected = OnConnected;
        link.Disconnected = OnDisconnected;
        link.FrameReceived = OnFrame;
        link.FileProgress = OnFileProgress;
    }

    public void Load()
    {
        Directory.CreateDirectory(Files);
        Directory.CreateDirectory(Parts);
        Empty(Parts);
        try
        {
            if (File.Exists(IndexPath) && JsonSerializer.Deserialize<Index>(File.ReadAllBytes(IndexPath), Json) is { } index)
            {
                wipedAt = index.WipedAt;
                messages = index.Messages.Where(m => m.Kind == "text" || File.Exists(FilePath(m))).ToList();
            }
        }
        catch (Exception error) when (error is IOException or JsonException)
        {
            messages = [];
        }
    }

    public (List<ChatMessage> Messages, bool Connected) Snapshot()
    {
        lock (gate) return (messages.ToList(), connected);
    }

    public (Dictionary<string, double> Sending, List<(string Name, double Fraction)> Receiving) Progress()
    {
        lock (gate)
        {
            return (new Dictionary<string, double>(sending),
                    incoming.Values.Select(entry => (entry.Message.Name ?? "File",
                                                     (double)entry.Received / Math.Max(1, entry.Message.Size ?? 1))).ToList());
        }
    }

    public static string FileName(ChatMessage message)
    {
        var ext = new string(Path.GetExtension(message.Name ?? "").TrimStart('.').ToLowerInvariant()
            .Where(c => c is >= 'a' and <= 'z' or >= '0' and <= '9').ToArray());
        return ext.Length == 0 || ext.Length > 8 ? message.Id : message.Id + "." + ext;
    }

    public static string FilePath(ChatMessage message) => Path.Combine(Files, FileName(message));

    public static string KindFor(string name) => Path.GetExtension(name).ToLowerInvariant() switch
    {
        ".jpg" or ".jpeg" or ".png" or ".gif" or ".webp" or ".bmp" => "image",
        ".mp4" or ".m4v" or ".mov" or ".webm" => "video",
        _ => "file",
    };

    public ChatMessage? Find(string id)
    {
        lock (gate) return messages.FirstOrDefault(m => m.Id == id);
    }

    public void SendText(string text)
    {
        text = text.Trim();
        if (text.Length == 0) return;
        ChatMessage message;
        lock (gate)
        {
            message = new ChatMessage { Id = NewId(), At = NextTime(), From = Me, Kind = "text", Text = text };
            Insert(message);
            Save();
            Transmit(message);
        }
        Changed?.Invoke();
    }

    /// Copies a file into the chat and sends it. Slow for a big file, so call it off the window's thread.
    public void SendFile(string path)
    {
        var name = Path.GetFileName(path);
        var message = new ChatMessage { Id = NewId(), From = Me, Kind = KindFor(name), Name = name };
        var destination = FilePath(message);
        try
        {
            File.Copy(path, destination, overwrite: true);
            message.Size = new FileInfo(destination).Length;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            try { File.Delete(destination); } catch (Exception) { }
            return;
        }
        Add(message);
    }

    /// A picture pasted into the window.
    public void SendBytes(string name, byte[] data)
    {
        var message = new ChatMessage { Id = NewId(), From = Me, Kind = KindFor(name), Name = name, Size = data.Length };
        try
        {
            File.WriteAllBytes(FilePath(message), data);
        }
        catch (IOException)
        {
            return;
        }
        Add(message);
    }

    void Add(ChatMessage message)
    {
        lock (gate)
        {
            message.At = NextTime();
            Insert(message);
            Save();
            Transmit(message);
        }
        Changed?.Invoke();
    }

    /// Erases the whole chat here, and on the phone now or as soon as it's connected again.
    public void DeleteAll()
    {
        lock (gate)
        {
            double at = NextTime();
            WipeThrough(at);
            foreach (var entry in incoming.Values.ToList()) Drop(entry);
            sending.Clear();
            link.CancelFiles();
            Empty(Files);
            Empty(Parts);
            Save();
            if (connected) link.Send(WipeFrame, JsonSerializer.SerializeToUtf8Bytes(new Wipe { At = at }, Json));
        }
        Changed?.Invoke();
    }

    // Everything below runs under the lock.

    static string NewId() => Guid.NewGuid().ToString("D").ToUpperInvariant();

    double NextTime()
    {
        double now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
        return Math.Max(now, Math.Max((messages.Count > 0 ? messages[^1].At : 0) + 0.001, wipedAt + 0.001));
    }

    void Insert(ChatMessage message)
    {
        bool outOfOrder = messages.Count > 0 && messages[^1].At > message.At;
        messages.Add(message);
        if (outOfOrder) messages.Sort((a, b) => a.At.CompareTo(b.At));
    }

    void Save()
    {
        try
        {
            var temp = IndexPath + ".tmp";
            File.WriteAllBytes(temp, JsonSerializer.SerializeToUtf8Bytes(new Index { WipedAt = wipedAt, Messages = messages }, Json));
            File.Move(temp, IndexPath, overwrite: true);
        }
        catch (IOException)
        {
        }
    }

    void Transmit(ChatMessage message)
    {
        if (!connected) return;
        link.Send(MessageFrame, JsonSerializer.SerializeToUtf8Bytes(message, Json));
        if (message.Kind != "text" && message.Size is long size && size > 0)
        {
            sending[message.Id] = 0;
            link.SendFile(message.Id, FilePath(message), size);
        }
    }

    void OnConnected()
    {
        lock (gate)
        {
            connected = true;
            link.Send(Hello, JsonSerializer.SerializeToUtf8Bytes(new Dictionary<string, object> { ["app"] = "Tether", ["protocol"] = 1 }));
            link.Send(SyncFrame, JsonSerializer.SerializeToUtf8Bytes(new Sync { Ids = messages.Select(m => m.Id).ToList(), WipedAt = wipedAt }, Json));
        }
        Changed?.Invoke();
    }

    void OnDisconnected()
    {
        lock (gate)
        {
            connected = false;
            foreach (var entry in incoming.Values.ToList()) Drop(entry);
            sending.Clear();
        }
        Changed?.Invoke();
    }

    void OnFrame(byte type, byte[] payload)
    {
        bool changed = false;
        lock (gate)
        {
            try
            {
                switch (type)
                {
                    case SyncFrame when JsonSerializer.Deserialize<Sync>(payload, Json) is { } sync:
                        if (sync.WipedAt > wipedAt) changed |= WipeThrough(sync.WipedAt);
                        var theirs = sync.Ids.ToHashSet();
                        foreach (var message in messages.Where(m => !theirs.Contains(m.Id)).ToList()) Transmit(message);
                        break;
                    case MessageFrame when JsonSerializer.Deserialize<ChatMessage>(payload, Json) is { } message:
                        if (message.Id.Length != 36 || message.At <= wipedAt || incoming.ContainsKey(message.Id)
                            || messages.Any(m => m.Id == message.Id)) break;
                        if (message.Kind == "text")
                        {
                            Insert(message);
                            Save();
                            changed = true;
                            break;
                        }
                        if (message.Kind is not ("image" or "video" or "file")) message.Kind = "file";
                        var part = Path.Combine(Parts, message.Id);
                        var entry = new Incoming(message, part, new FileStream(part, FileMode.Create, FileAccess.Write, FileShare.None));
                        incoming[message.Id] = entry;
                        if ((message.Size ?? 0) <= 0) Finish(entry);
                        changed = true;
                        break;
                    case Chunk when payload.Length > 36:
                        var id = System.Text.Encoding.ASCII.GetString(payload, 0, 36);
                        if (!incoming.TryGetValue(id, out var receiving)) break;
                        try
                        {
                            receiving.Stream.Write(payload, 36, payload.Length - 36);
                        }
                        catch (IOException)
                        {
                            Drop(receiving);
                            changed = true;
                            break;
                        }
                        receiving.Received += payload.Length - 36;
                        if (receiving.Received >= (receiving.Message.Size ?? 0))
                        {
                            Finish(receiving);
                            changed = true;
                        }
                        else
                        {
                            Interlocked.Increment(ref ProgressVersion);
                        }
                        break;
                    case WipeFrame when JsonSerializer.Deserialize<Wipe>(payload, Json) is { } order:
                        changed |= WipeThrough(order.At);
                        break;
                }
            }
            catch (JsonException)
            {
            }
        }
        if (changed) Changed?.Invoke();
    }

    void Finish(Incoming entry)
    {
        entry.Stream.Dispose();
        incoming.Remove(entry.Message.Id);
        try
        {
            File.Move(entry.Part, FilePath(entry.Message), overwrite: true);
        }
        catch (IOException)
        {
            try { File.Delete(entry.Part); } catch (Exception) { }
            return;
        }
        Insert(entry.Message);
        Save();
    }

    void Drop(Incoming entry)
    {
        try { entry.Stream.Dispose(); } catch (Exception) { }
        try { File.Delete(entry.Part); } catch (Exception) { }
        incoming.Remove(entry.Message.Id);
    }

    /// Erases every message up to `at`, with its file. True if anything went.
    bool WipeThrough(double at)
    {
        wipedAt = Math.Max(wipedAt, at);
        var gone = messages.Where(m => m.At <= wipedAt).ToList();
        var stale = incoming.Values.Where(entry => entry.Message.At <= wipedAt).ToList();
        if (gone.Count > 0)
        {
            messages = messages.Where(m => m.At > wipedAt).ToList();
            foreach (var message in gone)
            {
                if (message.Kind != "text")
                {
                    try { File.Delete(FilePath(message)); } catch (Exception) { }
                }
                sending.Remove(message.Id);
            }
            link.CancelFiles();
        }
        foreach (var entry in stale) Drop(entry);
        Save();
        return gone.Count > 0 || stale.Count > 0;
    }

    void OnFileProgress(string id, long sent, long size)
    {
        bool done;
        lock (gate)
        {
            if (!sending.ContainsKey(id)) return;
            done = sent >= size;
            if (done) sending.Remove(id); else sending[id] = (double)sent / Math.Max(1, size);
        }
        Interlocked.Increment(ref ProgressVersion);
    }

    static void Empty(string folder)
    {
        if (!Directory.Exists(folder)) return;
        foreach (var file in Directory.EnumerateFiles(folder))
        {
            try { File.Delete(file); } catch (Exception) { }
        }
        foreach (var directory in Directory.EnumerateDirectories(folder))
        {
            try { Directory.Delete(directory, recursive: true); } catch (Exception) { }
        }
    }
}

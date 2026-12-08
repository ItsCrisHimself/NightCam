using System.Buffers;
using System.Buffers.Binary;
using System.IO;
using System.Net.Sockets;
using System.Text.Json;

namespace NightCamViewer;

enum LinkState
{
    NoService,
    NoPhone,
    NoApp,
    OldApp,
    Connected,
}

/// What the phone shows over its picture: recording, and the clone and recording countdowns.
sealed record PhoneStatus(bool Recording, int? Countdown, string? Caption, bool Alert)
{
    public static readonly PhoneStatus Idle = new(false, null, null, false);

    public static PhoneStatus Parse(ReadOnlyMemory<byte> json)
    {
        try
        {
            using var document = JsonDocument.Parse(json);
            var root = document.RootElement;
            bool Flag(string name) => root.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.True;
            int? countdown = root.TryGetProperty("countdown", out var number) && number.ValueKind == JsonValueKind.Number
                ? number.GetInt32() : null;
            string? caption = root.TryGetProperty("caption", out var text) && text.ValueKind == JsonValueKind.String
                ? text.GetString() : null;
            return new PhoneStatus(Flag("recording"), countdown, caption, Flag("alert"));
        }
        catch (JsonException)
        {
            return Idle;
        }
    }
}

/// One H.264 frame in Annex B form. `Buffer` comes from the shared pool; whoever takes the chunk returns it.
sealed record VideoChunk(byte[] Buffer, int Offset, int Length, bool Key, bool Turned, long Timestamp);

/// Finds the phone on the cable, connects to NightCam on it, and keeps reconnecting.
sealed class PhoneLink
{
    public const ushort Port = 52810;
    const int Protocol = 2;
    const int MaxMessage = 64 * 1024 * 1024;

    public event Action<LinkState>? StateChanged;
    public event Action<PhoneStatus>? StatusChanged;
    /// A message the phone shows, such as a clone being placed or the phone getting hot.
    public event Action<string, bool>? NoticeReceived;
    /// The phone's lag measurements for the last second, as JSON.
    public event Action<string>? StatsReceived;
    /// Called on the link's own thread.
    public event Action<VideoChunk>? VideoReceived;

    volatile bool running;
    TcpClient? current;
    volatile NetworkStream? currentStream;
    readonly object writeLock = new();
    LinkState? reported;
    static readonly byte[] KeyFrameRequest = [1];

    public void Start()
    {
        running = true;
        new Thread(Run) { IsBackground = true, Name = "Phone link" }.Start();
    }

    public void Stop()
    {
        running = false;
        current?.Dispose();
    }

    /// Asks NightCam for a keyframe, so the picture goes on at once after the viewer missed a frame.
    /// NightCam 4.4 and later answers; older versions ignore it.
    public void RequestKeyFrame()
    {
        var stream = currentStream;
        if (stream is null) return;
        try
        {
            lock (writeLock) stream.Write(KeyFrameRequest);
        }
        catch (Exception)
        {
            // The connection is ending; the reader notices and reconnects.
        }
    }

    void Run()
    {
        while (running)
        {
            LinkState state;
            try
            {
#if DEBUG
                // Test builds only: a stand-in phone on this computer, for checking the window without an iPhone.
                if (int.TryParse(Environment.GetEnvironmentVariable("NIGHTCAM_TEST_PORT"), out var testPort))
                {
                    using var test = new TcpClient();
                    test.Connect(System.Net.IPAddress.Loopback, testPort);
                    Receive(test);
                }
#endif
                var devices = Usbmux.CableDevices();
                state = devices.Count == 0 ? LinkState.NoPhone : LinkState.NoApp;
                foreach (var device in devices)
                {
                    using var client = Usbmux.Connect(device, Port);
                    if (client is null) continue;
                    state = Receive(client);
                    break;
                }
            }
            catch (ServiceMissingException)
            {
                state = LinkState.NoService;
            }
            catch (Exception)
            {
                // The cable was pulled or NightCam left the screen; look again.
                state = LinkState.NoApp;
            }
            if (!running) break;
            StatusChanged?.Invoke(PhoneStatus.Idle);
            Report(state);
            Thread.Sleep(state is LinkState.NoService or LinkState.OldApp ? 2500 : 600);
        }
    }

    /// Reads from NightCam until the connection ends. Returns what to show afterwards.
    LinkState Receive(TcpClient client)
    {
        current = client;
        client.ReceiveTimeout = 0;
        client.ReceiveBufferSize = 8 * 1024 * 1024;
        var stream = client.GetStream();
        currentStream = stream;
        var header = new byte[5];
        bool greeted = false;
        try
        {
            while (running)
            {
                stream.ReadExactly(header);
                byte type = header[0];
                uint size = BinaryPrimitives.ReadUInt32BigEndian(header.AsSpan(1));
                if (size > MaxMessage) throw new IOException("Message too large.");
                int length = (int)size;
                var payload = ArrayPool<byte>.Shared.Rent(Math.Max(length, 16));
                bool handedOff = false;
                try
                {
                    stream.ReadExactly(payload, 0, length);
                    switch (type)
                    {
                        case 0:
                            if (HelloProtocol(payload.AsMemory(0, length)) < Protocol) return LinkState.OldApp;
                            greeted = true;
                            Report(LinkState.Connected);
                            break;
                        case 2:
                            StatusChanged?.Invoke(PhoneStatus.Parse(payload.AsMemory(0, length)));
                            break;
                        case 5 when StatsReceived is { } stats:
                            stats(System.Text.Encoding.UTF8.GetString(payload, 0, length));
                            break;
                        case 4 when NoticeReceived is { } notice:
                            if (ParseNotice(payload.AsMemory(0, length)) is { } parsed) notice(parsed.Text, parsed.Error);
                            break;
                        case 3 when greeted && length > 9 && VideoReceived is { } handler:
                            bool key = (payload[0] & 1) != 0;
                            bool turned = (payload[0] & 2) != 0;
                            long timestamp = (long)Math.Min(BinaryPrimitives.ReadUInt64BigEndian(payload.AsSpan(1, 8)), long.MaxValue);
                            handedOff = true;
                            handler(new VideoChunk(payload, 9, length - 9, key, turned, timestamp));
                            break;
                    }
                }
                finally
                {
                    if (!handedOff) ArrayPool<byte>.Shared.Return(payload);
                }
            }
            return LinkState.NoApp;
        }
        finally
        {
            current = null;
            currentStream = null;
        }
    }

    static (string Text, bool Error)? ParseNotice(ReadOnlyMemory<byte> json)
    {
        try
        {
            using var document = JsonDocument.Parse(json);
            var root = document.RootElement;
            if (!root.TryGetProperty("text", out var text) || text.ValueKind != JsonValueKind.String) return null;
            bool error = root.TryGetProperty("error", out var flag) && flag.ValueKind == JsonValueKind.True;
            return (text.GetString() ?? "", error);
        }
        catch (JsonException)
        {
            return null;
        }
    }

    static int HelloProtocol(ReadOnlyMemory<byte> json)
    {
        try
        {
            using var document = JsonDocument.Parse(json);
            return document.RootElement.TryGetProperty("protocol", out var value) && value.TryGetInt32(out var number) ? number : 1;
        }
        catch (JsonException)
        {
            return 0;
        }
    }

    void Report(LinkState state)
    {
        if (reported == state) return;
        reported = state;
        StateChanged?.Invoke(state);
    }
}

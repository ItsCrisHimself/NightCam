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

/// Finds the phone on the cable, connects to NightCam on it, and keeps reconnecting.
sealed class PhoneLink(FrameDecoder decoder)
{
    public const ushort Port = 52810;
    const int MaxMessage = 32 * 1024 * 1024;

    public event Action<LinkState>? StateChanged;
    public event Action<PhoneStatus>? StatusChanged;

    volatile bool running;
    TcpClient? current;
    LinkState? reported;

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
                    Receive(client);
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
            Thread.Sleep(state == LinkState.NoService ? 2000 : 600);
        }
    }

    void Receive(TcpClient client)
    {
        current = client;
        client.ReceiveTimeout = 0;
        client.ReceiveBufferSize = 4 * 1024 * 1024;
        var stream = client.GetStream();
        var header = new byte[5];
        bool greeted = false;
        try
        {
            while (running)
            {
                stream.ReadExactly(header);
                byte type = header[0];
                int length = (int)Math.Min(BinaryPrimitives.ReadUInt32BigEndian(header.AsSpan(1)), int.MaxValue);
                if (length > MaxMessage) throw new IOException("Message too large.");
                var payload = ArrayPool<byte>.Shared.Rent(Math.Max(length, 1));
                try
                {
                    stream.ReadExactly(payload, 0, length);
                }
                catch
                {
                    ArrayPool<byte>.Shared.Return(payload);
                    throw;
                }
                switch (type)
                {
                    case 0:
                        greeted = true;
                        ArrayPool<byte>.Shared.Return(payload);
                        Report(LinkState.Connected);
                        break;
                    case 1 when greeted:
                        decoder.Submit(payload, length);
                        break;
                    case 2:
                        StatusChanged?.Invoke(PhoneStatus.Parse(payload.AsMemory(0, length)));
                        ArrayPool<byte>.Shared.Return(payload);
                        break;
                    default:
                        ArrayPool<byte>.Shared.Return(payload);
                        break;
                }
            }
        }
        finally
        {
            current = null;
        }
    }

    void Report(LinkState state)
    {
        if (reported == state) return;
        reported = state;
        StateChanged?.Invoke(state);
    }
}

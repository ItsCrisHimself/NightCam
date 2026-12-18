using System.Buffers.Binary;
using System.IO;
using System.Net.Sockets;
using System.Text;

namespace Tether;

enum LinkState
{
    NoService,
    NoPhone,
    NoApp,
    Connected,
}

/// The cable connection to Tether on the iPhone, through Apple's USB service. Nothing here uses the network:
/// the service listens only on this PC (127.0.0.1) and only phones plugged in by cable are used.
///
/// Every message is one byte for its type, four for its length (big-endian), then the payload.
sealed class Link
{
    public const ushort Port = 52811;
    public const int ChunkSize = 256 * 1024;
    const int MaxFrame = 16 * 1024 * 1024;

    abstract record Job;
    sealed record FrameJob(byte Type, byte[] Payload) : Job;
    sealed record FileJob(string Id, string Path, long Offset, long Size) : Job;

    public event Action<LinkState>? StateChanged;
    public Action? Connected;
    public Action? Disconnected;
    /// Called on the link's thread; the next message isn't read until it returns.
    public Action<byte, byte[]>? FrameReceived;
    /// A file's id, the bytes sent so far, and its size.
    public Action<string, long, long>? FileProgress;

    readonly object gate = new();
    readonly Queue<Job> jobs = new();
    int connection;
    bool open;
    volatile bool running;
    volatile TcpClient? current;
    LinkState? reported;

    public void Start()
    {
        running = true;
        new Thread(Run) { IsBackground = true, Name = "Tether link" }.Start();
    }

    public void Stop()
    {
        running = false;
        current?.Dispose();
    }

    public void Send(byte type, byte[] payload) => Add(new FrameJob(type, payload));

    /// Sends a file in chunks. Other messages go out between its chunks, so a big video doesn't hold up text.
    public void SendFile(string id, string path, long size) => Add(new FileJob(id, path, 0, size));

    public void CancelFiles()
    {
        lock (gate)
        {
            var keep = jobs.Where(job => job is not FileJob).ToList();
            jobs.Clear();
            foreach (var job in keep) jobs.Enqueue(job);
        }
    }

    void Add(Job job)
    {
        lock (gate)
        {
            if (!open) return;
            jobs.Enqueue(job);
            Monitor.PulseAll(gate);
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
                // Test builds only: a stand-in phone on this computer.
                if (int.TryParse(Environment.GetEnvironmentVariable("TETHER_TEST_PORT"), out var testPort))
                {
                    using var test = new TcpClient();
                    test.Connect(System.Net.IPAddress.Loopback, testPort);
                    Talk(test);
                }
#endif
                var devices = Usbmux.CableDevices();
                state = devices.Count == 0 ? LinkState.NoPhone : LinkState.NoApp;
                foreach (var device in devices)
                {
                    using var client = Usbmux.Connect(device, Port);
                    if (client is null) continue;
                    Talk(client);
                    break;
                }
            }
            catch (ServiceMissingException)
            {
                state = LinkState.NoService;
            }
            catch (Exception)
            {
                // The cable was pulled or Tether left the phone's screen; look again.
                state = LinkState.NoApp;
            }
            if (!running) break;
            Report(state);
            Thread.Sleep(state == LinkState.NoService ? 2500 : 700);
        }
    }

    void Talk(TcpClient client)
    {
        current = client;
        client.NoDelay = true;
        client.ReceiveTimeout = 0;
        client.SendTimeout = 0;
        client.ReceiveBufferSize = 4 * 1024 * 1024;
        client.SendBufferSize = 4 * 1024 * 1024;
        var stream = client.GetStream();
        int id;
        lock (gate)
        {
            id = ++connection;
            open = true;
            jobs.Clear();
        }
        var sender = new Thread(() => SendLoop(stream, id, client)) { IsBackground = true, Name = "Tether sender" };
        sender.Start();
        Report(LinkState.Connected);
        Connected?.Invoke();
        try
        {
            var header = new byte[5];
            while (running)
            {
                stream.ReadExactly(header);
                uint size = BinaryPrimitives.ReadUInt32BigEndian(header.AsSpan(1));
                if (size > MaxFrame) throw new IOException("Message too large.");
                var payload = new byte[size];
                stream.ReadExactly(payload);
                FrameReceived?.Invoke(header[0], payload);
            }
        }
        finally
        {
            lock (gate)
            {
                open = false;
                connection++;
                jobs.Clear();
                Monitor.PulseAll(gate);
            }
            client.Dispose();
            sender.Join(3000);
            current = null;
            Disconnected?.Invoke();
        }
    }

    void SendLoop(NetworkStream stream, int id, TcpClient client)
    {
        var buffer = new byte[36 + ChunkSize];
        var header = new byte[5];
        try
        {
            while (true)
            {
                Job job;
                lock (gate)
                {
                    while (jobs.Count == 0 && connection == id) Monitor.Wait(gate);
                    if (connection != id) return;
                    job = jobs.Dequeue();
                }
                switch (job)
                {
                    case FrameJob frame:
                        Write(stream, header, frame.Type, frame.Payload, frame.Payload.Length);
                        break;
                    case FileJob file:
                        int read;
                        try
                        {
                            using var input = new FileStream(file.Path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
                            input.Position = file.Offset;
                            read = input.ReadAtLeast(buffer.AsSpan(36, ChunkSize), ChunkSize, throwOnEndOfStream: false);
                        }
                        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                        {
                            continue;
                        }
                        if (read == 0) continue;
                        Encoding.ASCII.GetBytes(file.Id, 0, 36, buffer, 0);
                        Write(stream, header, 3, buffer, 36 + read);
                        long sent = file.Offset + read;
                        FileProgress?.Invoke(file.Id, sent, file.Size);
                        if (sent < file.Size)
                        {
                            lock (gate)
                            {
                                if (connection == id) jobs.Enqueue(file with { Offset = sent });
                            }
                        }
                        break;
                }
            }
        }
        catch (Exception)
        {
            // The connection broke; the reader notices too.
            try { client.Dispose(); } catch (Exception) { }
        }
    }

    static void Write(NetworkStream stream, byte[] header, byte type, byte[] payload, int length)
    {
        header[0] = type;
        BinaryPrimitives.WriteUInt32BigEndian(header.AsSpan(1), (uint)length);
        stream.Write(header, 0, 5);
        stream.Write(payload, 0, length);
    }

    void Report(LinkState state)
    {
        if (reported == state) return;
        reported = state;
        StateChanged?.Invoke(state);
    }
}

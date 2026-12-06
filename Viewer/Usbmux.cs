using System.Buffers.Binary;
using System.IO;
using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Xml;
using System.Xml.Linq;

namespace NightCamViewer;

/// Apple's USB service (Apple Mobile Device Service) isn't installed or isn't running.
sealed class ServiceMissingException() : Exception("Apple Mobile Device Service isn't running.");

/// Talks to Apple Mobile Device Service, which carries connections to an iPhone through its USB cable.
/// The service only listens on this computer (127.0.0.1), and the viewer only uses cable connections.
static class Usbmux
{
    const int ServicePort = 27015;
    static int tag;

    /// Phones plugged in by cable. Phones the service reaches over Wi-Fi are left out on purpose.
    public static List<int> CableDevices()
    {
        using var client = Open();
        var stream = client.GetStream();
        Send(stream, Request("ListDevices"));
        var reply = Receive(stream);
        var devices = new List<int>();
        if (reply.TryGetValue("DeviceList", out var list) && list is List<object?> entries)
        {
            foreach (var entry in entries.OfType<Dictionary<string, object?>>())
            {
                if (entry.TryGetValue("Properties", out var value) && value is Dictionary<string, object?> properties
                    && properties.TryGetValue("ConnectionType", out var type) && type as string == "USB"
                    && properties.TryGetValue("DeviceID", out var id) && id is long deviceId)
                {
                    devices.Add((int)deviceId);
                }
            }
        }
        return devices;
    }

    /// A connection to `port` on the phone, or null if no app on the phone is listening there.
    public static TcpClient? Connect(int deviceId, ushort port)
    {
        var client = Open();
        try
        {
            var stream = client.GetStream();
            // The service wants the port in network byte order.
            int swapped = (port >> 8) | ((port & 0xFF) << 8);
            Send(stream, Request("Connect", ("DeviceID", deviceId), ("PortNumber", swapped)));
            var reply = Receive(stream);
            if (reply.TryGetValue("Number", out var number) && number is long result && result == 0)
            {
                return client;
            }
        }
        catch
        {
            client.Dispose();
            throw;
        }
        client.Dispose();
        return null;
    }

    static TcpClient Open()
    {
        var client = new TcpClient { NoDelay = true, ReceiveTimeout = 5000, SendTimeout = 5000 };
        try
        {
            client.Connect(IPAddress.Loopback, ServicePort);
        }
        catch (SocketException)
        {
            client.Dispose();
            throw new ServiceMissingException();
        }
        return client;
    }

    static byte[] Request(string messageType, params (string Key, int Value)[] numbers)
    {
        var dict = new XElement("dict",
            new XElement("key", "BundleID"), new XElement("string", "com.nightcam.viewer"),
            new XElement("key", "ClientVersionString"), new XElement("string", "NightCam Viewer 1.0"),
            new XElement("key", "MessageType"), new XElement("string", messageType),
            new XElement("key", "ProgName"), new XElement("string", "NightCamViewer"),
            new XElement("key", "kLibUSBMuxVersion"), new XElement("integer", 3));
        foreach (var (key, value) in numbers)
        {
            dict.Add(new XElement("key", key), new XElement("integer", value.ToString(CultureInfo.InvariantCulture)));
        }
        var document = new XDocument(
            new XDeclaration("1.0", "UTF-8", null),
            new XDocumentType("plist", "-//Apple//DTD PLIST 1.0//EN", "http://www.apple.com/DTDs/PropertyList-1.0.dtd", null),
            new XElement("plist", new XAttribute("version", "1.0"), dict));
        using var memory = new MemoryStream();
        using (var writer = XmlWriter.Create(memory, new XmlWriterSettings { Encoding = new UTF8Encoding(false) }))
        {
            document.Save(writer);
        }
        return memory.ToArray();
    }

    // Each message has a 16-byte little-endian header: total length, version 1 (plist), type 8 (plist), tag.
    static void Send(NetworkStream stream, byte[] payload)
    {
        var header = new byte[16];
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(0), (uint)(header.Length + payload.Length));
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(4), 1);
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(8), 8);
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(12), (uint)Interlocked.Increment(ref tag));
        stream.Write(header);
        stream.Write(payload);
    }

    static Dictionary<string, object?> Receive(NetworkStream stream)
    {
        var header = new byte[16];
        stream.ReadExactly(header);
        uint length = BinaryPrimitives.ReadUInt32LittleEndian(header);
        if (length < 16 || length > 4 * 1024 * 1024) throw new IOException("Unexpected reply from Apple Mobile Device Service.");
        var body = new byte[length - 16];
        stream.ReadExactly(body);
        return Plist.Parse(body) as Dictionary<string, object?>
            ?? throw new IOException("Unexpected reply from Apple Mobile Device Service.");
    }
}

/// Reads the small XML property lists the USB service replies with.
static class Plist
{
    public static object? Parse(byte[] xml)
    {
        var settings = new XmlReaderSettings { DtdProcessing = DtdProcessing.Ignore, XmlResolver = null };
        using var reader = XmlReader.Create(new MemoryStream(xml), settings);
        var root = XDocument.Load(reader).Root?.Elements().FirstOrDefault();
        return root is null ? null : Value(root);
    }

    static object? Value(XElement element) => element.Name.LocalName switch
    {
        "dict" => Dict(element),
        "array" => element.Elements().Select(Value).ToList(),
        "string" => element.Value,
        "integer" => long.TryParse(element.Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var number) ? number : 0L,
        "real" => double.TryParse(element.Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var real) ? real : 0.0,
        "true" => true,
        "false" => false,
        "data" => Convert.FromBase64String(string.Concat(element.Value.Where(c => !char.IsWhiteSpace(c)))),
        _ => element.Value,
    };

    static Dictionary<string, object?> Dict(XElement element)
    {
        var result = new Dictionary<string, object?>();
        string? key = null;
        foreach (var child in element.Elements())
        {
            if (child.Name.LocalName == "key")
            {
                key = child.Value;
            }
            else if (key is not null)
            {
                result[key] = Value(child);
                key = null;
            }
        }
        return result;
    }
}

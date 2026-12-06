using System.Buffers;
using System.IO;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace NightCamViewer;

/// Decoded pixels, rented from the shared pool. Whoever takes the frame returns the pixels.
sealed record DecodedFrame(byte[] Pixels, int Width, int Height, int Stride);

/// Decodes only the newest picture, so the viewer never falls behind the phone.
sealed class FrameDecoder
{
    readonly object gate = new();
    readonly AutoResetEvent wake = new(false);
    byte[]? pending;
    int pendingLength;

    /// Called on the decoding thread.
    public event Action<DecodedFrame>? Decoded;

    public void Start()
    {
        new Thread(Run) { IsBackground = true, Name = "Frame decoder" }.Start();
    }

    /// Takes ownership of `data`, which comes from the shared pool.
    public void Submit(byte[] data, int length)
    {
        byte[]? skipped;
        lock (gate)
        {
            skipped = pending;
            pending = data;
            pendingLength = length;
        }
        if (skipped is not null) ArrayPool<byte>.Shared.Return(skipped);
        wake.Set();
    }

    void Run()
    {
        while (true)
        {
            wake.WaitOne();
            byte[]? data;
            int length;
            lock (gate)
            {
                data = pending;
                length = pendingLength;
                pending = null;
            }
            if (data is null) continue;
            try
            {
                Decode(data, length);
            }
            catch (Exception)
            {
                // A damaged picture is skipped; the next one replaces it a moment later.
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(data);
            }
        }
    }

    void Decode(byte[] data, int length)
    {
        using var stream = new MemoryStream(data, 0, length, writable: false);
        var decoder = new JpegBitmapDecoder(stream, BitmapCreateOptions.IgnoreColorProfile | BitmapCreateOptions.PreservePixelFormat,
                                            BitmapCacheOption.Default);
        BitmapSource frame = decoder.Frames[0];
        if (frame.Format != PixelFormats.Bgr32) frame = new FormatConvertedBitmap(frame, PixelFormats.Bgr32, null, 0);
        int width = frame.PixelWidth;
        int height = frame.PixelHeight;
        int stride = width * 4;
        var pixels = ArrayPool<byte>.Shared.Rent(stride * height);
        try
        {
            frame.CopyPixels(pixels, stride, 0);
        }
        catch
        {
            ArrayPool<byte>.Shared.Return(pixels);
            throw;
        }
        if (Decoded is { } handler)
        {
            handler(new DecodedFrame(pixels, width, height, stride));
        }
        else
        {
            ArrayPool<byte>.Shared.Return(pixels);
        }
    }
}

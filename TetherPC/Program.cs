using System.Windows;

namespace Tether;

static class Program
{
    [STAThread]
    static void Main()
    {
        // One Tether at a time: two would fight over the phone's connection and the chat folder.
        using var single = new Mutex(true, "Tether.SingleInstance", out bool first);
        if (!first) return;
        var app = new Application { ShutdownMode = ShutdownMode.OnMainWindowClose };
        app.Run(new ChatWindow());
    }
}

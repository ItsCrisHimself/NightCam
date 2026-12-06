using System.Windows;

namespace NightCamViewer;

static class Program
{
    [STAThread]
    static void Main()
    {
        var app = new Application { ShutdownMode = ShutdownMode.OnMainWindowClose };
        app.Run(new ViewerWindow());
    }
}

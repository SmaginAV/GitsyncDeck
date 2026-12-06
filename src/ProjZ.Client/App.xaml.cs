using System.Windows;
using ProjZ.Client.Protocol;

namespace ProjZ.Client;

public partial class App : Application
{
    protected override void OnStartup(StartupEventArgs e)
    {
        DispatcherUnhandledException += (_, failure) =>
        {
            if (MainWindow is not MainWindow window || failure.Exception is OutOfMemoryException or AccessViolationException) return;
            window.ReportClientError(failure.Exception);
            failure.Handled = true;
        };
        AppDomain.CurrentDomain.UnhandledException += (_, failure) =>
        {
            if (failure.ExceptionObject is Exception error) ClientErrorLog.Write("unhandled-exception", error);
        };
        base.OnStartup(e);
    }
}

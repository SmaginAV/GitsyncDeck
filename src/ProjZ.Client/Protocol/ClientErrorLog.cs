using System.Diagnostics;

namespace ProjZ.Client.Protocol;

internal static class ClientErrorLog
{
    internal static string SettingsDirectory => Environment.GetEnvironmentVariable("PROJZ_UI_SETTINGS") ??
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ProjZ");

    internal static bool Write(string operation, Exception error)
    {
        try
        {
            var directory = SettingsDirectory;
            Directory.CreateDirectory(directory);
            File.WriteAllText(Path.Combine(directory, "last-client-error.txt"), Format(operation, error));
            return true;
        }
        catch (Exception failure) when (failure is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException)
        {
            return false;
        }
    }

    internal static string Format(string operation, Exception error) =>
        $"{DateTimeOffset.Now:O}\nProjZ {typeof(ClientErrorLog).Assembly.GetName().Version}\n{operation}\n" +
        $"{error.GetType().FullName}\n{new StackTrace(error, fNeedFileInfo: false)}";
}

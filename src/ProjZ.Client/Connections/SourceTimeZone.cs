using System.Net;

namespace ProjZ.Client.Connections;

internal static class SourceTimeZone
{
    internal const string Default = "Europe/Moscow";

    internal static string Suggest(string endpoint, string? sshHost, string? ubuntuTimeZone)
    {
        if (sshHost is null || ubuntuTimeZone is null ||
            !Uri.TryCreate(endpoint.Trim(), UriKind.Absolute, out var uri) ||
            uri.Scheme is not ("tcp" or "http" or "https") || uri.Host.Length == 0)
            return Default;

        var sourceHost = uri.IdnHost.Trim('[', ']').TrimEnd('.');
        var connectedHost = sshHost.Trim('[', ']').TrimEnd('.');
        if (sourceHost.Equals("localhost", StringComparison.OrdinalIgnoreCase) ||
            sourceHost.Equals(connectedHost, StringComparison.OrdinalIgnoreCase))
            return ubuntuTimeZone;

        if (IPAddress.TryParse(sourceHost, out var sourceAddress) &&
            (IPAddress.IsLoopback(sourceAddress) ||
             (IPAddress.TryParse(connectedHost, out var connectedAddress) && sourceAddress.Equals(connectedAddress))))
            return ubuntuTimeZone;

        return Default;
    }
}

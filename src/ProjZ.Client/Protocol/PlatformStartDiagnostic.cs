using System.Globalization;
using System.Text.RegularExpressions;

namespace ProjZ.Client.Protocol;

internal sealed partial record PlatformStartDiagnostic(byte ExitCode, long? CreateResult, string? Display = null, bool? HasOutput = null)
{
    [GeneratedRegex(@"\[1cv8 exit=([0-9]{1,3})(?: result=(-?[0-9]{1,10}))?(?: display=(headless|xvfb))?(?: output=(empty|present))?\]\z", RegexOptions.CultureInvariant)]
    private static partial Regex ResultSuffix();

    internal static PlatformStartDiagnostic? FromMessage(string message)
    {
        var match = ResultSuffix().Match(message);
        if (!match.Success || !byte.TryParse(match.Groups[1].Value, CultureInfo.InvariantCulture, out var exitCode)) return null;
        return new(exitCode, long.TryParse(match.Groups[2].Value, CultureInfo.InvariantCulture, out var result) ? result : null,
            match.Groups[3].Success ? match.Groups[3].Value : null, match.Groups[4].Success ? match.Groups[4].Value == "present" : null);
    }
}

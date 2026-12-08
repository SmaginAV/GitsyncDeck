using System.Globalization;
using System.Reflection;
using System.Text.Json;

namespace ProjZ.Client.Protocol;

internal static class DiagnosticReport
{
    internal static async Task<string> SaveAsync(string directory, byte[] report, CancellationToken token)
    {
        Directory.CreateDirectory(directory);
        var name = "projz-diagnostics-" + DateTimeOffset.Now.ToString("yyyyMMdd-HHmmss-fff", CultureInfo.InvariantCulture) + ".json";
        var path = Path.Combine(directory, name);
        await File.WriteAllBytesAsync(path, report, token);
        return name;
    }

    public static byte[] Create(string ssh, DoctorResult? doctor, AccessProbe? source, AccessProbe? git, RunStatusResult? run,
        string? trialCode = null, SourceTrialResult? trial = null,
        PlatformStartDiagnostic? sourceStart = null, PlatformStartDiagnostic? trialStart = null)
    {
        var applicationVersion = Assembly.GetExecutingAssembly().GetName().Version?.ToString(3);
        return JsonSerializer.SerializeToUtf8Bytes(new
        {
            format = "projz-diagnostics-v1",
            applicationVersion,
            generatedAt = DateTimeOffset.UtcNow,
            ssh = SafeCode(ssh),
            ubuntu = doctor is null ? null : new
            {
                script = Version(doctor.ScriptVersion),
                git = Version(doctor.GitVersion),
                gitsync = Version(doctor.GitsyncVersion),
                oneScript = Version(doctor.OneScriptVersion),
                doctor.SchemaVersion,
                doctor.ExecutorReady,
                doctor.ProductionReady,
                doctor.Systemd
            },
            source = source is null ? null : new { code = SafeCode(source.Code), source.LatestVersion, platformStart = sourceStart },
            git = git is null ? null : new
            {
                code = SafeCode(git.Code),
                git.BranchExists,
                writeAccess = git.WriteAccess == "denied" ? "denied" : "notVerified"
            },
            trial = trialCode is null ? null : new { code = SafeCode(trialCode), version = trial?.Version, files = trial?.Files, bytes = trial?.Bytes, platformStart = trialStart },
            operation = run is null ? null : new
            {
                status = run.Operation?.Status switch
                {
                    "queued" or "running" or "completed" or "failed" or "interrupted" => run.Operation.Status,
                    _ => null
                },
                run.State.LastExportedVersion,
                run.State.LastPublishedVersion,
                error = run.Operation?.ErrorCode is { } code ? SafeCode(code) : null
            }
        }, new JsonSerializerOptions { WriteIndented = true });
    }

    private static string? Version(string text)
    {
        const string gitPrefix = "git version ";
        if (text.StartsWith(gitPrefix, StringComparison.Ordinal)) text = text[gitPrefix.Length..];
        return System.Version.TryParse(text, out var version) ? version.ToString() : null;
    }

    private static string SafeCode(string code) => code switch
    {
        "OK" or "DISCONNECTED" or "NO_CONNECTION" or "CONNECTION_FAILED" or "SSH_AUTH" or "HOST_KEY_CHANGED" or
        "HOST_KEY_UNKNOWN" or "BUSY" or "UNKNOWN_OPERATION" or "SOURCE_ACCESS_REQUIRED" or "SOURCE_RUNTIME_NOT_READY" or
        "EXECUTOR_NOT_READY" or "SOURCE_PLATFORM" or "SOURCE_AUTH" or "SOURCE_ID_CHANGED" or "SOURCE_HISTORY" or
        "SOURCE_PLATFORM_START" or "SOURCE_LICENSE" or "SOURCE_DISPLAY_REQUIRED" or "SOURCE_LIBRARY_REQUIRED" or
        "SOURCE_PLATFORM_DISK" or "SOURCE_PLATFORM_PERMISSIONS" or "SOURCE_PLATFORM_PARAMETERS" or
        "SOURCE_PLATFORM_TIMEOUT" or "SOURCE_ARGUMENT_FORMAT" or "SOURCE_CONVERTER_MISSING" or "SOURCE_CONVERSION" or
        "SOURCE_DATABASE_AUTH" or "SOURCE_DATABASE_MISSING" or "SOURCE_DATABASE_UNAVAILABLE" or "SOURCE_PLATFORM_MISMATCH" or
        "SOURCE_REPOSITORY_UNAVAILABLE" or "SOURCE_REPORT_FAILED" or "SOURCE_DUMP_FAILED" or
        "SOURCE_EXTENSION_REQUIRED" or "SOURCE_EXTENSION_MISSING" or
        "SOURCE_EXPORT" or "SOURCE_GAP" or "SOURCE_VERSION_MISSING" or "GIT_ACCESS_REQUIRED" or "GIT_AUTH" or
        "GIT_TRUST" or "GIT_UNAVAILABLE" or "GIT_WRITE_DENIED" or "GIT_FAILED" or "GIT_HISTORY" or "GIT_BRANCH_CHANGED" or
        "GIT_INITIAL_BRANCH" or "GIT_PROTECTED_BRANCH" or "GIT_PROJECT_WRITE" or "GIT_COMMITTER_EMAIL" or
        "GIT_AUTHOR_EMAIL" or "GIT_SIGNATURE_REQUIRED" or "GIT_COMMIT_MESSAGE" or "GIT_FILE_SIZE" or "GIT_HOOK_DECLINED" or
        "GIT_PUSH_TIMEOUT" or "GIT_PUSH_STALLED" or "GIT_PUSH_SIZE" or "GIT_PUSH_GATEWAY" or
        "GIT_BRANCH_EXISTS" or "GIT_BRANCH_MISSING" or "GIT_NOT_CONFIRMED" or "STORAGE_ERROR" => code,
        _ => "CHECK_FAILED"
    };
}

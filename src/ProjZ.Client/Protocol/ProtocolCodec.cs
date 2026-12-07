using System.Text.Json;
using System.Text.Json.Serialization;

namespace ProjZ.Client.Protocol;

public sealed class ProtocolException(string code) : Exception("Несовместимый или повреждённый ответ сервера.")
{
    public string Code { get; } = code;
}

public static class ProtocolCodec
{
    public const int SchemaVersion = 2;
    public const int MaxRequestBytes = 65_536;
    public const int MaxResponseBytes = 262_144;
    private static readonly JsonSerializerOptions Options = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
        RespectRequiredConstructorParameters = true,
        RespectNullableAnnotations = true,
        AllowDuplicateProperties = false,
        MaxDepth = 16
    };

    public static byte[] Encode<T>(ControlRequest<T> request)
    {
        if (request.SchemaVersion != SchemaVersion || request.RequestId == Guid.Empty)
            throw new ProtocolException("INVALID_REQUEST");
        var bytes = JsonSerializer.SerializeToUtf8Bytes(request, Options);
        if (bytes.Length > MaxRequestBytes)
        {
            System.Security.Cryptography.CryptographicOperations.ZeroMemory(bytes);
            throw new ProtocolException("REQUEST_TOO_LARGE");
        }
        return bytes;
    }

    public static ControlReply<T> Decode<T>(ReadOnlyMemory<byte> json, Guid expectedRequestId) where T : class
    {
        if (json.Length > MaxResponseBytes) throw new ProtocolException("RESPONSE_TOO_LARGE");
        try
        {
            using var document = JsonDocument.Parse(json, new JsonDocumentOptions { MaxDepth = 16, AllowDuplicateProperties = false });
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object) throw new ProtocolException("INVALID_RESPONSE");
            var properties = root.EnumerateObject().Select(p => p.Name).ToArray();
            string[] required = ["schemaVersion", "requestId", "ok", "result", "error"];
            if (properties.Length != required.Length || required.Any(p => !properties.Contains(p)))
                throw new ProtocolException("INVALID_RESPONSE");
            if (root.GetProperty("schemaVersion").GetInt32() != SchemaVersion)
                throw new ProtocolException("UNSUPPORTED_SCHEMA");
            if (root.GetProperty("requestId").GetGuid() != expectedRequestId)
                throw new ProtocolException("REQUEST_ID_MISMATCH");
            var ok = root.GetProperty("ok").GetBoolean();
            var result = root.GetProperty("result");
            var error = root.GetProperty("error");
            if (ok)
            {
                if (error.ValueKind != JsonValueKind.Null || result.ValueKind != JsonValueKind.Object)
                    throw new ProtocolException("INVALID_RESPONSE");
                var value = result.Deserialize<T>(Options) ?? throw new ProtocolException("INVALID_RESPONSE");
                // Earlier 0.5.0 services returned the report command's default
                // version (0) when that command failed. No version was read.
                if (value is AccessProbe { Kind: "source", LatestVersion: 0,
                    Code: "SOURCE_AUTH" or "SOURCE_VERSION_MISSING" or "SOURCE_HISTORY" or "STORAGE_ERROR" } probe)
                    value = (T)(object)(probe with { LatestVersion = null });
                ValidateResult(value);
                return new(expectedRequestId, value, null);
            }
            if (result.ValueKind != JsonValueKind.Null || error.ValueKind != JsonValueKind.Object)
                throw new ProtocolException("INVALID_RESPONSE");
            return new(expectedRequestId, null, error.Deserialize<ControlError>(Options) ?? throw new ProtocolException("INVALID_RESPONSE"));
        }
        catch (Exception error) when (error is JsonException or InvalidOperationException or FormatException or OverflowException)
        {
            // Raw JSON and parser details may contain credentials; never surface them.
            throw new ProtocolException("INVALID_RESPONSE");
        }
    }

    private static void ValidateResult(object value)
    {
        switch (value)
        {
            case ProfileSnapshot snapshot:
                if (snapshot.Profile.ProfileId == Guid.Empty) throw new ProtocolException("INVALID_RESPONSE");
                ValidateState(snapshot.State);
                break;
            case ProfileListResult list:
                if (list.Profiles.Any(p => p is null) || list.Profiles.Select(p => p.Profile.ProfileId).Distinct().Count() != list.Profiles.Length)
                    throw new ProtocolException("INVALID_RESPONSE");
                foreach (var profile in list.Profiles) ValidateResult(profile);
                break;
            case RunStatusResult status:
                if (status.ProfileId == Guid.Empty) throw new ProtocolException("INVALID_RESPONSE");
                ValidateState(status.State);
                break;
            case HistoryPlanResult history:
                if (history.ProfileId == Guid.Empty ||
                    history.Proof is not null && !IsLowerHex(history.Proof, 64) ||
                    history.Plan is { } plan &&
                    (plan.FirstVersion < 1 || plan.BaselineVersion < 0 ||
                     plan.Mode is not ("full" or "partial" or "resume" or "append") ||
                     (plan.Mode is "resume" or "append"
                         ? plan.BaselineSha is null || !IsLowerHex(plan.BaselineSha, 40) ||
                           (plan.Mode == "append" ? plan.BaselineVersion != 0
                               : plan.BaselineVersion < 1 || plan.BaselineVersion != plan.FirstVersion - 1)
                         : plan.BaselineVersion != 0 || plan.BaselineSha is not null ||
                           (plan.Mode == "full" ? plan.FirstVersion != 1 : plan.FirstVersion < 2))))
                    throw new ProtocolException("INVALID_RESPONSE");
                break;
            case RunLogResult log:
                if (log.ProfileId == Guid.Empty || log.Entries.Length > 100 || log.Entries.Any(entry => entry is null))
                    throw new ProtocolException("INVALID_RESPONSE");
                long previous = 0;
                foreach (var entry in log.Entries)
                {
                    if (entry.Sequence <= previous) throw new ProtocolException("INVALID_RESPONSE");
                    previous = entry.Sequence;
                }
                if (log.NextCursor < previous) throw new ProtocolException("INVALID_RESPONSE");
                break;
            case SessionDatabaseSettings database:
                if (database.ProfileId == Guid.Empty || database.Address is null || database.Username is null ||
                    database.Address.Length > 512 || database.Username.Length > 256 ||
                    database.Address.Any(char.IsControl) || database.Username.Any(char.IsControl) ||
                    database.Address.Length == 0 && database.Username.Length != 0)
                    throw new ProtocolException("INVALID_RESPONSE");
                break;
            case AccessStatus access:
                if (access.ProfileId == Guid.Empty || access.GitMode is not ("https" or "ssh") ||
                    (access.GitMode == "https" && (access.PublicKey is not null || access.Fingerprint is not null)) ||
                    (access.GitMode == "ssh" && (access.CustomCa ||
                        access.GitSaved && (access.Fingerprint is null || access.PublicKey is null))) ||
                    access.PublicKey is { } key && (key.Length > 256 || !key.StartsWith("ssh-ed25519 ", StringComparison.Ordinal) || key.Any(char.IsControl)) ||
                    access.Fingerprint is { } pin && (pin.Length != 50 || !pin.StartsWith("SHA256:", StringComparison.Ordinal) || pin.Any(char.IsControl)))
                    throw new ProtocolException("INVALID_RESPONSE");
                break;
            case AccessProbe probe:
                if (probe.ProfileId == Guid.Empty || probe.Kind is not ("source" or "git") ||
                    probe.Code.Length is < 2 or > 64 || !probe.Code.All(c => c is >= 'A' and <= 'Z' or >= '0' and <= '9' or '_') ||
                    probe.WriteAccess is not ("notVerified" or "denied") ||
                    (probe.Kind == "source" && (probe.BranchExists is not null || probe.WriteAccess != "notVerified" ||
                        (probe.Code == "OK" ? probe.LatestVersion is < 0 : probe.LatestVersion is not null))) ||
                    (probe.Kind == "git" && (probe.LatestVersion is not null || (probe.Code == "OK") != probe.BranchExists.HasValue)))
                    throw new ProtocolException("INVALID_RESPONSE");
                break;
            case SourceTrialResult trial:
                if (trial.ProfileId == Guid.Empty || trial.Version < 0 || trial.Files <= 0 || trial.Bytes < 0)
                    throw new ProtocolException("INVALID_RESPONSE");
                break;
        }
    }

    private static void ValidateState(ProfileState state)
    {
        if (state.LastPublishedVersion < 0 || state.LastExportedVersion < state.LastPublishedVersion)
            throw new ProtocolException("INVALID_RESPONSE");
    }

    private static bool IsLowerHex(string value, int length) =>
        value.Length == length && value.All(character => character is >= '0' and <= '9' or >= 'a' and <= 'f');
}

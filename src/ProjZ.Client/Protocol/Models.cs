using System.Text.Json.Serialization;

namespace ProjZ.Client.Protocol;

// These models belong to the Windows client. Ubuntu uses jq, never a .NET assembly.
public sealed record ControlRequest<T>(int SchemaVersion, Guid RequestId, string Operation, T Parameters);
public sealed record EmptyParameters;
public sealed record ProfileParameters(Guid ProfileId);
public sealed record CloneProfileParameters(Guid ProfileId, string Endpoint, string Remote, string Name, string StorageName,
    string Username, string Password, string Branch, Dictionary<string, GitAuthor> Authors, string? GitUsername = null, string? GitToken = null)
{
    public override string ToString() => nameof(CloneProfileParameters);
}
public sealed record RunStatusParameters(Guid ProfileId, Guid? OperationId = null);
public sealed record RunLogParameters(Guid ProfileId, long Cursor = 0, int Limit = 50);
public sealed record SourceSettings(string Endpoint, string Identity, string PlatformVersion, string CredentialRef,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ExtensionName = null);
public sealed record TargetSettings(string Remote, string Branch, string CredentialRef,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? BotEmail = null);
public sealed record ScheduleSettings(bool Enabled, int Interval, string Unit);
public sealed record SaveProfileParameters(Guid? ProfileId, string Name, string ConnectionId,
    SourceSettings Source, TargetSettings Target, string TimeZone);
public sealed record SetScheduleParameters(Guid ProfileId, bool Enabled, int Interval, string Unit);
public sealed record ProfileConfiguration(Guid ProfileId, string Name, string ConnectionId,
    SourceSettings Source, TargetSettings Target, string TimeZone, ScheduleSettings Schedule);
public sealed record ProfileState(bool TransferStarted, long LastExportedVersion, long LastPublishedVersion,
    string? LastExportedSha, string? LastPublishedSha, Guid? LastOperationId, string Status);
public sealed record ProfileSnapshot(ProfileConfiguration Profile, ProfileState State);
public sealed record ProfileListResult(ProfileSnapshot[] Profiles);
public sealed record Capabilities(bool RunStart, bool ScheduleEnable, bool SourceTrial = false);
public sealed record DoctorResult(string ScriptVersion, int SchemaVersion, bool ExecutorReady,
    bool Systemd, string GitVersion, Capabilities Capabilities, string ExecutionMode,
    bool ProductionReady, string OneScriptVersion, string GitsyncVersion);
public sealed record RunOperation(Guid OperationId, string Status, string Reason, string Stage,
    DateTimeOffset? StartedAt, DateTimeOffset? FinishedAt, string? ErrorCode, string? Message);
public sealed record RunStatusResult(Guid ProfileId, ProfileState State, RunOperation? Operation, DateTimeOffset? NextRunAt = null);
public sealed record LogEntry(long Sequence, DateTimeOffset Time, string Code, string Message, Guid? OperationId);
public sealed record RunLogResult(Guid ProfileId, LogEntry[] Entries, long NextCursor, bool HasMore, bool Truncated);
public sealed record RunStartResult(Guid ProfileId, Guid OperationId, string Status);
public sealed record HistoryParameters(Guid ProfileId, string Mode, long Version, string Directory, string? ExpectedSha = null, string? Proof = null);
public sealed record HistoryPlan(string Mode, string Directory, long FirstVersion, long BaselineVersion, string? BaselineSha, string Method);
public sealed record HistoryPlanResult(Guid ProfileId, string? Proof, HistoryPlan? Plan);
public sealed record GitAuthor(string? Name = null, string? Email = null);
public sealed record HistoryAuthorsParameters(Guid ProfileId, Dictionary<string, GitAuthor> Authors);
public sealed record SourceAccessParameters(Guid ProfileId, string Endpoint, string Username, string Password);
public sealed record SessionDatabaseParameters(Guid ProfileId, string Endpoint, string Address, string Username, string Password);
public sealed record SessionDatabaseSettings(Guid ProfileId, string Address, string Username);
public sealed record GitAccessParameters(Guid ProfileId, string Remote, string? Username, string? Token,
    string? CaPem, bool ClearCa, string? Fingerprint);
public sealed record GitKeyParameters(Guid ProfileId, string Remote);
public sealed record AccessCheckParameters(Guid ProfileId, string Kind);
public sealed record AccessStatus(Guid ProfileId, bool SourceSaved, bool GitSaved, string GitMode,
    bool CustomCa, string? PublicKey, string? Fingerprint);
public sealed record AccessProbe(Guid ProfileId, string Kind, string Code, long? LatestVersion, bool? BranchExists, string WriteAccess);
public sealed record SourceTrialParameters(Guid ProfileId, int Version);
public sealed record SourceTrialResult(Guid ProfileId, int Version, long Files, long Bytes);
public sealed record ControlError(string Code, string Message, bool Retryable);
public sealed record ControlReply<T>(Guid RequestId, T? Result, ControlError? Error) where T : class
{
    public bool IsSuccess => Error is null;
}

public static class ControlRequests
{
    public static ControlRequest<EmptyParameters> Doctor(Guid? requestId = null) => New("doctor", new EmptyParameters(), requestId);
    public static ControlRequest<EmptyParameters> ListProfiles(Guid? requestId = null) => New("profile-list", new EmptyParameters(), requestId);
    public static ControlRequest<CloneProfileParameters> CloneProfile(CloneProfileParameters value, Guid requestId) => New("profile-clone", value, requestId);
    public static ControlRequest<ProfileParameters> DeleteProfile(Guid id) => New("profile-delete", new ProfileParameters(id));
    public static ControlRequest<SaveProfileParameters> SaveProfile(SaveProfileParameters value, Guid? requestId = null) => New("profile-save", value, requestId);
    public static ControlRequest<ProfileParameters> StartRun(Guid profileId, Guid? requestId = null) => New("run-start", new ProfileParameters(profileId), requestId);
    public static ControlRequest<RunStatusParameters> RunStatus(Guid profileId, Guid? operationId = null) => New("run-status", new RunStatusParameters(profileId, operationId));
    public static ControlRequest<RunLogParameters> RunLog(Guid profileId, long cursor = 0, int limit = 50) => New("run-log", new RunLogParameters(profileId, cursor, limit));
    public static ControlRequest<SetScheduleParameters> SetSchedule(SetScheduleParameters value, Guid? requestId = null) => New("schedule-set", value, requestId);
    public static ControlRequest<ProfileParameters> ReadHistory(Guid profileId) => New("history-read", new ProfileParameters(profileId));
    public static ControlRequest<HistoryParameters> InspectHistory(HistoryParameters value) => New("history-inspect", value);
    public static ControlRequest<HistoryParameters> ConfirmHistory(HistoryParameters value, Guid? requestId = null) => New("history-confirm", value, requestId);
    public static ControlRequest<HistoryAuthorsParameters> SaveAuthors(HistoryAuthorsParameters value) => New("history-authors", value);
    public static ControlRequest<ProfileParameters> ReadAccess(Guid profileId) => New("access-status", new ProfileParameters(profileId));
    public static ControlRequest<SourceAccessParameters> SaveSourceAccess(SourceAccessParameters value) => New("access-source-save-sealed", value);
    public static ControlRequest<ProfileParameters> ReadSessionDatabase(Guid id) => New("access-database-read", new ProfileParameters(id));
    public static ControlRequest<SessionDatabaseParameters> SaveSessionDatabase(SessionDatabaseParameters value) => New("access-database-save-sealed", value);
    public static ControlRequest<GitAccessParameters> SaveGitAccess(GitAccessParameters value) => New("access-git-save-sealed", value);
    public static ControlRequest<GitKeyParameters> GenerateGitKey(GitKeyParameters value) => New("access-git-key-sealed", value);
    public static ControlRequest<AccessCheckParameters> CheckAccess(Guid profileId, string kind) => New("access-check", new AccessCheckParameters(profileId, kind));
    public static ControlRequest<SourceTrialParameters> TrialSource(Guid profileId, int version) => New("source-trial", new SourceTrialParameters(profileId, version));
    private static ControlRequest<T> New<T>(string operation, T value, Guid? id = null) => new(ProtocolCodec.SchemaVersion, id ?? Guid.NewGuid(), operation, value);
}

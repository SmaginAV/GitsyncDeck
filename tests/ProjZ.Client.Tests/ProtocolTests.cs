using System.Text;
using System.Text.Json;
using ProjZ.Client.Protocol;
using ProjZ.Client.ViewModels;

namespace ProjZ.Client.Tests;

[TestClass]
public sealed class ProtocolTests
{
    [TestMethod]
    public void ExistingExportUsesSavedProgressEvenWhenLastRunFailed()
    {
        var empty = new ProfileState(false, 0, 0, null, null, null, "needsSetup");
        Assert.IsNull(WorkspaceViewModel.HistoryContinuation(null));
        Assert.IsNull(WorkspaceViewModel.HistoryContinuation(empty));
        var published = empty with { TransferStarted = true, LastExportedVersion = 6, LastPublishedVersion = 6, Status = "error" };
        Assert.AreEqual("В Git подтверждена версия 6. При следующем запуске служба проверит, появилась ли версия 7.",
            WorkspaceViewModel.HistoryContinuation(published));
        var pending = published with { LastPublishedVersion = 3, Status = "awaitingPublication" };
        Assert.Contains("сначала отправит подготовленные коммиты по версию 6", WorkspaceViewModel.HistoryContinuation(pending)!);
    }

    [TestMethod]
    public void BotEmailRoundTripsAsPartOfTheProfileTarget()
    {
        using var examples = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "examples", "protocol-v2.json")));
        var sample = examples.RootElement.EnumerateArray().First(i => i.GetProperty("request").GetProperty("operation").GetString() == "profile-save");
        var request = sample.GetProperty("request");
        var id = request.GetProperty("requestId").GetGuid();
        var saved = Read<SaveProfileParameters>(request.GetProperty("parameters"));
        var target = saved.Target with { BotEmail = "export-bot@example.invalid" };
        using var encoded = JsonDocument.Parse(ProtocolCodec.Encode(ControlRequests.SaveProfile(saved with { Target = target }, id)));
        var jsonTarget = encoded.RootElement.GetProperty("parameters").GetProperty("target");
        Assert.AreEqual(target.BotEmail, jsonTarget.GetProperty("botEmail").GetString());
        var response = System.Text.Json.Nodes.JsonNode.Parse(sample.GetProperty("response").GetRawText())!;
        response["result"]!["profile"]!["target"] = System.Text.Json.Nodes.JsonNode.Parse(jsonTarget.GetRawText());
        Assert.AreEqual(target, ProtocolCodec.Decode<ProfileSnapshot>(Encoding.UTF8.GetBytes(response.ToJsonString()), id).Result!.Profile.Target);
    }

    [TestMethod]
    public void SharedExamplesRoundTripThroughTypedRequestsAndResponses()
    {
        using var document = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "examples", "protocol-v2.json")));
        foreach (var item in document.RootElement.EnumerateArray())
        {
            var request = item.GetProperty("request");
            var id = request.GetProperty("requestId").GetGuid();
            var operation = request.GetProperty("operation").GetString();
            var parameters = request.GetProperty("parameters");
            byte[] encoded = operation switch
            {
                "doctor" => ProtocolCodec.Encode(ControlRequests.Doctor(id)),
                "profile-list" => ProtocolCodec.Encode(ControlRequests.ListProfiles(id)),
                "profile-save" => ProtocolCodec.Encode(ControlRequests.SaveProfile(Read<SaveProfileParameters>(parameters), id)),
                "run-start" => ProtocolCodec.Encode(ControlRequests.StartRun(parameters.GetProperty("profileId").GetGuid(), id)),
                "run-status" => ProtocolCodec.Encode(new ControlRequest<RunStatusParameters>(2, id, operation, Read<RunStatusParameters>(parameters))),
                "run-log" => ProtocolCodec.Encode(new ControlRequest<RunLogParameters>(2, id, operation, Read<RunLogParameters>(parameters))),
                "schedule-set" => ProtocolCodec.Encode(ControlRequests.SetSchedule(Read<SetScheduleParameters>(parameters), id)),
                _ => throw new AssertFailedException("Unexpected operation")
            };
            using var actual = JsonDocument.Parse(encoded);
            Assert.IsTrue(JsonElement.DeepEquals(request, actual.RootElement), operation);
            AssertResponse(operation, id, Encoding.UTF8.GetBytes(item.GetProperty("response").GetRawText()));
        }
    }

    [TestMethod]
    public void RejectsIncompatibleVersionMismatchedRequestAndInvalidShape()
    {
        var id = Guid.NewGuid();
        var valid = $$"""{"schemaVersion":2,"requestId":"{{id}}","ok":true,"result":{"profiles":[]},"error":null}""";
        AssertRejects(valid.Replace("schemaVersion\":2", "schemaVersion\":1", StringComparison.Ordinal), id, "UNSUPPORTED_SCHEMA");
        AssertRejects(valid, Guid.NewGuid(), "REQUEST_ID_MISMATCH");
        AssertRejects(valid.Replace("\"profiles\":[]", "\"profiles\":null", StringComparison.Ordinal), id, "INVALID_RESPONSE");
        AssertRejects(valid.Replace("\"profiles\":[]", "\"profiles\":[null]", StringComparison.Ordinal), id, "INVALID_RESPONSE");
        AssertRejects(valid.Replace("\"profiles\":[]", "\"profiles\":[],\"profiles\":[]", StringComparison.Ordinal), id, "INVALID_RESPONSE");
        AssertRejects(valid.Replace("\"profiles\":[]", "\"profiles\":[],\"password\":\"hidden-secret\"", StringComparison.Ordinal), id, "INVALID_RESPONSE");
        AssertRejects(valid.Replace("\"error\":null", "\"error\":{}", StringComparison.Ordinal), id, "INVALID_RESPONSE");
        AssertRejects(valid.Replace("\"profiles\":[]", "", StringComparison.Ordinal), id, "INVALID_RESPONSE");
        AssertRejects("hidden-secret: invalid-json", id, "INVALID_RESPONSE");
        AssertRejects("[]", id, "INVALID_RESPONSE");
    }

    [TestMethod]
    public void LegacyFailedRepositoryProbeHasNoObservedVersion()
    {
        var id = Guid.NewGuid();
        var parameters = """{"profileId":"PROFILE","kind":"source","code":"SOURCE_AUTH","latestVersion":0,"branchExists":null,"writeAccess":"notVerified"}"""
            .Replace("PROFILE", Guid.NewGuid().ToString());
        AccessProbe Read(string result)
        {
            var response = $$"""{"schemaVersion":2,"requestId":"{{id}}","ok":true,"result":{{result}},"error":null}""";
            return ProtocolCodec.Decode<AccessProbe>(Encoding.UTF8.GetBytes(response), id).Result!;
        }
        var failure = Read(parameters);
        Assert.AreEqual("SOURCE_AUTH", failure.Code);
        Assert.IsNull(failure.LatestVersion);
        Assert.AreEqual(0L, Read(parameters.Replace("SOURCE_AUTH", "OK")).LatestVersion);
        Assert.ThrowsExactly<ProtocolException>(() => Read(parameters.Replace("Version\":0", "Version\":1")));
        Assert.ThrowsExactly<ProtocolException>(() => Read(parameters.Replace("Exists\":null", "Exists\":true")));
    }

    [TestMethod]
    public void PublishedVersionCannotExceedExportedVersion()
    {
        var id = Guid.NewGuid();
        var json = $$"""{"schemaVersion":2,"requestId":"{{id}}","ok":true,"result":{"profileId":"{{Guid.NewGuid()}}","state":{"transferStarted":true,"lastExportedVersion":3,"lastPublishedVersion":5,"lastExportedSha":null,"lastPublishedSha":null,"lastOperationId":null,"status":"needsSetup"},"operation":null},"error":null}""";
        var error = Assert.ThrowsExactly<ProtocolException>(() => ProtocolCodec.Decode<RunStatusResult>(Encoding.UTF8.GetBytes(json), id));
        Assert.AreEqual("INVALID_RESPONSE", error.Code);
    }

    [TestMethod]
    public void LimitsAreMeasuredInUtf8BytesAndRejectOversizedResponses()
    {
        var request = ControlRequests.SaveProfile(new(null, new string('Я', ProtocolCodec.MaxRequestBytes / 2), "main",
            new("tcp://ubuntu/main", "main", "8.3", "source"), new("https://gitlab/main.git", "export", "git"), "UTC"));
        var error = Assert.ThrowsExactly<ProtocolException>(() => ProtocolCodec.Encode(request));
        Assert.AreEqual("REQUEST_TOO_LARGE", error.Code);
        error = Assert.ThrowsExactly<ProtocolException>(() => ProtocolCodec.Decode<ProfileListResult>(new byte[ProtocolCodec.MaxResponseBytes + 1], Guid.NewGuid()));
        Assert.AreEqual("RESPONSE_TOO_LARGE", error.Code);
    }

    [TestMethod]
    public async Task TransportReceivesJsonBytesLimitAndCancellation()
    {
        var request = ControlRequests.ListProfiles();
        using var cancellation = new CancellationTokenSource();
        var transport = new CheckingTransport(request.RequestId, cancellation.Token);
        var result = await new ControlClient(transport).SendAsync<EmptyParameters, ProfileListResult>(request, cancellation.Token);
        Assert.IsTrue(result.IsSuccess);
        Assert.IsNotNull(result.Result);
        Assert.IsEmpty(result.Result.Profiles);
    }

    [TestMethod]
    public async Task BusyRetryReusesTheSameRequestId()
    {
        var request = ControlRequests.ListProfiles();
        var transport = new BusyOnceTransport(request.RequestId);
        var result = await new ControlClient(transport).SendAsync<EmptyParameters, ProfileListResult>(request);
        Assert.IsTrue(result.IsSuccess);
        Assert.AreEqual(2, transport.Attempts);
    }

    private sealed class BusyOnceTransport(Guid id) : IControlTransport
    {
        public int Attempts { get; private set; }
        public Task<ReadOnlyMemory<byte>> ExchangeAsync(ReadOnlyMemory<byte> request, int maxResponseBytes,
            CancellationToken cancellationToken, TimeSpan? timeout = null)
        {
            using var payload = JsonDocument.Parse(request);
            Assert.AreEqual(id, payload.RootElement.GetProperty("requestId").GetGuid());
            var json = ++Attempts == 1
                ? $$$"""{"schemaVersion":2,"requestId":"{{{id}}}","ok":false,"result":null,"error":{"code":"BUSY","message":"Busy","retryable":true}}"""
                : $$$"""{"schemaVersion":2,"requestId":"{{{id}}}","ok":true,"result":{"profiles":[]},"error":null}""";
            return Task.FromResult<ReadOnlyMemory<byte>>(Encoding.UTF8.GetBytes(json));
        }
    }

    [TestMethod]
    public void InitialShellReportsDisconnectedState()
    {
        var model = new ShellViewModel();
        Assert.AreEqual("Сервер не подключён", model.ConnectionStatus);
        Assert.AreEqual("Нет настроенных выгрузок", model.EmptyTitle);
    }

    [TestMethod]
    public void UbuntuResponsesUseTheSameTypedContract()
    {
        var path = Environment.GetEnvironmentVariable("PROJZ_CONTRACT_REPORT");
        if (string.IsNullOrEmpty(path)) Assert.Inconclusive("Set PROJZ_CONTRACT_REPORT to the JSON report from tests/server/check_control.py.");
        using var document = JsonDocument.Parse(File.ReadAllBytes(path));
        var operations = new HashSet<string>();
        foreach (var item in document.RootElement.EnumerateArray())
        {
            var operation = item.GetProperty("operation").GetString() ?? throw new AssertFailedException("Missing operation");
            operations.Add(operation);
            AssertResponse(operation, item.GetProperty("requestId").GetGuid(), Encoding.UTF8.GetBytes(item.GetProperty("response").GetRawText()));
        }
        Assert.HasCount(7, operations);
    }

    private static T Read<T>(JsonElement element) where T : class =>
        element.Deserialize<T>(new JsonSerializerOptions { PropertyNamingPolicy = JsonNamingPolicy.CamelCase })
        ?? throw new AssertFailedException("Missing example parameters");

    private static void AssertRejects(string text, Guid id, string code)
    {
        var error = Assert.ThrowsExactly<ProtocolException>(() => ProtocolCodec.Decode<ProfileListResult>(Encoding.UTF8.GetBytes(text), id));
        Assert.AreEqual(code, error.Code);
        Assert.IsFalse(error.ToString().Contains("hidden-secret", StringComparison.Ordinal));
    }

    private static void AssertResponse(string operation, Guid id, byte[] json)
    {
        var result = operation switch
        {
            "doctor" => ProtocolCodec.Decode<DoctorResult>(json, id).IsSuccess,
            "profile-list" => ProtocolCodec.Decode<ProfileListResult>(json, id).IsSuccess,
            "profile-save" or "schedule-set" => ProtocolCodec.Decode<ProfileSnapshot>(json, id).IsSuccess,
            "run-status" => ProtocolCodec.Decode<RunStatusResult>(json, id).IsSuccess,
            "run-log" => ProtocolCodec.Decode<RunLogResult>(json, id).IsSuccess,
            "run-start" => ProtocolCodec.Decode<RunStartResult>(json, id).Error?.Code == "EXECUTOR_NOT_READY",
            _ => throw new AssertFailedException("Unexpected operation")
        };
        Assert.IsTrue(result, operation);
    }

    private sealed class CheckingTransport(Guid id, CancellationToken expectedToken) : IControlTransport
    {
        public Task<ReadOnlyMemory<byte>> ExchangeAsync(ReadOnlyMemory<byte> request, int limit, CancellationToken cancellationToken, TimeSpan? timeout = null)
        {
            using var document = JsonDocument.Parse(request);
            Assert.AreEqual(id, document.RootElement.GetProperty("requestId").GetGuid());
            Assert.AreEqual(expectedToken, cancellationToken);
            Assert.AreEqual(ProtocolCodec.MaxResponseBytes, limit);
            ReadOnlyMemory<byte> result = Encoding.UTF8.GetBytes($$"""{"schemaVersion":2,"requestId":"{{id}}","ok":true,"result":{"profiles":[]},"error":null}""");
            return Task.FromResult(result);
        }
    }
}

using System.Text.Json;
using ProjZ.Client.Protocol;

namespace ProjZ.Client.Tests;

[TestClass]
public sealed class HistoryPlanTests
{
    [TestMethod]
    public void ExplicitStartUsesGitParentAndFirstSourceVersionIndependently()
    {
        var id = Guid.NewGuid();
        var parent = new string('a', 40);
        var plan = new HistoryPlan("append", "Конфигурация", 837, 0, parent, "selectedVersion");
        HistoryPlan Decode(HistoryPlan value)
        {
            var result = new HistoryPlanResult(id, new string('b', 64), value);
            var response = new { schemaVersion = 2, requestId = id, ok = true, result, error = (object?)null };
            var bytes = JsonSerializer.SerializeToUtf8Bytes(response, JsonSerializerOptions.Web);
            return ProtocolCodec.Decode<HistoryPlanResult>(bytes, id).Result!.Plan!;
        }

        Assert.AreEqual(plan, Decode(plan));
        Assert.AreEqual(1L, Decode(plan with { FirstVersion = 1 }).FirstVersion);
        Assert.ThrowsExactly<ProtocolException>(() => Decode(plan with { BaselineSha = null }));
        Assert.ThrowsExactly<ProtocolException>(() => Decode(plan with { FirstVersion = 0 }));
        Assert.ThrowsExactly<ProtocolException>(() => Decode(plan with { BaselineVersion = 836 }));
    }
}

using System.Security.Cryptography;

namespace ProjZ.Client.Protocol;

// The SSH implementation is added with connection management. No shell command is
// constructed from fields of a request: the transport sends these bytes to stdin.
public interface IControlTransport
{
    Task<ReadOnlyMemory<byte>> ExchangeAsync(ReadOnlyMemory<byte> request, int maxResponseBytes, CancellationToken cancellationToken, TimeSpan? timeout = null);
}

public sealed class ControlClient(IControlTransport transport)
{
    public async Task<ControlReply<TResult>> SendAsync<TParameters, TResult>(ControlRequest<TParameters> request,
        CancellationToken cancellationToken = default) where TResult : class
    {
        TimeSpan? timeout = request.Operation switch
        {
            "source-trial" => TimeSpan.FromMinutes(95),
            "history-inspect" or "history-confirm" => TimeSpan.FromMinutes(55),
            "access-check" when request.Parameters is AccessCheckParameters { Kind: "source" } => TimeSpan.FromMinutes(55),
            "access-check" or "profile-clone" => TimeSpan.FromMinutes(4),
            "access-git-save" or "access-git-save-sealed" => TimeSpan.FromSeconds(75),
            _ => null
        };
        var payload = ProtocolCodec.Encode(request);
        try
        {
            for (var attempt = 0; ; attempt++)
            {
                var response = await transport.ExchangeAsync(payload, ProtocolCodec.MaxResponseBytes, cancellationToken, timeout).ConfigureAwait(false);
                var reply = ProtocolCodec.Decode<TResult>(response, request.RequestId);
                if (attempt == 3 || reply.Error is not { Code: "BUSY", Retryable: true }) return reply;
                await Task.Delay(TimeSpan.FromMilliseconds(200 * (attempt + 1)), cancellationToken).ConfigureAwait(false);
            }
        }
        finally { CryptographicOperations.ZeroMemory(payload); }
    }
}

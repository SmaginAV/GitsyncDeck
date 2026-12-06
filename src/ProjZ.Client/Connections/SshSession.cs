using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using Renci.SshNet;
using Renci.SshNet.Common;
using ProjZ.Client.Protocol;

namespace ProjZ.Client.Connections;

public sealed class SshSession : IControlTransport, IDisposable
{
    private readonly ConnectionSettings _settings;
    private string? _secret;
    private readonly SshClient _ssh;
    private readonly SemaphoreSlim _gate = new(1, 1);
    private readonly object _resourceLock = new();
    private readonly List<PrivateKeyFile> _keys = [];
    private readonly List<IDisposable> _authResources = [];
    private string? _observedFingerprint;
    private bool _disposed;
    private SshSession(ConnectionSettings settings, string secret)
    {
        _settings = settings;
        _secret = secret;
        _ssh = new SshClient(CreateConnectionInfo());
        _ssh.HostKeyReceived += VerifyHostKey;
    }

    public static async Task<SshSession> ConnectAsync(ConnectionSettings settings, string secret, CancellationToken token = default)
    {
        settings.Validate();
        SshSession? session = null;
        try
        {
            session = new(settings, secret);
            await session._ssh.ConnectAsync(token).ConfigureAwait(false);
            return session;
        }
        catch (Exception error) when (error is SshException or IOException or System.Net.Sockets.SocketException or CryptographicException)
        {
            var observed = session?._observedFingerprint;
            session?.Dispose();
            if (observed is not null && !StringComparer.Ordinal.Equals(observed, settings.Fingerprint))
                throw new HostKeyException(observed, settings.Fingerprint is not null);
            if (error is SshAuthenticationException)
                throw new RemoteException("SSH_AUTH", "Ubuntu отклонила вход. Проверьте пользователя и пароль или выбранный SSH-ключ.");
            throw new RemoteException("CONNECTION_FAILED", "Не удалось подключиться к Ubuntu. Проверьте сеть и учётные данные.");
        }
        catch { session?.Dispose(); throw; }
    }

    internal async Task ReconnectAsync(CancellationToken token)
    {
        await _gate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            _ssh.Disconnect();
            await _ssh.ConnectAsync(token).ConfigureAwait(false);
        }
        catch (Exception error) when (error is SshException or IOException or System.Net.Sockets.SocketException)
        {
            throw new RemoteException("NO_CONNECTION", "Установка завершена. Подключитесь заново, чтобы получить состояние Ubuntu.");
        }
        finally { _gate.Release(); }
    }

    private ConnectionInfo CreateConnectionInfo()
    {
        lock (_resourceLock)
        {
        ObjectDisposedException.ThrowIf(_disposed, this);
        AuthenticationMethod method;
        if (_settings.UseKey)
        {
            var key = string.IsNullOrEmpty(_secret) ? new PrivateKeyFile(_settings.KeyPath) : new PrivateKeyFile(_settings.KeyPath, _secret);
            _keys.Add(key);
            method = new PrivateKeyAuthenticationMethod(_settings.User, key);
        }
        else method = new PasswordAuthenticationMethod(_settings.User, _secret ?? "");
        if (method is IDisposable resource) _authResources.Add(resource);
        return new ConnectionInfo(_settings.Host, _settings.Port, _settings.User, method)
        { Timeout = TimeSpan.FromSeconds(15), ChannelCloseTimeout = TimeSpan.FromSeconds(3) };
        }
    }
    private void VerifyHostKey(object? sender, HostKeyEventArgs e)
    {
        _observedFingerprint = "SHA256:" + Convert.ToBase64String(SHA256.HashData(e.HostKey)).TrimEnd('=');
        e.CanTrust = StringComparer.Ordinal.Equals(_settings.Fingerprint, _observedFingerprint);
    }

    public async Task<ReadOnlyMemory<byte>> ExchangeAsync(ReadOnlyMemory<byte> request, int maxResponseBytes, CancellationToken cancellationToken, TimeSpan? timeout = null)
    {
        var result = await ExecuteAsync("sudo -n /usr/local/libexec/projz-sync-admin control", request,
            maxResponseBytes, timeout ?? TimeSpan.FromSeconds(40), cancellationToken).ConfigureAwait(false);
        if (result.ExitCode != 0) throw new RemoteException("CONTROL_UNAVAILABLE", "Исполнитель недоступен. Нажмите «Подготовить сервер» или проверьте права управления.");
        return result.Output;
    }

    internal async Task<string?> DetectLatestPlatformVersionAsync(CancellationToken token)
    {
        using var resource = typeof(SshSession).Assembly.GetManifestResourceStream("ProjZ.PlatformVersion.sh")
            ?? throw new InvalidOperationException("The package has no platform detection script.");
        using var reader = new StreamReader(resource);
        var script = (await reader.ReadToEndAsync(token)).ReplaceLineEndings("\n");
        var result = await ExecuteAsync("/bin/bash -s", Encoding.UTF8.GetBytes(script + "\nplatform_latest_version\n"),
            1024, TimeSpan.FromSeconds(8), token).ConfigureAwait(false);
        var version = Encoding.UTF8.GetString(result.Output).Trim();
        return result.ExitCode == 0 && Regex.IsMatch(version, @"\A8\.3\.[0-9]{1,4}\.[0-9]{1,6}\z") ? version : null;
    }

    internal async Task<string?> DetectUbuntuTimeZoneAsync(CancellationToken token)
    {
        const string command = """
            path=$(/usr/bin/readlink -f /etc/localtime)
            case "$path" in
                /usr/share/zoneinfo/*) [ -f "$path" ] && printf '%s\n' "${path#/usr/share/zoneinfo/}" ;;
            esac
            """;
        var result = await ExecuteAsync(command.ReplaceLineEndings("\n"), ReadOnlyMemory<byte>.Empty,
            1024, TimeSpan.FromSeconds(8), token).ConfigureAwait(false);
        var zone = Encoding.UTF8.GetString(result.Output).Trim();
        return result.ExitCode == 0 && Regex.IsMatch(zone, @"\A[A-Za-z0-9_+-]+(?:/[A-Za-z0-9_+-]+)*\z") ? zone : null;
    }

    // Command text is application-owned. JSON, passwords and profile values use stdin.
    internal async Task<CommandResult> ExecuteAsync(string commandText, ReadOnlyMemory<byte> input, int maxBytes,
        TimeSpan timeout, CancellationToken token)
    {
        await _gate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            using var command = _ssh.CreateCommand(commandText);
            command.CommandTimeout = timeout;
            var execution = command.ExecuteAsync(token);
            var output = ReadBoundedAsync(command.OutputStream, maxBytes, token);
            var errors = ReadBoundedAsync(command.ExtendedOutputStream, 65_536, token);
            try
            {
                if (!input.IsEmpty)
                {
                    try
                    {
                        using var stdin = command.CreateInputStream();
                        await stdin.WriteAsync(input, token).ConfigureAwait(false);
                    }
                    catch (InvalidOperationException)
                    {
                        // A remote refusal can close the channel before SSH.NET opens stdin.
                        await execution.ConfigureAwait(false);
                        if (command.ExitStatus is null or 0) throw ConnectionLost();
                    }
                }
                var tasks = new List<Task> { execution, output, errors };
                while (tasks.Count > 0)
                {
                    var completed = await Task.WhenAny(tasks).ConfigureAwait(false);
                    await completed.ConfigureAwait(false);
                    tasks.Remove(completed);
                }
            }
            catch
            {
                command.Dispose();
                try { await Task.WhenAll(execution, output, errors).ConfigureAwait(false); } catch { /* Drain siblings, retain the first failure. */ }
                throw;
            }
            return new(command.ExitStatus ?? -1, await output.ConfigureAwait(false));
        }
        catch (Exception error) when (error is SshException or IOException or System.Net.Sockets.SocketException)
        { throw ConnectionLost(); }
        finally { _gate.Release(); }
    }

    private static RemoteException ConnectionLost() =>
        new("NO_CONNECTION", "Связь с Ubuntu потеряна. Принятая операция продолжает выполняться на сервере.");
    private static async Task<byte[]> ReadBoundedAsync(Stream stream, int maximum, CancellationToken token)
    {
        using var output = new MemoryStream();
        var buffer = new byte[8192];
        int count;
        while ((count = await stream.ReadAsync(buffer, token).ConfigureAwait(false)) != 0)
        {
            if (output.Length + count > maximum) throw new RemoteException("RESPONSE_TOO_LARGE", "Ответ сервера превышает допустимый размер.");
            output.Write(buffer, 0, count);
        }
        return output.ToArray();
    }

    internal async Task UploadAsync(string remoteDirectory, IReadOnlyDictionary<string, string> files,
        IReadOnlyDictionary<string, byte[]> generated, IProgress<string>? progress, CancellationToken token)
    {
        await _gate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            // ConnectionInfo is not thread safe: SFTP gets separate auth objects.
            using var sftp = new SftpClient(CreateConnectionInfo());
            sftp.HostKeyReceived += VerifyHostKey;
            await sftp.ConnectAsync(token).ConfigureAwait(false);
            sftp.CreateDirectory(remoteDirectory);
            sftp.ChangePermissions(remoteDirectory, 700); // SSH.NET expects octal digits.
            var directories = new HashSet<string> { remoteDirectory };
            void EnsureParent(string name)
            {
                var parts = name.Split('/');
                var current = remoteDirectory;
                foreach (var part in parts.SkipLast(1))
                {
                    current += "/" + part;
                    if (directories.Add(current)) { sftp.CreateDirectory(current); sftp.ChangePermissions(current, 700); }
                }
            }
            foreach (var (name, path) in files)
            {
                token.ThrowIfCancellationRequested();
                EnsureParent(name);
                progress?.Report("Передача компонентов сервера…");
                using var source = File.OpenRead(path);
                await Task.Run(() => sftp.UploadFile(source, remoteDirectory + "/" + name, true), token).ConfigureAwait(false);
            }
            foreach (var (name, bytes) in generated)
            {
                EnsureParent(name);
                using var source = new MemoryStream(bytes);
                await Task.Run(() => sftp.UploadFile(source, remoteDirectory + "/" + name, true), token).ConfigureAwait(false);
            }
        }
        catch (SshException) { throw new RemoteException("UPLOAD_FAILED", "Не удалось передать пакет. Проверьте SSH и свободное место на Ubuntu."); }
        finally { _gate.Release(); }
    }

    internal async Task RemoveStagingAsync(string remoteDirectory, IEnumerable<string> names)
    {
        await _gate.WaitAsync().ConfigureAwait(false);
        try
        {
            if (_disposed || !_ssh.IsConnected) return;
            using var sftp = new SftpClient(CreateConnectionInfo());
            sftp.HostKeyReceived += VerifyHostKey;
            await sftp.ConnectAsync(CancellationToken.None).ConfigureAwait(false);
            var directories = new HashSet<string>(StringComparer.Ordinal);
            foreach (var name in names)
            {
                var path = remoteDirectory + "/" + name;
                if (sftp.Exists(path)) sftp.DeleteFile(path);
                var parts = name.Split('/');
                var current = remoteDirectory;
                foreach (var part in parts.SkipLast(1)) { current += "/" + part; directories.Add(current); }
            }
            foreach (var directory in directories.OrderByDescending(p => p.Length)) if (sftp.Exists(directory)) sftp.DeleteDirectory(directory);
            if (sftp.Exists(remoteDirectory)) sftp.DeleteDirectory(remoteDirectory);
        }
        catch (Exception error) when (error is SshException or IOException or System.Net.Sockets.SocketException) { /* Accepted installation is not undone by cleanup failure. */ }
        finally { _gate.Release(); }
    }

    public void Dispose()
    {
        lock (_resourceLock)
        {
            if (_disposed) return;
            _disposed = true;
        }
        // Closing SSH never stops systemd services. Release all credential owners.
        _ssh.Dispose();
        foreach (var resource in _authResources) resource.Dispose();
        foreach (var key in _keys) key.Dispose();
        _authResources.Clear(); _keys.Clear(); _secret = null;
    }
    internal sealed record CommandResult(int ExitCode, byte[] Output);
}

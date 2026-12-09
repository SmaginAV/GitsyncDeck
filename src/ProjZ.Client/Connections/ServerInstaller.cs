using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace ProjZ.Client.Connections;

public sealed record InstallResult(bool Ok, string Code, string? ScriptVersion = null, int? SchemaVersion = null,
    string? ExecutionMode = null, bool? ProductionReady = null, string? PlatformVersion = null,
    string? Component = null, string? Dependency = null);
public sealed record DeploymentStatus(string? Previous, bool Paused);
public sealed record RollbackResult(string Release, bool Paused);

public sealed class ServerInstaller(SshSession session)
{
    private static readonly string[] ServerFiles = ["install.sh", "projz-admin.sh", "projz-control.sh", "projz-worker.sh", "projz-recover.sh",
        "lib/store.sh", "lib/jobs.sh", "lib/validate.jq", "systemd/projz-sync@.service.in", "systemd/projz-sync@.timer.in", "systemd/projz-sync-worker@.service",
        "systemd/projz-sync-recover.service", "systemd/projz-sync-recover.timer", "gitsync-history.os",
        "lib/history.sh", "lib/history-control.sh", "lib/history-git.sh", "lib/history-source.sh",
        "lib/git-credential.sh", "lib/git-ssh.sh", "lib/secrets.sh", "lib/access.sh", "lib/profile-actions.sh", "lib/install-platform.sh",
        "lib/credential-vault.py", "systemd/projz-sync-vault.socket", "systemd/projz-sync-vault@.service",
        "lib/install-offline.sh", "offline-ubuntu-24.04-amd64.tsv", "offline-xvfb-ubuntu-24.04-amd64.tsv", "lib/deployment.sh",
        "lib/platform-version.sh", "lib/source-native-trial.sh", "lib/history-report.py", "lib/history-bot.py", "lib/history-cache.py", "lib/dispatch.py", "hooks/pre-push"];
    private static readonly Dictionary<string, string> ToolHashes = new(StringComparer.Ordinal)
    {
        ["OneScript-2.2.0-linux-x64.zip"] = "3b3b0a96e141d6758b74cbf492d5e5c11823bfd92318caff1aaa19bd500f1df7",
        ["gitsync-3.8.0.ospx"] = "b8356935437ba68f16de43dd1f5fbf4c15bfe6f5b496defc8755196cdefbbb33"
    };

    public async Task<DeploymentStatus?> ReadDeploymentAsync(CancellationToken token)
    {
        var result = await session.ExecuteAsync("sudo -n /usr/local/libexec/projz-sync-admin deployment-status",
            ReadOnlyMemory<byte>.Empty, 4096, TimeSpan.FromSeconds(20), token).ConfigureAwait(false);
        if (result.ExitCode != 0) return null;
        return ReadAdminReply<DeploymentStatus>(result.Output);
    }

    public async Task<RollbackResult> RollbackAsync(CancellationToken token)
    {
        var result = await session.ExecuteAsync("sudo -n /usr/local/libexec/projz-sync-admin rollback",
            ReadOnlyMemory<byte>.Empty, 4096, TimeSpan.FromMinutes(3), token).ConfigureAwait(false);
        if (result.ExitCode != 0)
            throw result.ExitCode switch
            {
                4 => new RemoteException("ROLLBACK_UNAVAILABLE", "На Ubuntu нет предыдущего выпуска для отката."),
                6 => new RemoteException("BUSY", "Дождитесь завершения активной выгрузки и повторите откат."),
                _ => new RemoteException("ROLLBACK_FAILED", "Не удалось завершить откат. Проверьте состояние и повторите подготовку сервера.")
            };
        return ReadAdminReply<RollbackResult>(result.Output);
    }

    private static T ReadAdminReply<T>(byte[] bytes) where T : class
    {
        try
        {
            return JsonSerializer.Deserialize<T>(bytes, new JsonSerializerOptions
            {
                PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
                RespectRequiredConstructorParameters = true,
                RespectNullableAnnotations = true,
                UnmappedMemberHandling = System.Text.Json.Serialization.JsonUnmappedMemberHandling.Disallow
            }) ?? throw new JsonException();
        }
        catch (JsonException)
        {
            throw new RemoteException("INVALID_RESPONSE", "Ubuntu вернула несовместимый ответ управления службой.");
        }
    }

    public async Task<InstallResult> PrepareAsync(ConnectionSettings settings, string adminPassword,
        string serverDirectory, IProgress<string>? progress = null, CancellationToken token = default,
        IReadOnlyList<string>? platformPackages = null, string? offlineDirectory = null, bool installVirtualDisplay = false)
    {
        settings.Validate();
        var sourceFiles = new Dictionary<string, string>(StringComparer.Ordinal);
        var generated = new Dictionary<string, byte[]>(StringComparer.Ordinal);
        var checksumLines = new StringBuilder();
        foreach (var relative in ServerFiles)
        {
            var path = Path.Combine(serverDirectory, relative);
            if (!File.Exists(path)) throw new RemoteException("PACKAGE_INCOMPLETE", "Пакет приложения неполон. Скопируйте всю папку сборки.");
            var bytes = Encoding.UTF8.GetBytes((await File.ReadAllTextAsync(path, token).ConfigureAwait(false)).Replace("\r\n", "\n", StringComparison.Ordinal));
            generated.Add(relative, bytes);
            checksumLines.Append(Convert.ToHexStringLower(SHA256.HashData(bytes))).Append("  ").Append(relative).Append('\n');
        }
        foreach (var (file, hash) in ToolHashes)
        {
            var path = Path.Combine(settings.ToolsDirectory, file);
            if (!File.Exists(path)) throw new RemoteException("TOOLS_REQUIRED", "Выберите папку пакета OneScript/gitsync. Компоненты передаются с Windows.");
            using var stream = File.OpenRead(path);
            var actual = Convert.ToHexStringLower(await SHA256.HashDataAsync(stream, token).ConfigureAwait(false));
            if (!StringComparer.Ordinal.Equals(actual, hash)) throw new RemoteException("TOOL_HASH_MISMATCH", "Контрольная сумма пакета зависимостей не совпала.");
            sourceFiles.Add("tools/" + file, path);
            checksumLines.Append(hash).Append("  tools/").Append(file).Append('\n');
        }
        if (!string.IsNullOrWhiteSpace(offlineDirectory))
        {
            await AddOfflinePackagesAsync(offlineDirectory, "manifest.tsv", "offline", generated["offline-ubuntu-24.04-amd64.tsv"],
                sourceFiles, checksumLines, token).ConfigureAwait(false);
            if (installVirtualDisplay)
                await AddOfflinePackagesAsync(offlineDirectory, "xvfb.tsv", "offline-xvfb", generated["offline-xvfb-ubuntu-24.04-amd64.tsv"],
                    sourceFiles, checksumLines, token).ConfigureAwait(false);
        }
        if (platformPackages is { Count: > 0 })
        {
            if (platformPackages.Count is < 3 or > 6)
                throw new RemoteException("PLATFORM_INCOMPLETE", InstallMessage("PLATFORM_INCOMPLETE"));
            for (var i = 0; i < platformPackages.Count; i++)
            {
                var path = platformPackages[i];
                if (!Path.GetExtension(path).Equals(".deb", StringComparison.OrdinalIgnoreCase))
                    throw new RemoteException("PLATFORM_PACKAGE_INVALID", InstallMessage("PLATFORM_PACKAGE_INVALID"));
                await using var stream = File.OpenRead(path);
                var hash = Convert.ToHexStringLower(await SHA256.HashDataAsync(stream, token).ConfigureAwait(false));
                var relative = $"platform/package-{i}.deb";
                sourceFiles.Add(relative, path);
                checksumLines.Append(hash).Append("  ").Append(relative).Append('\n');
            }
        }
        generated.Add("SHA256SUMS", Encoding.ASCII.GetBytes(checksumLines.ToString()));
        var remote = "/tmp/projz-install-" + Guid.NewGuid().ToString("N");
        // The path is generated locally; username is restricted to the Linux identifier grammar.
        var command = (settings.User == "root" ? "/bin/bash " : "sudo -S -p '' /bin/bash ") + remote + "/install.sh " + settings.User;
        if (installVirtualDisplay) command += " --with-virtual-display";
        var secretBytes = settings.User == "root" ? [] : Encoding.UTF8.GetBytes(adminPassword + "\n");
        try
        {
            await session.UploadAsync(remote, sourceFiles, generated, progress, token).ConfigureAwait(false);
            progress?.Report("Установка компонентов и служб на Ubuntu…");
            var result = await session.ExecuteAsync(command, secretBytes, 16_384, TimeSpan.FromMinutes(20), token).ConfigureAwait(false);
            InstallResult? reply;
            try { reply = JsonSerializer.Deserialize<InstallResult>(result.Output, new JsonSerializerOptions { PropertyNamingPolicy = JsonNamingPolicy.CamelCase }); }
            catch (JsonException) { throw new RemoteException("INSTALL_FAILED", "Установка не завершена. Проверьте административный пароль и права sudo, затем повторите."); }
            if (reply is null) throw new RemoteException("INSTALL_FAILED", "Не получен результат установки.");
            if (!reply.Ok || result.ExitCode != 0)
            {
                var message = InstallMessage(reply.Code);
                if (reply.Component == "xvfb")
                    message = "Установка Xvfb. " + message;
                if (reply.Code == "OFFLINE_INCOMPLETE" && reply.Dependency is { Length: > 0 and <= 220 } dependency &&
                    dependency.All(character => char.IsAsciiLetterOrDigit(character) || ":.+~_(),=<>| -".Contains(character)))
                    message += " Зависимость APT: " + dependency;
                throw new RemoteException(reply.Code, message);
            }
            return reply;
        }
        finally
        {
            CryptographicOperations.ZeroMemory(secretBytes);
            await session.RemoveStagingAsync(remote, sourceFiles.Keys.Concat(generated.Keys)).ConfigureAwait(false);
        }
    }

    private static async Task AddOfflinePackagesAsync(string directory, string manifestName, string remoteFolder, byte[] trustedManifest,
        Dictionary<string, string> sourceFiles, StringBuilder checksumLines, CancellationToken token)
    {
        var path = Path.Combine(directory, manifestName);
        if (!File.Exists(path) || new FileInfo(path).Length > 16_384)
            throw new RemoteException("OFFLINE_INVALID", InstallMessage("OFFLINE_INVALID"));
        var selected = (await File.ReadAllTextAsync(path, token).ConfigureAwait(false)).Replace("\r\n", "\n", StringComparison.Ordinal);
        var trusted = Encoding.UTF8.GetString(trustedManifest);
        var records = trusted.Split('\n', StringSplitOptions.RemoveEmptyEntries);
        if (!StringComparer.Ordinal.Equals(selected, trusted) || records.Length < 2 ||
            records[0] != "projz-offline-v1\tubuntu\t24.04\tamd64")
            throw new RemoteException("OFFLINE_INVALID", InstallMessage("OFFLINE_INVALID"));
        foreach (var record in records.Skip(1))
        {
            var fields = record.Split('\t');
            if (fields.Length != 5 || fields[3] != fields[0] + ".deb" || fields[3] != Path.GetFileName(fields[3]))
                throw new RemoteException("OFFLINE_INVALID", InstallMessage("OFFLINE_INVALID"));
            var package = Path.Combine(directory, fields[3]);
            if (!File.Exists(package)) throw new RemoteException("OFFLINE_INCOMPLETE", $"В выбранном комплекте отсутствует {fields[3]}.");
            await using var stream = File.OpenRead(package);
            var hash = Convert.ToHexStringLower(await SHA256.HashDataAsync(stream, token).ConfigureAwait(false));
            if (!StringComparer.Ordinal.Equals(hash, fields[4]))
                throw new RemoteException("PACKAGE_HASH_MISMATCH", InstallMessage("PACKAGE_HASH_MISMATCH"));
            var relative = remoteFolder + "/" + fields[3];
            sourceFiles.Add(relative, package);
            checksumLines.Append(hash).Append("  ").Append(relative).Append('\n');
        }
    }
    private static string InstallMessage(string code) => code switch
    {
        "CREDENTIAL_TOOL_REQUIRED" => "На Ubuntu требуется рабочая служба шифрования systemd-creds с поддержкой ключа сервера.",
        "CREDENTIAL_KEY_MISSING" => "Не найден ключ защищённого хранилища сервера или нарушены его права. Восстановите ключ из резервной копии Ubuntu.",
        "CREDENTIAL_MIGRATION_FAILED" => "Перенос сохранённых доступов прерван. После освобождения профиля повторите «Подготовить сервер». При повторной ошибке проверьте доступность ключа и права файлов профиля.",
        "BUSY" => "Дождитесь окончания активного запуска и повторите подготовку.",
        "SYSTEM_PACKAGES_REQUIRED" => "Ubuntu не смогла установить системные пакеты. Проверьте доступ к разрешённому репозиторию пакетов.",
        "OFFLINE_INVALID" => "Выберите папку офлайн-комплекта этой сборки с исходным manifest.tsv.",
        "OFFLINE_INCOMPLETE" => "Комплект неполон или на Ubuntu отсутствуют базовые зависимости. Проверьте состав пакета и версию образа Ubuntu.",
        "OFFLINE_OS" => "Этот офлайн-комплект предназначен для Ubuntu 24.04 amd64.",
        "UNSUPPORTED_OS" => "Нужна Ubuntu x64 с systemd. Эта серверная платформа не поддерживается пакетом.",
        "TOOL_HASH_MISMATCH" or "PACKAGE_HASH_MISMATCH" => "Пакет повреждён. Выберите исходный пакет зависимостей.",
        "TOOL_ADAPTER_INVALID" => "gitsync не смог загрузить адаптер истории. Проверьте версию пакета.",
        "PLATFORM_INCOMPLETE" => "Выберите три пакета одной версии: common, server и client. Можно добавить соответствующие пакеты языков.",
        "PLATFORM_PACKAGE_INVALID" => "Выберите исходные пакеты .deb платформы 1С для Ubuntu.",
        "PLATFORM_VERSION_MISMATCH" => "Пакеты платформы 1С должны быть одной версии.",
        "PLATFORM_ARCH" => "Выберите дистрибутив Ubuntu/Debian для amd64.",
        "PLATFORM_INSTALLED_VERSION" => "На Ubuntu уже установлена другая версия одноимённого пакета 1С. Используйте пакет для параллельной установки либо подготовьте сервер с администратором.",
        "PLATFORM_DEPENDENCIES" => "Ubuntu не установила платформу из локальных пакетов. Проверьте доступность системных зависимостей.",
        "PLATFORM_DESIGNER_MISSING" => "После установки не найден исполняемый файл Конфигуратора для выбранной версии.",
        _ => "Установка не завершена. Проверьте административные права и пакет, затем повторите подготовку."
    };
}

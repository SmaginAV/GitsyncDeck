using System.Text.Json;
using System.Text.RegularExpressions;

namespace ProjZ.Client.Connections;

// Intentionally no password, passphrase, server secret or private-key content.
public sealed record ConnectionSettings(string Host, int Port, string User, bool UseKey,
    string KeyPath, string? Fingerprint, string ToolsDirectory, Guid? LastProfileId = null)
{
    public void Validate()
    {
        if (string.IsNullOrWhiteSpace(Host) || Host.Any(char.IsWhiteSpace) || Port is < 1 or > 65535 ||
            (Fingerprint is not null && !Regex.IsMatch(Fingerprint, "^SHA256:[A-Za-z0-9+/]{43}$")))
            throw new RemoteException("INVALID_CONNECTION", "Проверьте адрес, порт и имя пользователя Ubuntu.");
        if (!Regex.IsMatch(User, @"\A[A-Za-z_][A-Za-z0-9_.-]{0,31}\z"))
            throw new RemoteException("INVALID_CONNECTION", "Проверьте имя пользователя Ubuntu. Допустимы 1–32 символа: латинские буквы, цифры, точка, дефис и подчёркивание. Первый символ — буква или подчёркивание.");
        if (UseKey && !File.Exists(KeyPath)) throw new RemoteException("KEY_NOT_FOUND", "Выберите существующий SSH-ключ.");
    }
}

public sealed class ConnectionSettingsStore(string directory)
{
    private readonly string _path = Path.Combine(directory, "connection.json");
    public ConnectionSettings? Load()
    {
        if (!File.Exists(_path)) return null;
        return JsonSerializer.Deserialize<ConnectionSettings>(File.ReadAllBytes(_path));
    }
    public void Save(ConnectionSettings value)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(_path) ?? throw new InvalidOperationException());
        var temporary = _path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        File.WriteAllBytes(temporary, JsonSerializer.SerializeToUtf8Bytes(value));
        File.Move(temporary, _path, overwrite: true);
    }
}

public class RemoteException(string code, string message) : Exception(message)
{
    public string Code { get; } = code;
    public bool IsConnectivityFailure => Code is "NO_CONNECTION" or "CONNECTION_FAILED";
}
public sealed class HostKeyException(string fingerprint, bool changed)
    : RemoteException(changed ? "HOST_KEY_CHANGED" : "HOST_KEY_UNKNOWN",
        changed ? "Ключ Ubuntu изменился. Сверьте его с администратором." : "Сверьте отпечаток ключа Ubuntu перед подключением.")
{
    public string Fingerprint { get; } = fingerprint;
    public bool Changed { get; } = changed;
}

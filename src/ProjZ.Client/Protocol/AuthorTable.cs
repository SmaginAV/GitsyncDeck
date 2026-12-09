using System.Text.Json;
using System.Text.Json.Serialization;
using ProjZ.Client.Connections;

namespace ProjZ.Client.Protocol;

internal static class AuthorTable
{
    private static readonly JsonSerializerOptions Options = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
        AllowDuplicateProperties = false,
        RespectRequiredConstructorParameters = true,
        RespectNullableAnnotations = true,
        MaxDepth = 8
    };

    internal static async Task<Dictionary<string, GitAuthor>> ReadAsync(string path, CancellationToken token)
    {
        path = path.Trim().Trim('"');
        if (!string.Equals(Path.GetExtension(path), ".json", StringComparison.OrdinalIgnoreCase))
            throw new RemoteException("AUTHORS_FILE", "Перетащите файл JSON с авторами или вставьте полный путь к нему.");
        await using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 4096, useAsync: true);
        if (stream.Length > 60_000) throw new RemoteException("AUTHORS_FILE", "JSON с авторами должен занимать не более 60 КБ.");
        var data = new byte[(int)stream.Length];
        await stream.ReadExactlyAsync(data, token);
        return Parse(data);
    }

    private static Dictionary<string, GitAuthor> Parse(ReadOnlySpan<byte> input)
    {
        if (input.StartsWith((ReadOnlySpan<byte>)[0xef, 0xbb, 0xbf])) input = input[3..];
        Dictionary<string, GitAuthor>? authors;
        try { authors = JsonSerializer.Deserialize<Dictionary<string, GitAuthor>>(input, Options); }
        catch (JsonException error)
        {
            throw new RemoteException("AUTHORS_FILE", $"Проверьте формат по authors-template.json. Строка JSON {error.LineNumber.GetValueOrDefault() + 1}.");
        }
        if (authors is null || authors.Count > 500 || authors.Any(entry => string.IsNullOrWhiteSpace(entry.Key) || entry.Value is null ||
                (string.IsNullOrWhiteSpace(entry.Value.Email) && string.IsNullOrWhiteSpace(entry.Value.Name))))
            throw new RemoteException("AUTHORS_FILE", "Укажите до 500 авторов. Для каждого задайте имя из истории 1С и email или подпись для коммита.");
        return authors.ToDictionary(entry => entry.Key, entry => new GitAuthor(
            string.IsNullOrWhiteSpace(entry.Value.Name) ? null : entry.Value.Name.Trim(),
            string.IsNullOrWhiteSpace(entry.Value.Email) ? null : entry.Value.Email.Trim()));
    }
}

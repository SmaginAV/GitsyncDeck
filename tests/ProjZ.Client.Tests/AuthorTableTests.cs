using System.Text;
using ProjZ.Client.Connections;
using ProjZ.Client.Protocol;

namespace ProjZ.Client.Tests;

[TestClass]
public sealed class AuthorTableTests
{
    [TestMethod]
    public async Task ReadsUtf8WithBomAndRejectsInvalidJsonWithoutExposingItsContent()
    {
        var path = Path.Combine(Path.GetTempPath(), $"{Guid.NewGuid():N}.json");
        try
        {
            await File.WriteAllTextAsync(path, """{"Петров П.П.": {"email":"petrov@example.com"}}""", new UTF8Encoding(true));
            var authors = await AuthorTable.ReadAsync($"\"{path}\"", CancellationToken.None);
            Assert.AreEqual(new GitAuthor(Email: "petrov@example.com"), authors["Петров П.П."]);

            await File.WriteAllTextAsync(path, """{"login": {"name":"Имя сотрудника","email":"  "}}""");
            authors = await AuthorTable.ReadAsync(path, CancellationToken.None);
            Assert.AreEqual(new GitAuthor(Name: "Имя сотрудника"), authors["login"]);

            await File.WriteAllTextAsync(path, """{"Петров П.П.": {"unexpected":"TEST_PRIVATE_AUTHOR_DATA"}}""");
            var failure = await Assert.ThrowsExactlyAsync<RemoteException>(() => AuthorTable.ReadAsync(path, CancellationToken.None));
            Assert.AreEqual("AUTHORS_FILE", failure.Code);
            Assert.DoesNotContain("TEST_PRIVATE_AUTHOR_DATA", failure.Message);
        }
        finally { File.Delete(path); }
    }
}

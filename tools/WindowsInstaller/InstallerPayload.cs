using System;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;

namespace ProjZ.Setup
{
    internal static class InstallerPayload
    {
        private const string ClientFile = "ProjZ.Client.exe";
        private const string TemplateFile = "authors-template.json";
        private const string ShortcutFile = "ProjZ.Client.exe — ярлык.lnk";

        internal static string ProductFolder { get { return InstallerBuild.ProductFolder; } }

        internal static void Install(string destination, Action<int> progress)
        {
            if (string.IsNullOrWhiteSpace(destination))
                throw new ArgumentException("Выберите папку для установки.");

            string root = Path.GetFullPath(destination);
            string program = Path.Combine(root, ProductFolder);
            string shortcut = Path.Combine(root, ShortcutFile);
            string template = Path.Combine(root, TemplateFile);
            if (Directory.Exists(program) || File.Exists(program) ||
                Directory.Exists(shortcut) || File.Exists(shortcut))
                throw new IOException("В выбранной папке уже есть клиент или одноимённый ярлык. Выберите другую папку.");
            if (Directory.Exists(template))
                throw new IOException("Имя " + TemplateFile + " уже занято папкой. Выберите другой каталог установки.");

            Directory.CreateDirectory(root);
            string stage = Path.Combine(root, ".projz-install-" + Guid.NewGuid().ToString("N"));
            string stagedProgram = Path.Combine(stage, ProductFolder);
            string stagedShortcut = Path.Combine(stage, ShortcutFile);
            string stagedTemplate = Path.Combine(stage, TemplateFile);
            Directory.CreateDirectory(stage);
            try
            {
                Directory.CreateDirectory(stagedProgram);
                ExtractClient(stagedProgram, progress);
                if (!File.Exists(Path.Combine(stagedProgram, ClientFile)) ||
                    !File.Exists(Path.Combine(stagedProgram, TemplateFile)))
                    throw new InvalidDataException("Поставка неполна. Получите установщик заново.");

                File.Copy(Path.Combine(stagedProgram, TemplateFile), stagedTemplate);
                bool movedProgram = false;
                bool movedTemplate = false;
                try
                {
                    // The directory move also prevents two installers from claiming the same version.
                    Directory.Move(stagedProgram, program);
                    movedProgram = true;
                    CreateShortcut(stagedShortcut, program);
                    if (!File.Exists(template))
                    {
                        File.Move(stagedTemplate, template);
                        movedTemplate = true;
                    }
                    File.Move(stagedShortcut, shortcut);
                }
                catch
                {
                    try
                    {
                        if (movedTemplate) File.Move(template, stagedTemplate);
                    }
                    finally
                    {
                        if (movedProgram) Directory.Move(program, stagedProgram);
                    }
                    throw;
                }
            }
            finally
            {
                Directory.Delete(stage, true);
            }
            if (progress != null) progress(100);
        }

        private static void ExtractClient(string directory, Action<int> progress)
        {
            using (Stream payload = Assembly.GetExecutingAssembly().GetManifestResourceStream("client.zip"))
            {
                if (payload == null)
                    throw new InvalidDataException("В установщике отсутствует архив клиента.");
                using (SHA256 sha = SHA256.Create())
                {
                    string actualHash = BitConverter.ToString(sha.ComputeHash(payload)).Replace("-", "");
                    if (!string.Equals(actualHash, InstallerBuild.PayloadSha256, StringComparison.OrdinalIgnoreCase))
                        throw new InvalidDataException("Архив клиента повреждён. Получите установщик заново.");
                }
                payload.Position = 0;
                using (var zip = new ZipArchive(payload, ZipArchiveMode.Read))
                {
                    long total = 0;
                    foreach (var entry in zip.Entries) total = checked(total + entry.Length);
                    long extracted = 0;
                    int lastPercent = -1;
                    string prefix = directory + Path.DirectorySeparatorChar;
                    foreach (var entry in zip.Entries)
                    {
                        string name = entry.FullName.Replace('/', Path.DirectorySeparatorChar);
                        if (Path.IsPathRooted(name) || name.IndexOf(':') >= 0)
                            throw new InvalidDataException("В архиве указан недопустимый путь.");
                        string target = Path.GetFullPath(Path.Combine(directory, name));
                        if (!target.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                            throw new InvalidDataException("Путь в архиве выходит за пределы папки клиента.");

                        if (name.EndsWith(Path.DirectorySeparatorChar.ToString(), StringComparison.Ordinal))
                        {
                            Directory.CreateDirectory(target);
                            continue;
                        }
                        Directory.CreateDirectory(Path.GetDirectoryName(target));
                        using (Stream input = entry.Open())
                        using (var output = new FileStream(target, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                            input.CopyTo(output);
                        extracted += entry.Length;
                        int percent = (int)(extracted * 98 / Math.Max(1L, total));
                        if (progress != null && percent != lastPercent) progress(percent);
                        lastPercent = percent;
                    }
                }
            }
        }

        private static void CreateShortcut(string path, string program)
        {
            Type shellType = Type.GetTypeFromProgID("WScript.Shell", true);
            dynamic shell = Activator.CreateInstance(shellType);
            try
            {
                dynamic link = shell.CreateShortcut(path);
                try
                {
                    string target = Path.Combine(program, ClientFile);
                    link.TargetPath = target;
                    link.WorkingDirectory = program;
                    link.Description = "Выгрузка 1С в GitLab";
                    link.IconLocation = target + ",0";
                    link.Save();
                }
                finally { Marshal.FinalReleaseComObject((object)link); }
            }
            finally { Marshal.FinalReleaseComObject((object)shell); }
        }
    }
}

[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$projectRoot = Split-Path -Parent $PSScriptRoot
$project = [xml](Get-Content -LiteralPath (Join-Path $projectRoot 'src/ProjZ.Client/ProjZ.Client.csproj') -Raw)
$version = [string]$project.Project.PropertyGroup.Version
if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "Unexpected client version: $version" }

$productFolder = "ProjZ-$version-win-x64"
$outputDirectory = Join-Path $projectRoot '.build/client'
$archive = Join-Path $outputDirectory "$productFolder.zip"
$output = Join-Path $outputDirectory "$productFolder-Setup.exe"
$source = Join-Path $projectRoot 'tools/WindowsInstaller'
$framework = Join-Path $env:SystemRoot 'Microsoft.NET/Framework64/v4.0.30319'
$compiler = Join-Path $framework 'csc.exe'
if (!(Test-Path -LiteralPath $archive -PathType Leaf)) { throw "Build the full client first: $archive" }
if (!(Test-Path -LiteralPath $compiler -PathType Leaf)) { throw 'Windows x64 with .NET Framework 4.x is required to build the installer.' }

$hash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
$expected = ((Get-Content -LiteralPath "$archive.sha256" -TotalCount 1) -split '\s+')[0]
if ($hash -ine $expected) { throw 'The full release archive does not match its SHA-256 checksum.' }

$token = [guid]::NewGuid().ToString('N')
$metadata = Join-Path $outputDirectory "installer-$token.cs"
$temporary = Join-Path $outputDirectory "installer-$token.exe"
try {
    @"
using System.Reflection;
[assembly: AssemblyTitle("Установка ProjZ")]
[assembly: AssemblyProduct("ProjZ")]
[assembly: AssemblyVersion("$version.0")]
[assembly: AssemblyFileVersion("$version.0")]
namespace ProjZ.Setup {
    internal static class InstallerBuild {
        internal const string ProductFolder = "$productFolder";
        internal const string PayloadSha256 = "$hash";
    }
}
"@ | Set-Content -LiteralPath $metadata -Encoding utf8BOM
    $arguments = @(
        '/nologo', '/target:winexe', '/platform:x64', '/optimize+', '/warnaserror+', '/codepage:65001',
        "/out:$temporary", "/win32manifest:$source\app.manifest",
        "/win32icon:$projectRoot\src\ProjZ.Client\Assets\ProjZ.ico",
        "/resource:$archive,client.zip",
        "/reference:$framework\System.IO.Compression.dll",
        "/reference:$framework\System.IO.Compression.FileSystem.dll",
        "/reference:$framework\System.Windows.Forms.dll", "/reference:$framework\System.Drawing.dll",
        "/reference:$framework\Microsoft.CSharp.dll",
        $metadata, "$source\Program.cs", "$source\SetupWindow.cs", "$source\InstallerPayload.cs"
    )
    & $compiler @arguments
    if ($LASTEXITCODE -ne 0) { throw 'Windows installer compilation failed.' }
    [IO.File]::Move($temporary, $output, $true)
    Write-Output $output
} finally {
    foreach ($file in $temporary, $metadata) {
        if (Test-Path -LiteralPath $file -PathType Leaf) { Remove-Item -LiteralPath $file }
    }
}

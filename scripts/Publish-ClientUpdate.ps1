[CmdletBinding()]
param(
    [string]$BaselineArchive = "$PSScriptRoot/../.build/client/ProjZ-0.6.1-win-x64.zip",
    [string]$ReleaseArchive = "$PSScriptRoot/../.build/client/ProjZ-0.6.2-win-x64.zip",
    [string]$OutputArchive = "$PSScriptRoot/../.build/client/ProjZ-0.6.2-update-from-0.6.1-win-x64.zip"
)
$ErrorActionPreference = 'Stop'

function Get-ClientPrefix($zip) {
    $entries = @($zip.Entries | Where-Object Name -ceq 'ProjZ.Client.exe')
    if ($entries.Count -ne 1) { throw 'Expected one published client executable.' }
    $prefix = $entries[0].FullName.Substring(0, $entries[0].FullName.Length - $entries[0].Name.Length)
    foreach ($file in 'hostfxr.dll', 'coreclr.dll', 'PresentationFramework.dll', 'ProjZ.Client.runtimeconfig.json') {
        if (!$zip.GetEntry($prefix + $file)) { throw "Missing bundled runtime file beside the executable: $file" }
    }
    return $prefix
}

function Get-EntryHash($entry) {
    $stream = $entry.Open()
    try { return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)) }
    finally { $stream.Dispose() }
}

$output = [IO.Path]::GetFullPath($OutputArchive)
$temporary = "$output.$([guid]::NewGuid().ToString('N')).tmp"
$base = $release = $patch = $null
try {
    $base = [IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $BaselineArchive).Path)
    $release = [IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $ReleaseArchive).Path)
    $basePrefix = Get-ClientPrefix $base
    $releasePrefix = Get-ClientPrefix $release
    $patch = [IO.Compression.ZipFile]::Open($temporary, 'Create', [Text.Encoding]::UTF8)
    foreach ($entry in $release.Entries) {
        if (!$entry.Name -or !$entry.FullName.StartsWith($releasePrefix, [StringComparison]::Ordinal)) { continue }
        $relative = $entry.FullName.Substring($releasePrefix.Length)
        $destination = $basePrefix + $relative
        if ($relative -eq 'authors-template.json' -and $base.GetEntry($relative)) {
            $destination = $relative
        }
        # Ship the matching client binaries together and only the changed dependencies.
        $owned = $relative -like 'ProjZ.Client.*'
        $previous = $base.GetEntry($destination)
        if (!$owned -and $previous -and $previous.Length -eq $entry.Length -and (Get-EntryHash $previous) -eq (Get-EntryHash $entry)) { continue }
        $item = $patch.CreateEntry($destination)
        $source = $entry.Open()
        try {
            $target = $item.Open()
            try { $source.CopyTo($target) } finally { $target.Dispose() }
        } finally { $source.Dispose() }
    }

    $exe = ($basePrefix + 'ProjZ.Client.exe').Replace('/', '\')
    $folder = if ($basePrefix) { "папку, содержащую каталог $($basePrefix.TrimEnd('/'))" } else { 'папку работающего клиента, где рядом лежат ProjZ.Client.exe и coreclr.dll' }
    $instruction = $patch.CreateEntry('Обновление.txt').Open()
    try {
        $guide = @"
Обновление клиента ProjZ 0.6.1 до 0.6.2 для Windows x64

1. Закройте ProjZ. Распакуйте этот архив с заменой файлов в $folder.
2. Откройте $exe. В этой папке уже есть нужный .NET.
3. Подключитесь к Ubuntu и выберите сохранённый профиль. Клиент 0.6.2 использует уже установленную службу 0.6.1.

Для установки на новый ПК используйте полный архив ProjZ-0.6.2-win-x64.zip.
"@
        $instruction.Write([Text.Encoding]::UTF8.GetBytes($guide))
    } finally { $instruction.Dispose() }
    $patch.Dispose()
    $patch = $null
    $hash = (Get-FileHash -LiteralPath $temporary -Algorithm SHA256).Hash.ToLowerInvariant()
    [IO.File]::Move($temporary, $output, $true)
    "$hash  $([IO.Path]::GetFileName($output))" | Set-Content -LiteralPath ($output + '.sha256') -Encoding ascii
    Write-Output $output
} finally {
    if ($patch) { $patch.Dispose() }
    if ($release) { $release.Dispose() }
    if ($base) { $base.Dispose() }
    if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
}

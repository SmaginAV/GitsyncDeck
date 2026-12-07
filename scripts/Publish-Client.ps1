[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

function Write-ReleaseArchive([string]$path, [string]$root, [string[]]$files) {
    $temporary = Join-Path $root ('archive-' + [guid]::NewGuid().ToString('N') + '.zip')
    try {
        $zip = [IO.Compression.ZipFile]::Open($temporary, [IO.Compression.ZipArchiveMode]::Create, [Text.Encoding]::UTF8)
        try {
            foreach ($file in $files) {
                $relative = [IO.Path]::GetRelativePath($root, $file).Replace('\', '/')
                [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $file, $relative) | Out-Null
            }
        } finally { $zip.Dispose() }
        $digest = (Get-FileHash -LiteralPath $temporary -Algorithm SHA256).Hash.ToLowerInvariant()
        Move-Item -LiteralPath $temporary -Destination $path -Force
        "$digest  $(Split-Path -Leaf $path)" | Set-Content -LiteralPath ($path + '.sha256') -Encoding ascii
    } finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary }
    }
}

$projectRoot = Split-Path -Parent $PSScriptRoot
Push-Location $projectRoot
try {
    $requiredTools = @{
        'OneScript-2.2.0-linux-x64.zip' = '3b3b0a96e141d6758b74cbf492d5e5c11823bfd92318caff1aaa19bd500f1df7'
        'gitsync-3.8.0.ospx' = 'b8356935437ba68f16de43dd1f5fbf4c15bfe6f5b496defc8755196cdefbbb33'
    }
    foreach ($tool in $requiredTools.GetEnumerator()) {
        $path = Join-Path $projectRoot ".build/server-tools/$($tool.Key)"
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing $($tool.Key). See docs/build.md." }
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $tool.Value) { throw "Invalid checksum: $($tool.Key)" }
    }
    $project = [xml](Get-Content -LiteralPath (Join-Path $projectRoot 'src/ProjZ.Client/ProjZ.Client.csproj') -Raw)
    $version = [string]$project.Project.PropertyGroup.Version
    if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "Unexpected client version: $version" }
    $outputDirectory = Join-Path $projectRoot ".build\client\win-x64-$version"
    $publishLock = Join-Path $projectRoot '.build\client\publish-packages.lock.json'
    New-Item -ItemType Directory -Path (Split-Path -Parent $publishLock) -Force | Out-Null
    dotnet restore src/ProjZ.Client/ProjZ.Client.csproj --runtime win-x64 --use-lock-file "-p:NuGetLockFilePath=$publishLock" --disable-build-servers -m:1
    if ($LASTEXITCODE -ne 0) { throw 'Publish restore failed.' }
    $intermediatePublish = Join-Path $projectRoot ('.build\client\publish-' + [guid]::NewGuid().ToString('N'))
    dotnet publish src/ProjZ.Client/ProjZ.Client.csproj --configuration Release --runtime win-x64 --self-contained true --no-restore "-p:NuGetLockFilePath=$publishLock" --output $intermediatePublish --disable-build-servers -m:1
    if ($LASTEXITCODE -ne 0) { throw 'Windows publish failed.' }
    # Publishing into an existing directory can retain files deleted from the project.
    if (Test-Path -LiteralPath $outputDirectory) {
        $previousPackage = Join-Path $projectRoot ('.build\client\previous-' + [guid]::NewGuid().ToString('N'))
        $verified = (Resolve-Path -LiteralPath $outputDirectory).Path
        if ($verified -ne $outputDirectory -or !(Test-Path -LiteralPath (Join-Path $verified 'ProjZ.Client.exe'))) {
            throw 'Unexpected previous package directory.'
        }
        Move-Item -LiteralPath $verified -Destination $previousPackage
    }
    Move-Item -LiteralPath $intermediatePublish -Destination $outputDirectory
    # Keep the normal development restore independent of the publish RID.
    dotnet restore GitsyncDeck.slnx --locked-mode --disable-build-servers -m:1
    if ($LASTEXITCODE -ne 0) { throw 'Development locked restore failed.' }

    $releaseDirectory = Split-Path -Parent $outputDirectory
    Copy-Item -LiteralPath 'docs/authors-template.json' -Destination $outputDirectory
    # A portable release includes exactly the offline packages approved by the
    # same manifests the client checks before uploading them to a new server.
    $offline = Join-Path $outputDirectory 'server-offline/ubuntu-24.04-amd64'
    $approved = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if (Test-Path -LiteralPath $offline -PathType Container) {
        foreach ($pair in @(
            @('manifest.tsv', 'offline-ubuntu-24.04-amd64.tsv'),
            @('xvfb.tsv', 'offline-xvfb-ubuntu-24.04-amd64.tsv')
        )) {
            $bundled = Get-Content -LiteralPath (Join-Path $offline $pair[0])
            $pinned = Get-Content -LiteralPath (Join-Path $projectRoot "server/$($pair[1])")
            if (($bundled -join "`n") -cne ($pinned -join "`n")) { throw "Invalid offline manifest $($pair[0])" }
            [void]$approved.Add($pair[0])
            foreach ($row in $pinned | Select-Object -Skip 1) {
                $fields = $row.Split("`t")
                $file = $fields[3]
                if ($approved.Add($file)) {
                    if ((Get-FileHash -LiteralPath (Join-Path $offline $file)).Hash -ine $fields[4]) {
                        throw "Offline package checksum mismatch: $file"
                    }
                }
            }
        }
    }
    foreach ($tool in @('OneScript-2.2.0-linux-x64.zip', 'gitsync-3.8.0.ospx')) {
        if (!(Test-Path -LiteralPath (Join-Path $outputDirectory "server-tools/$tool") -PathType Leaf)) { throw "Missing $tool" }
    }
    # Publish a relocatable distribution. The executable and its resources
    # are siblings regardless of where a colleague extracts the archive.
    $files = @(Get-ChildItem -LiteralPath $outputDirectory -Recurse -File |
        Where-Object { $_.Extension -ne '.pdb' -and ($_.DirectoryName -ne $offline -or $approved.Contains($_.Name)) } |
        Select-Object -ExpandProperty FullName)
    $archive = Join-Path $releaseDirectory "ProjZ-$version-win-x64.zip"
    Write-ReleaseArchive $archive $outputDirectory $files
    Write-Output $archive
    & (Join-Path $PSScriptRoot 'Publish-ClientInstaller.ps1')
} finally { Pop-Location }

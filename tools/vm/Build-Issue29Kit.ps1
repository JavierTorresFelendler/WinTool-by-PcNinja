[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$CandidateRoot,
    [Parameter(Mandatory=$true)][string]$BaselineMsi,
    [Parameter(Mandatory=$true)][string]$OutputDirectory
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version 2
if ($PSVersionTable.PSEdition -ne 'Desktop' -or [IntPtr]::Size -ne 8) { throw 'Use 64-bit Windows PowerShell 5.1 to build the kit.' }
$publish=[IO.Path]::GetFullPath($OutputDirectory)
if (Test-Path -LiteralPath $publish) { throw 'Output must be a fresh directory. Nothing was removed.' }
# Layout: Kit\ (zipped), Issue29-Kit.zip, Issue29-Gate.ps1 (delivered BESIDE the ZIP, never inside) and Digests.txt.
$output=Join-Path $publish 'Kit'
$pins=@{
    'Universal\WinTool-by-PcNinja.exe'='42eacb2d2a553161f0d7f65b3f9c6be601581698bb591e70b51b008d3a1bf18e'
    'Plain\WinTool-by-PcNinja.exe'='e957696c233a2d6fca3cbe7465c3d1046d8ca753083088d3a2910deba0937530'
    'MSI\WinTool-by-PcNinja.msi'='c19923d1a177358e0bd4df32214eb7771b0908c47d1fd9e6c8d558d08c8eebfe'
}
foreach($relative in $pins.Keys) {
    if((Get-FileHash -LiteralPath (Join-Path $CandidateRoot $relative)).Hash -ne $pins[$relative]) {throw 'Candidate hash mismatch.'}
}
if((Get-FileHash -LiteralPath $BaselineMsi).Hash -ne 'dafb39cae766e6bd63b9bd8625fb44c15b6999bc9554a17858f770606f049d3d') {throw 'Shipped 1.0.4 MSI hash mismatch.'}
foreach($directory in @('Candidate','Baseline','Library','Fixtures')) {New-Item -ItemType Directory -Path (Join-Path $output $directory) -Force | Out-Null}
Copy-Item -LiteralPath (Join-Path $CandidateRoot 'Universal\WinTool-by-PcNinja.exe') -Destination (Join-Path $output 'Candidate\WinTool-by-PcNinja.exe')
Copy-Item -LiteralPath (Join-Path $CandidateRoot 'MSI\WinTool-by-PcNinja.msi') -Destination (Join-Path $output 'Candidate\WinTool-by-PcNinja.msi')
Copy-Item -LiteralPath $BaselineMsi -Destination (Join-Path $output 'Baseline\WinTool-by-PcNinja.msi')
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Issue29-Launch.ps1') -Destination $output
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\..\docs\testing\ISSUE-29-KIT.md') -Destination (Join-Path $output 'README.txt')
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures\Issue29-InstalledStub.cs') -Destination (Join-Path $output 'Fixtures\InstalledStub.cs')
# Reflection-only: read embedded bytes; never load executable code or invoke Main.
$app=[Reflection.Assembly]::ReflectionOnlyLoadFrom([IO.Path]::GetFullPath((Join-Path $CandidateRoot 'Universal\WinTool-by-PcNinja.exe')))
$stream=$app.GetManifestResourceStream('WinTool.Embedded.WinTool.Core.dll')
if($null -eq $stream) {throw 'Core resource missing.'}
$target=[IO.File]::Create((Join-Path $output 'Library\WinTool.Core.dll'))
try {$stream.CopyTo($target)} finally {$target.Dispose();$stream.Dispose()}
if((Get-FileHash -LiteralPath (Join-Path $output 'Library\WinTool.Core.dll')).Hash -ne 'c3b28e2ebddfd6c4928da8026f8281f8491272eb5a01a282e236cbe028e09d9f') {throw 'Embedded Core hash mismatch.'}
$compiler=Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
foreach($variant in @('OLDER','SAME','NEWER')) {
    $exe=Join-Path $output ('Fixtures\'+$variant+'.exe')
    & $compiler /nologo /target:winexe /optimize+ ('/define:'+$variant) ('/out:'+$exe) (Join-Path $output 'Fixtures\InstalledStub.cs')
    if($LASTEXITCODE -ne 0) {throw 'Fixture compile failed.'}
    $expected=if($variant -eq 'OLDER') {'1.0.4.9000'} elseif($variant -eq 'NEWER') {'1.0.5.9000'} else {'1.0.5.3002'}
    if((Get-Item -LiteralPath $exe).VersionInfo.FileVersion -ne $expected) {throw 'Fixture version mismatch.'}
}
$head=(& git -C (Join-Path $PSScriptRoot '..\..') rev-parse HEAD)
if($LASTEXITCODE -ne 0 -or $head -notmatch '^[0-9a-f]{40}$') {throw 'Cannot pin helper head.'}
[pscustomobject]@{ProductHead='77d6465ae10fc374ff1d3c4cbec6a78a60f0d81b';HelperHead=$head;Run=50534722449;Version='1.0.5-rc.2';PlainSha256=$pins['Plain\WinTool-by-PcNinja.exe']} |
    ConvertTo-Json | Set-Content -LiteralPath (Join-Path $output 'Candidate.json') -Encoding UTF8
$lines=@(Get-ChildItem -LiteralPath $output -Recurse -File | Sort-Object FullName | ForEach-Object {
    (Get-FileHash -LiteralPath $_.FullName).Hash.ToLowerInvariant()+'  '+$_.FullName.Substring($output.Length+1).Replace('\','/')
})
$lines | Set-Content -LiteralPath (Join-Path $output 'SHA256SUMS.txt') -Encoding ASCII
# Explicit forward-slash entry names; the gate accepts exactly these names and nothing else.
Add-Type -AssemblyName System.IO.Compression
$zipPath=Join-Path $publish 'Issue29-Kit.zip'
$zipStream=[IO.File]::Open($zipPath,'CreateNew','Write','None')
try {
    $archive=New-Object IO.Compression.ZipArchive($zipStream,[IO.Compression.ZipArchiveMode]::Create,$true)
    try {
        foreach($file in @(Get-ChildItem -LiteralPath $output -Recurse -File | Sort-Object FullName)) {
            $entry=$archive.CreateEntry($file.FullName.Substring($output.Length+1).Replace('\','/'),[IO.Compression.CompressionLevel]::Optimal)
            $in=[IO.File]::OpenRead($file.FullName);$out=$entry.Open()
            try {$in.CopyTo($out)} finally {$out.Dispose();$in.Dispose()}
        }
    } finally {$archive.Dispose()}
} finally {$zipStream.Dispose()}
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Issue29-Gate.ps1') -Destination (Join-Path $publish 'Issue29-Gate.ps1')
$digests=@(
    'ZipSha256      '+(Get-FileHash -Algorithm SHA256 -LiteralPath $zipPath).Hash
    'ManifestSha256 '+(Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $output 'SHA256SUMS.txt')).Hash
    'GateSha256     '+(Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $publish 'Issue29-Gate.ps1')).Hash
    'HelperHead     '+$head
)
$digests | Set-Content -LiteralPath (Join-Path $publish 'Digests.txt') -Encoding ASCII
$digests | ForEach-Object {Write-Host $_}
Write-Host ('Kit built without executing any EXE, installer, registry or ACL fixture. Publish the three digests on the pull request; deliver Issue29-Kit.zip and Issue29-Gate.ps1 separately: '+$publish)

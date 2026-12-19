[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$CandidateRoot,
    [Parameter(Mandatory=$true)][string]$BaselineMsi,
    [Parameter(Mandatory=$true)][string]$OutputDirectory
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version 2

function Import-Issue29Definitions([string]$path,[string[]]$names) {
    # Load only the named pure functions from a reviewed script; its body never runs.
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$tokens,[ref]$errors)
    if(@($errors).Count) {throw ('Script does not parse: '+$path)}
    foreach($name in $names) {
        $definition=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
        if($null -eq $definition) {throw ('Missing definition '+$name)}
        . ([scriptblock]::Create($definition.Extent.Text))
        Set-Item -Path ('function:script:'+$name) -Value (Get-Item -Path ('function:'+$name)).ScriptBlock
    }
}
function Write-Issue29Zip([string]$source,[string]$archive,[string[]]$names) {
    # Explicit '/' entry names in a fixed order; no directory entries.
    Add-Type -AssemblyName System.IO.Compression
    $stream=New-Object IO.FileStream($archive,[IO.FileMode]::CreateNew,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try {
        $zip=New-Object IO.Compression.ZipArchive($stream,[IO.Compression.ZipArchiveMode]::Create,$true)
        try {
            foreach($name in ($names | Sort-Object)) {
                $entry=$zip.CreateEntry($name,[IO.Compression.CompressionLevel]::Optimal)
                $target=$entry.Open()
                try {
                    $reader=[IO.File]::OpenRead((Join-Path $source $name.Replace('/','\')))
                    try {$reader.CopyTo($target)} finally {$reader.Dispose()}
                } finally {$target.Dispose()}
            }
        } finally {$zip.Dispose()}
    } finally {$stream.Dispose()}
}

if($PSVersionTable.PSEdition -ne 'Desktop' -or [IntPtr]::Size -ne 8) {throw 'Use 64-bit Windows PowerShell 5.1 to build the kit.'}
$output=[IO.Path]::GetFullPath($OutputDirectory)
if(Test-Path -LiteralPath $output) {throw 'Output must be a fresh directory. Nothing was removed.'}
$verifier=Join-Path $PSScriptRoot 'Issue29-Verify.ps1'
Import-Issue29Definitions $verifier @('Get-Issue29Sha256','Get-Issue29KitInventory','Get-Issue29ShippedPins','Read-Issue29Manifest')
$shipped=Get-Issue29ShippedPins
# Fifth digest: a build input only. It is never copied into the kit and never comes from Candidate.json.
$plainSha256='E957696C233A2D6FCA3CBE7465C3D1046D8CA753083088D3A2910DEBA0937530'
$inputs=@{
    'Universal\WinTool-by-PcNinja.exe'=$shipped['Candidate/WinTool-by-PcNinja.exe']
    'Plain\WinTool-by-PcNinja.exe'=$plainSha256
    'MSI\WinTool-by-PcNinja.msi'=$shipped['Candidate/WinTool-by-PcNinja.msi']
}
foreach($relative in $inputs.Keys) {
    if((Get-FileHash -LiteralPath (Join-Path $CandidateRoot $relative) -Algorithm SHA256).Hash -ine $inputs[$relative]) {throw ('Candidate hash mismatch: '+$relative)}
}
if((Get-FileHash -LiteralPath $BaselineMsi -Algorithm SHA256).Hash -ine $shipped['Baseline/WinTool-by-PcNinja.msi']) {throw 'Shipped 1.0.4 MSI hash mismatch.'}
$kit=Join-Path $output 'Kit'
foreach($directory in @('Candidate','Baseline','Library','Fixtures')) {New-Item -ItemType Directory -Path (Join-Path $kit $directory) -Force | Out-Null}
Copy-Item -LiteralPath (Join-Path $CandidateRoot 'Universal\WinTool-by-PcNinja.exe') -Destination (Join-Path $kit 'Candidate\WinTool-by-PcNinja.exe')
Copy-Item -LiteralPath (Join-Path $CandidateRoot 'MSI\WinTool-by-PcNinja.msi') -Destination (Join-Path $kit 'Candidate\WinTool-by-PcNinja.msi')
Copy-Item -LiteralPath $BaselineMsi -Destination (Join-Path $kit 'Baseline\WinTool-by-PcNinja.msi')
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Issue29-Launch.ps1') -Destination $kit
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\..\docs\testing\ISSUE-29-KIT.md') -Destination (Join-Path $kit 'README.txt')
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures\Issue29-InstalledStub.cs') -Destination (Join-Path $kit 'Fixtures\InstalledStub.cs')
# The outer verifier travels beside the ZIP, never inside it.
Copy-Item -LiteralPath $verifier -Destination (Join-Path $output 'Issue29-Verify.ps1')
# Reflection-only: read embedded bytes; never load executable code or invoke Main.
$app=[Reflection.Assembly]::ReflectionOnlyLoadFrom([IO.Path]::GetFullPath((Join-Path $CandidateRoot 'Universal\WinTool-by-PcNinja.exe')))
$stream=$app.GetManifestResourceStream('WinTool.Embedded.WinTool.Core.dll')
if($null -eq $stream) {throw 'Core resource missing.'}
$target=[IO.File]::Create((Join-Path $kit 'Library\WinTool.Core.dll'))
try {$stream.CopyTo($target)} finally {$target.Dispose();$stream.Dispose()}
if((Get-FileHash -LiteralPath (Join-Path $kit 'Library\WinTool.Core.dll') -Algorithm SHA256).Hash -ine $shipped['Library/WinTool.Core.dll']) {throw 'Embedded Core hash mismatch.'}
$compiler=Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
foreach($variant in @('OLDER','SAME','NEWER')) {
    $exe=Join-Path $kit ('Fixtures\'+$variant+'.exe')
    & $compiler /nologo /target:winexe /optimize+ ('/define:'+$variant) ('/out:'+$exe) (Join-Path $kit 'Fixtures\InstalledStub.cs')
    if($LASTEXITCODE -ne 0) {throw 'Fixture compile failed.'}
    $expected=if($variant -eq 'OLDER') {'1.0.4.9000'} elseif($variant -eq 'NEWER') {'1.0.5.9000'} else {'1.0.5.3002'}
    if((Get-Item -LiteralPath $exe).VersionInfo.FileVersion -ne $expected) {throw 'Fixture version mismatch.'}
}
$head=(& git -C (Join-Path $PSScriptRoot '..\..') rev-parse HEAD)
if($LASTEXITCODE -ne 0 -or $head -notmatch '^[0-9a-f]{40}$') {throw 'Cannot pin helper head.'}
[pscustomobject]@{ProductHead='77d6465ae10fc374ff1d3c4cbec6a78a60f0d81b';HelperHead=$head;Run=50534722449;Version='1.0.5-rc.2';
    ShippedPins=[pscustomobject]$shipped;PlainBuildInputSha256=$plainSha256} |
    ConvertTo-Json | Set-Content -LiteralPath (Join-Path $kit 'Candidate.json') -Encoding UTF8
$inventory=Get-Issue29KitInventory
$present=@(Get-ChildItem -LiteralPath $kit -Recurse -File | ForEach-Object {$_.FullName.Substring($kit.Length+1).Replace('\','/')} | Sort-Object)
if((@($inventory | Sort-Object) -join '|') -cne ($present -join '|')) {throw 'Kit contents differ from the verifier inventory.'}
$lines=@($inventory | Sort-Object | ForEach-Object {(Get-FileHash -LiteralPath (Join-Path $kit $_.Replace('/','\')) -Algorithm SHA256).Hash.ToLowerInvariant()+'  '+$_})
[IO.File]::WriteAllText((Join-Path $kit 'SHA256SUMS.txt'),(($lines -join "`r`n")+"`r`n"),(New-Object Text.ASCIIEncoding))
$manifest=[IO.File]::ReadAllBytes((Join-Path $kit 'SHA256SUMS.txt'))
$null=Read-Issue29Manifest ([Text.Encoding]::ASCII.GetString($manifest)) $inventory
$archive=Join-Path $output 'Issue29-Kit.zip'
Write-Issue29Zip $kit $archive (@($inventory)+@('SHA256SUMS.txt'))
$digests=@(
    'Issue29-Kit.zip     '+(Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash
    'SHA256SUMS.txt      '+(Get-Issue29Sha256 $manifest)
    'Issue29-Verify.ps1  '+(Get-FileHash -LiteralPath (Join-Path $output 'Issue29-Verify.ps1') -Algorithm SHA256).Hash
    'HelperHead          '+$head
)
$digests | Set-Content -LiteralPath (Join-Path $output 'DIGESTS.txt') -Encoding ASCII
$digests | ForEach-Object {Write-Host $_}
Write-Host ('Kit built without executing any EXE, installer, registry or ACL fixture: '+$output+'. Publish the three digests in the review packet, not inside the ZIP.')

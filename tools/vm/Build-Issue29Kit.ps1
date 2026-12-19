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
function Get-Issue29FixtureMetadata {
    # Expected FileVersion and ProductVersion resource strings; VERSIONLESS has no version resource.
    return @{OLDER=@('1.0.4.9000','1.0.4');SAME=@('1.0.5.3002','1.0.5-rc.2');NEWER=@('1.0.5.9000','1.0.5');INCONSISTENT=@('1.0.5.9000','1.0.4');VERSIONLESS=@('','')}
}
function Build-Issue29Fixture([string]$compiler,[string]$source,[string]$variant,[string]$exe,[string]$work) {
    # Compiles only; never runs the fixture.
    $metadata=Get-Issue29FixtureMetadata
    if(-not $metadata.ContainsKey($variant)) {throw ('Unknown fixture variant '+$variant)}
    $arguments=@('/nologo','/target:winexe','/optimize+',('/define:'+$variant),('/out:'+$exe))
    if($variant -ceq 'VERSIONLESS') {
        # An empty Win32 resource file replaces the compiler-generated VERSIONINFO resource.
        $res=Join-Path $work 'Empty.res'
        if(-not (Test-Path -LiteralPath $res)) {
            $bytes=New-Object byte[] 32;$bytes[4]=0x20;$bytes[8]=0xFF;$bytes[9]=0xFF;$bytes[12]=0xFF;$bytes[13]=0xFF
            [IO.File]::WriteAllBytes($res,$bytes)
        }
        $arguments+=('/win32res:'+$res)
    }
    & $compiler @arguments $source
    if($LASTEXITCODE -ne 0) {throw ('Fixture compile failed: '+$variant)}
    $info=(Get-Item -LiteralPath $exe).VersionInfo
    if([string]$info.FileVersion -cne $metadata[$variant][0] -or [string]$info.ProductVersion -cne $metadata[$variant][1]) {throw ('Fixture version metadata mismatch: '+$variant)}
    if($variant -cne 'VERSIONLESS' -and [string]$info.ProductName -notlike '*TEST FIXTURE*') {throw ('Fixture is not labelled: '+$variant)}
}
function Assert-Issue29Provenance([string]$repo,[object[]]$copies) {
    # The kit must be built from a clean checkout, and every copied source must equal HEAD.
    $status=@(& git -C $repo status --porcelain --untracked-files=all)
    if($LASTEXITCODE -ne 0) {throw 'git status failed.'}
    if($status.Count) {throw ('Working tree is not clean: '+($status -join '; '))}
    $head=[string](& git -C $repo rev-parse HEAD)
    if($LASTEXITCODE -ne 0 -or $head -notmatch '^[0-9a-f]{40}$') {throw 'Cannot pin helper head.'}
    foreach($copy in $copies) {
        $expected=[string](& git -C $repo rev-parse ($head+':'+$copy.Repo))
        if($LASTEXITCODE -ne 0) {throw ('Not tracked at HEAD: '+$copy.Repo)}
        # --path applies the repository's attributes and filters, so checkout line endings compare equal.
        $actual=[string](& git -C $repo hash-object ('--path='+$copy.Repo) -- $copy.Copy)
        if($LASTEXITCODE -ne 0 -or $actual -cne $expected) {throw ('Copied file differs from HEAD: '+$copy.Repo)}
    }
    return $head
}

if($PSVersionTable.PSEdition -ne 'Desktop' -or [IntPtr]::Size -ne 8) {throw 'Use 64-bit Windows PowerShell 5.1 to build the kit.'}
$output=[IO.Path]::GetFullPath($OutputDirectory)
if(Test-Path -LiteralPath $output) {throw 'Output must be a fresh directory. Nothing was removed.'}
$repoRoot=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..')).TrimEnd('\')+'\'
if($output.StartsWith($repoRoot,[StringComparison]::OrdinalIgnoreCase)) {throw 'Build outside the repository so the provenance check sees a clean tree.'}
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
$work=Join-Path $output 'Work'
New-Item -ItemType Directory -Path $work | Out-Null
foreach($variant in @('OLDER','SAME','NEWER','INCONSISTENT','VERSIONLESS')) {
    Build-Issue29Fixture $compiler (Join-Path $kit 'Fixtures\InstalledStub.cs') $variant (Join-Path $kit ('Fixtures\'+$variant+'.exe')) $work
}
$repo=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$head=Assert-Issue29Provenance $repo @(
    [pscustomobject]@{Repo='tools/vm/Issue29-Launch.ps1';Copy=(Join-Path $kit 'Issue29-Launch.ps1')}
    [pscustomobject]@{Repo='docs/testing/ISSUE-29-KIT.md';Copy=(Join-Path $kit 'README.txt')}
    [pscustomobject]@{Repo='tools/vm/fixtures/Issue29-InstalledStub.cs';Copy=(Join-Path $kit 'Fixtures\InstalledStub.cs')}
    [pscustomobject]@{Repo='tools/vm/Issue29-Verify.ps1';Copy=(Join-Path $output 'Issue29-Verify.ps1')}
)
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

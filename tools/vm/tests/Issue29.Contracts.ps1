$ErrorActionPreference='Stop'
Set-StrictMode -Version 2
# Windows PowerShell 5.1 contracts for the Issue #29 kit. No product Main, fixture entry point, installer,
# registry value or kit phase is ever run. Temporary folders only; ACL-positive cases need an elevated runner.
$helper=Join-Path $PSScriptRoot '..\Issue29-Launch.ps1'
$verifier=Join-Path $PSScriptRoot '..\Issue29-Verify.ps1'
$build=Join-Path $PSScriptRoot '..\Build-Issue29Kit.ps1'
$readme=Join-Path $PSScriptRoot '..\..\..\docs\testing\ISSUE-29-KIT.md'
function Get-ScriptAst([string]$path) {
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$tokens,[ref]$errors)
    if(@($errors).Count) {throw ('Does not parse: '+$path+': '+($errors.Message -join '; '))}
    return $ast
}
function Get-Definition($ast,[string]$name) {
    $definition=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
    if($null -eq $definition) {throw ('Missing contract function '+$name)}
    return $definition
}
$helperAst=Get-ScriptAst $helper
$verifierAst=Get-ScriptAst $verifier
$buildAst=Get-ScriptAst $build
$count=0
function Pass {$script:count++}
function Reject([scriptblock]$action,[string]$label) {
    $failed=$false;try {& $action | Out-Null} catch {$failed=$true}
    if(-not $failed) {throw ('Unsafe contract accepted: '+$label)}
    $script:count++
}
function Require([bool]$condition,[string]$label) {if(-not $condition) {throw ('Contract failed: '+$label)};$script:count++}

# Load only pure declarations from the real scripts. Their bodies never run.
foreach($name in @('Assert-RootPath','Assert-UserProof','Fixture-Variant','Test-TokenWithoutAdministrators','Find-InstallerSignals','Assert-InstalledLaunch')) {. ([scriptblock]::Create((Get-Definition $helperAst $name).Extent.Text))}
foreach($name in @('Get-Issue29Sha256','Get-Issue29Sha256Stream','Get-Issue29KitInventory','Get-Issue29ShippedPins','Read-Issue29Manifest',
    'Test-Issue29SafeAcl','Get-Issue29KitItems','Assert-Issue29Inventory','Assert-Issue29KitAcl','Assert-Issue29KitContent','Test-Issue29KitTree',
    'New-Issue29ProtectedDirectory','Install-Issue29Kit')) {. ([scriptblock]::Create((Get-Definition $verifierAst $name).Extent.Text))}
foreach($name in @('Get-Issue29FixtureMetadata','Build-Issue29Fixture','Assert-Issue29Provenance')) {. ([scriptblock]::Create((Get-Definition $buildAst $name).Extent.Text))}

# --- B1 structure: shared checks, ASCII loader input, verification before load ---
function Get-Shared([string]$path) {
    $text=[IO.File]::ReadAllText($path).Replace("`r`n","`n")
    $begin=$text.IndexOf('# SHARED-BEGIN');$end=$text.IndexOf('# SHARED-END')
    if($begin -lt 0 -or $end -lt $begin) {throw ('Shared block missing: '+$path)}
    return $text.Substring($begin,$end-$begin)
}
Require ((Get-Shared $helper) -ceq (Get-Shared $verifier)) 'helper and verifier share byte-identical kit checks'
foreach($path in @($verifier,$helper)) {
    $bytes=[IO.File]::ReadAllBytes($path)
    Require (@($bytes | Where-Object {$_ -gt 0x7E -or ($_ -lt 0x20 -and $_ -notin @(9,10,13))}).Count -eq 0) ('printable ASCII without BOM: '+$path)
}
Require (@($verifierAst.EndBlock.Statements | Where-Object {$_ -isnot [Management.Automation.Language.FunctionDefinitionAst]}).Count -eq 0) 'loading the verifier only defines functions'
Require ($null -eq $verifierAst.ParamBlock -and $null -eq $verifierAst.BeginBlock -and $null -eq $verifierAst.ProcessBlock) 'verifier has no script-level parameters or blocks'
$top=@($helperAst.EndBlock.Statements | Where-Object {$_ -isnot [Management.Automation.Language.FunctionDefinitionAst]} | ForEach-Object {$_.Extent.Text})
function Index-Of([string]$pattern) {for($i=0;$i -lt $top.Count;$i++) {if($top[$i] -match $pattern) {return $i}};throw ('Missing helper statement '+$pattern)}
$treeAt=Index-Of '^Test-Issue29KitTree \$kit \$ManifestSha256'
$hashAt=Index-Of 'Get-Issue29Sha256 \$coreBytes'
$loadAt=Index-Of '^\$null=\[Reflection\.Assembly\]::Load\(\$coreBytes\)$'
$coreTypeAt=Index-Of '\[WinTool\.Core\.'
Require ($treeAt -lt $hashAt -and $hashAt -lt $loadAt -and $loadAt -lt $coreTypeAt) 'helper verifies the tree, then hashes the Core bytes, then loads those bytes, then uses Core'
Require ((Index-Of 'PcNinja-Issue29-Kit') -lt $treeAt) 'helper refuses to run outside the protected kit path'
$helperText=[IO.File]::ReadAllText($helper)
Require ($helperText -notmatch '(?i)Add-Type|LoadFrom|LoadFile') 'helper never loads Core by path'
Require (@([regex]::Matches($helperText,'\[Reflection\.Assembly\]::Load\(')).Count -eq 1) 'helper loads exactly one assembly, from verified bytes'
foreach($path in @($helper,$verifier,$readme,$build)) {Require ([IO.File]::ReadAllText($path) -notmatch '(?i)C:\\WinTool-Issue29') ('no writable root-level kit path: '+$path)}
$invoke=(Get-Definition $verifierAst 'Invoke-Issue29Kit').Extent.Text
Require ($invoke.IndexOf('Install-Issue29Kit') -lt $invoke.IndexOf('Test-Issue29KitTree') -and $invoke.IndexOf('Test-Issue29KitTree') -lt $invoke.IndexOf('powershell.exe')) 'verifier extracts, then verifies, then starts the helper'
$install=(Get-Definition $verifierAst 'Install-Issue29Kit').Extent.Text
Require ($install.IndexOf('Get-Issue29Sha256Stream') -lt $install.IndexOf('ZipArchive') -and $install.IndexOf('Archive omits') -lt $install.IndexOf('New-Issue29ProtectedDirectory')) 'archive digest and entry list are checked before anything is created'

# --- B1 pins: four shipped files in the manifest, the plain EXE pinned separately ---
$pins=Get-Issue29ShippedPins
$plain='E957696C233A2D6FCA3CBE7465C3D1046D8CA753083088D3A2910DEBA0937530'
Require ($pins.Count -eq 4 -and $plain -notin @($pins.Values)) 'four shipped pins, distinct from the plain build input'
Require (($helperText -split [regex]::Escape("`$PlainInstalledSha256='"+$plain+"'")).Count -eq 2) 'helper hard-codes the plain EXE digest once'
Require (@([regex]::Matches($helperText,'Assert-Hash \$installed \$PlainInstalledSha256')).Count -eq 3) 'installed plain EXE pinned after update, in StandardUser and in Finish'
Require ($helperText -notmatch 'candidate\.PlainSha256') 'Candidate.json cannot authorize the installed EXE'
foreach($name in $pins.Keys) {Require ($name -cin (Get-Issue29KitInventory)) ('pinned file is in the inventory: '+$name)}

# --- Manifest parsing ---
$inventory=@('A.txt','Sub/B.txt')
$hashA='a'*64;$hashB='b'*64
$good="$hashA  A.txt`r`n$hashB  Sub/B.txt`r`n"
$parsed=Read-Issue29Manifest $good $inventory
Require ($parsed['A.txt'] -ceq $hashA.ToUpperInvariant() -and $parsed.Count -eq 2) 'valid manifest parsed'
foreach($bad in @(
    "$hashA  A.txt`n$hashB  Sub/B.txt`n",
    "$hashA  A.txt`r`n$hashB  Sub/B.txt",
    "$hashA  A.txt`r`n",
    "$hashA  A.txt`r`n$hashB  Sub/B.txt`r`n$hashB  Sub/B.txt`r`n",
    "$hashA  A.txt`r`n$hashB  Sub/B.txt`r`n$hashB  Extra.txt`r`n",
    "$hashA  A.txt`r`n$hashB  ../Sub/B.txt`r`n",
    "$hashA  A.txt`r`n$hashB  Sub\B.txt`r`n",
    "$hashA  A.txt`r`n$hashB  C:/Sub/B.txt`r`n",
    "$hashA  A.txt`r`n$($hashB.ToUpperInvariant())  Sub/B.txt`r`n",
    "$hashA A.txt`r`n$hashB  Sub/B.txt`r`n",
    "$hashA  A.txt`r`n`r`n$hashB  Sub/B.txt`r`n")) {Reject {Read-Issue29Manifest $bad $inventory} ('manifest '+$bad)}

# --- ACL rule: only Administrators, SYSTEM or TrustedInstaller may own or write ---
function Sddl([string]$text) {$security=New-Object Security.AccessControl.DirectorySecurity;$security.SetSecurityDescriptorSddlForm($text);return $security}
$safe='(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)(A;OICI;0x1200a9;;;BU)'
Require (Test-Issue29SafeAcl (Sddl ('O:BAG:SYD:PAI'+$safe)) $true) 'protected admin-only ACL accepted'
Require (Test-Issue29SafeAcl (Sddl ('O:S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464G:SYD:PAI'+$safe)) $true) 'TrustedInstaller owner accepted'
Require (Test-Issue29SafeAcl (Sddl ('O:SYG:SYD:AI'+$safe+'(D;;FA;;;WD)')) $false) 'inherited admin-only child with a deny ACE accepted'
Reject {if(-not (Test-Issue29SafeAcl (Sddl ('O:BAG:SYD:AI'+$safe)) $true)) {throw 'x'}} 'unprotected root'
foreach($ace in @('(A;OICI;0x1301bf;;;BU)','(A;;0x2;;;AU)','(A;;0x4;;;BU)','(A;OICIIO;FA;;;CO)','(A;;GW;;;WD)','(A;;GA;;;BU)','(A;;WD;;;BU)','(A;;WO;;;BU)','(A;;SD;;;BU)','(A;;0x40;;;IU)','(A;;0x100;;;S-1-5-21-1-2-3-1001)')) {
    Reject {if(-not (Test-Issue29SafeAcl (Sddl ('O:BAG:SYD:PAI'+$safe+$ace)) $false)) {throw 'x'}} ('write ACE '+$ace)
}
foreach($owner in @('S-1-5-21-1-2-3-1001','BU','WD','CO')) {Reject {if(-not (Test-Issue29SafeAcl (Sddl ('O:'+$owner+'G:SYD:PAI'+$safe)) $false)) {throw 'x'}} ('owner '+$owner)}

# --- Tree checks on a temporary kit: tampered, extra, missing, redirected and unsafe inputs ---
$temp=Join-Path ([IO.Path]::GetTempPath()) ('Issue29-Contract-'+[Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temp | Out-Null
function Write-FakeKit([string]$root) {
    New-Item -ItemType Directory -Path (Join-Path $root 'Sub') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $root 'A.txt'),'alpha')
    [IO.File]::WriteAllText((Join-Path $root 'Sub\B.txt'),'beta')
    $lines=@('A.txt','Sub/B.txt' | ForEach-Object {(Get-FileHash -LiteralPath (Join-Path $root $_.Replace('/','\')) -Algorithm SHA256).Hash.ToLowerInvariant()+'  '+$_})
    [IO.File]::WriteAllText((Join-Path $root 'SHA256SUMS.txt'),(($lines -join "`r`n")+"`r`n"),(New-Object Text.ASCIIEncoding))
    return (Get-Issue29Sha256 ([IO.File]::ReadAllBytes((Join-Path $root 'SHA256SUMS.txt'))))
}
$kit=Join-Path $temp 'Plain'
$digest=Write-FakeKit $kit
$fakePins=@{'Sub/B.txt'=(Get-FileHash -LiteralPath (Join-Path $kit 'Sub\B.txt') -Algorithm SHA256).Hash}
$items=Get-Issue29KitItems $kit
Assert-Issue29Inventory $kit $items $inventory;Pass
Assert-Issue29KitContent $kit $digest $inventory $fakePins;Pass
Reject {Assert-Issue29KitContent $kit ('0'*64) $inventory $fakePins} 'manifest digest differs from the supplied digest'
Reject {Assert-Issue29KitContent $kit 'not-a-digest' $inventory $fakePins} 'malformed supplied digest'
Reject {Assert-Issue29KitContent $kit $digest $inventory @{'Sub/B.txt'=('0'*64)}} 'manifest disagrees with a reviewed pin'
Reject {Assert-Issue29KitAcl $kit $items} 'user-owned, inheritable temporary folder treated as protected'
[IO.File]::WriteAllText((Join-Path $kit 'Extra.txt'),'x')
Reject {Assert-Issue29Inventory $kit (Get-Issue29KitItems $kit) $inventory} 'unexpected file'
Remove-Item -LiteralPath (Join-Path $kit 'Extra.txt')
New-Item -ItemType Directory -Path (Join-Path $kit 'Other') | Out-Null
Reject {Assert-Issue29Inventory $kit (Get-Issue29KitItems $kit) $inventory} 'unexpected folder'
Remove-Item -LiteralPath (Join-Path $kit 'Other')
Rename-Item -LiteralPath (Join-Path $kit 'A.txt') -NewName 'a.txt'
Reject {Assert-Issue29Inventory $kit (Get-Issue29KitItems $kit) $inventory} 'case-changed file name'
Rename-Item -LiteralPath (Join-Path $kit 'a.txt') -NewName 'A.txt'
[IO.File]::WriteAllText((Join-Path $kit 'Sub\B.txt'),'tampered')
Reject {Assert-Issue29KitContent $kit $digest $inventory $fakePins} 'tampered file'
Remove-Item -LiteralPath (Join-Path $kit 'Sub\B.txt')
Reject {Assert-Issue29Inventory $kit (Get-Issue29KitItems $kit) $inventory} 'missing file'
$redirected=Join-Path $temp 'Redirected'
$null=Write-FakeKit $redirected
& cmd.exe /c mklink /J (Join-Path $redirected 'Link') (Join-Path $redirected 'Sub') | Out-Null
if($LASTEXITCODE -ne 0) {throw 'Could not create the junction fixture.'}
Reject {Get-Issue29KitItems $redirected} 'junction inside the kit'
& cmd.exe /c mklink /J (Join-Path $temp 'RootLink') $kit | Out-Null
Reject {Get-Issue29KitItems (Join-Path $temp 'RootLink')} 'redirected kit root'

# --- Archive extraction: digest first, exact entry list, no adoption ---
Add-Type -AssemblyName System.IO.Compression
function New-TestZip([string]$path,[string[]]$names) {
    $stream=[IO.File]::Open($path,'CreateNew','ReadWrite','None')
    try {
        $zip=New-Object IO.Compression.ZipArchive($stream,[IO.Compression.ZipArchiveMode]::Create,$true)
        try {foreach($name in $names) {$writer=New-Object IO.StreamWriter($zip.CreateEntry($name).Open());try {$writer.Write('entry '+$name)} finally {$writer.Dispose()}}} finally {$zip.Dispose()}
    } finally {$stream.Dispose()}
    return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
}
$zipCase=0
foreach($names in @(@('A.txt','Sub/B.txt','SHA256SUMS.txt','Extra.txt'),@('A.txt','Sub/B.txt','SHA256SUMS.txt','../Escape.txt'),
    @('A.txt','SHA256SUMS.txt'),@('A.txt','Sub/B.txt','SHA256SUMS.txt','A.txt'),@('A.txt','Sub\B.txt','SHA256SUMS.txt'),@('A.txt','Other/','Sub/B.txt','SHA256SUMS.txt'))) {
    $zipCase++;$zipPath=Join-Path $temp ('bad'+$zipCase+'.zip');$zipHash=New-TestZip $zipPath $names
    $target=Join-Path $temp ('Extract'+$zipCase)
    Reject {Install-Issue29Kit $zipPath $zipHash $target $inventory} ('archive entries '+($names -join ','))
    Require (-not (Test-Path -LiteralPath $target)) 'rejected archive created nothing'
}
$goodZip=Join-Path $temp 'good.zip';$goodHash=New-TestZip $goodZip @('A.txt','Sub/','Sub/B.txt','SHA256SUMS.txt')
Reject {Install-Issue29Kit $goodZip ('0'*64) (Join-Path $temp 'WrongDigest') $inventory} 'archive digest mismatch'
Require (-not (Test-Path -LiteralPath (Join-Path $temp 'WrongDigest'))) 'digest mismatch created nothing'
Reject {Install-Issue29Kit $goodZip '' (Join-Path $temp 'NoDigest') $inventory} 'missing archive digest'
New-Item -ItemType Directory -Path (Join-Path $temp 'Existing') | Out-Null
Reject {Install-Issue29Kit $goodZip $goodHash (Join-Path $temp 'Existing') $inventory} 'existing destination adopted'
Require (@(Get-ChildItem -LiteralPath (Join-Path $temp 'Existing')).Count -eq 0) 'existing destination left untouched'
$elevated=([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$aclNote='ACL-positive extraction cases ran elevated'
if($elevated) {
    # End to end on a fake kit: protected from creation, verified, then tampered permissions and contents fail.
    $source=Join-Path $temp 'Source';$sourceDigest=Write-FakeKit $source
    $fakeZip=Join-Path $temp 'fake.zip'
    $stream=[IO.File]::Open($fakeZip,'CreateNew','ReadWrite','None')
    try {
        $zip=New-Object IO.Compression.ZipArchive($stream,[IO.Compression.ZipArchiveMode]::Create,$true)
        try {foreach($name in @('A.txt','Sub/B.txt','SHA256SUMS.txt')) {$entry=$zip.CreateEntry($name).Open();try {$bytes=[IO.File]::ReadAllBytes((Join-Path $source $name.Replace('/','\')));$entry.Write($bytes,0,$bytes.Length)} finally {$entry.Dispose()}}} finally {$zip.Dispose()}
    } finally {$stream.Dispose()}
    $protected=Join-Path $temp 'Protected'
    Install-Issue29Kit $fakeZip (Get-FileHash -LiteralPath $fakeZip -Algorithm SHA256).Hash $protected $inventory;Pass
    Test-Issue29KitTree $protected $sourceDigest $inventory $fakePins;Pass
    $acl=Get-Acl -LiteralPath (Join-Path $protected 'A.txt')
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')),'Modify','Allow')))
    Set-Acl -LiteralPath (Join-Path $protected 'A.txt') -AclObject $acl
    Reject {Test-Issue29KitTree $protected $sourceDigest $inventory $fakePins} 'Users Modify on a kit file'
    $acl.RemoveAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')),'Modify','Allow'))) | Out-Null
    Set-Acl -LiteralPath (Join-Path $protected 'A.txt') -AclObject $acl
    Test-Issue29KitTree $protected $sourceDigest $inventory $fakePins;Pass
    [IO.File]::AppendAllText((Join-Path $protected 'A.txt'),'!')
    Reject {Test-Issue29KitTree $protected $sourceDigest $inventory $fakePins} 'admin-tampered kit file'
} else {$aclNote='ACL-positive extraction cases NOT RUN: runner is not elevated'}

# --- Session, user proof and fixture contracts ---
Assert-RootPath 'C:\Program Files\PcNinja-Issue29-0123456789abcdef0123456789abcdef' 'C:\Program Files';Pass
foreach($path in @('C:\Program Files\PcNinja-Issue29-bad','C:\Other\PcNinja-Issue29-0123456789abcdef0123456789abcdef','C:\Program Files\Other\PcNinja-Issue29-0123456789abcdef0123456789abcdef','C:\Program Files\PcNinja-Issue29-Kit','C:\Program Files\PcNinja-Issue29-State')) {Reject {Assert-RootPath $path 'C:\Program Files'} ('lab root '+$path)}
# --- R3: standard-user proof needs token evidence without Administrators, deny-only included ---
$proof=[pscustomobject]@{RunId='run';UserSid='sid';IsAdministrator=$false;AdministratorsInToken=$false;TokenGroupCount=12;UnsafeWritable=$true;ProtectedWritable=$false;Result='PASS'}
Assert-UserProof $proof 'run' 'sid';Pass
Assert-UserProof ($proof | ConvertTo-Json | ConvertFrom-Json) 'run' 'sid';Pass
foreach($field in @('RunId','UserSid','IsAdministrator','AdministratorsInToken','UnsafeWritable','ProtectedWritable','Result')) {
    $saved=$proof.$field
    $proof.$field=if($saved -is [bool]) {-not $saved} else {'wrong'}
    Reject {Assert-UserProof $proof 'run' 'sid'} ('proof field '+$field)
    $proof.$field=$saved
}
foreach($value in @(0,$null,'none')) {$proof.TokenGroupCount=$value;Reject {Assert-UserProof $proof 'run' 'sid'} ('token group count '+$value)}
$proof.TokenGroupCount=12
$proof.AdministratorsInToken='False';Reject {Assert-UserProof $proof 'run' 'sid'} 'token flag must be a real boolean';$proof.AdministratorsInToken=$false
$legacy=[pscustomobject]@{RunId='run';UserSid='sid';IsAdministrator=$false;UnsafeWritable=$true;ProtectedWritable=$false;Result='PASS'}
Reject {Assert-UserProof $legacy 'run' 'sid'} 'proof without token evidence'
$csv=@('"Everyone","Well-known group","S-1-1-0","Mandatory group, Enabled by default, Enabled group"','"BUILTIN\Users","Alias","S-1-5-32-545","Mandatory group, Enabled by default, Enabled group"')
$rows=@($csv | ConvertFrom-Csv -Header 'Name','Type','Sid','Attributes')
Require (Test-TokenWithoutAdministrators $rows) 'standard token accepted'
$denyOnly=@(($csv+'"BUILTIN\Administrators","Alias","S-1-5-32-544","Group used for deny only"') | ConvertFrom-Csv -Header 'Name','Type','Sid','Attributes')
Require (-not (Test-TokenWithoutAdministrators $denyOnly)) 'UAC-filtered (deny-only) administrator rejected'
$enabled=@(($csv+'"BUILTIN\Administrators","Alias","S-1-5-32-544","Mandatory group, Enabled by default, Enabled group, Group owner"') | ConvertFrom-Csv -Header 'Name','Type','Sid','Attributes')
Require (-not (Test-TokenWithoutAdministrators $enabled)) 'administrator token rejected'
Reject {Test-TokenWithoutAdministrators @()} 'no token evidence'
Reject {Test-TokenWithoutAdministrators @($null)} 'null token evidence'
Reject {Test-TokenWithoutAdministrators @($rows[1])} 'token evidence without Everyone'
$helperText=[IO.File]::ReadAllText($helper)
Require ($helperText -match 'whoami\.exe''\) /groups /fo csv /nh' -and $helperText -match 'AdministratorsInToken=\(-not \$adminFree\)') 'StandardUser records whoami token groups in the proof'

# --- R2: positive 1.0.4 evidence and launch-specific installer signals ---
$launcher=4242;$installedPath='C:\Program Files\PcNinja\WinTool\WinTool-by-PcNinja.exe'
function P([string]$name,[int]$id,[int]$parent,[string]$path,[string]$line) {[pscustomobject]@{Name=$name;ProcessId=$id;ParentProcessId=$parent;ExecutablePath=$path;CommandLine=$line}}
$own=P 'WinTool-by-PcNinja.exe' 5000 $launcher $installedPath ('"'+$installedPath+'"')
Assert-InstalledLaunch @($own) $installedPath $launcher;Pass
Reject {Assert-InstalledLaunch @() $installedPath $launcher} 'no installed process'
Reject {Assert-InstalledLaunch @((P 'WinTool-by-PcNinja.exe' 5000 999 $installedPath '')) $installedPath $launcher} 'installed process from another parent'
Reject {Assert-InstalledLaunch @((P 'WinTool-by-PcNinja.exe' 5000 $launcher 'C:\Users\Public\WinTool-by-PcNinja.exe' '')) $installedPath $launcher} 'other copy started'
Reject {Assert-InstalledLaunch @($own,(P 'WinTool-by-PcNinja.exe' 5001 $launcher $installedPath '')) $installedPath $launcher} 'two installed processes'
Require (@(Find-InstallerSignals @('WinTool-Install-a') @('WinTool-Install-a') @($own,(P 'msiexec.exe' 77 4 'C:\Windows\System32\msiexec.exe' 'msiexec.exe /V')) $launcher).Count -eq 0) 'unrelated Windows Installer work ignored'
Require (@(Find-InstallerSignals @() @('WinTool-Install-b') @() $launcher).Count -eq 1) 'new extracted installer folder flagged'
Require (@(Find-InstallerSignals @() @() @((P 'msiexec.exe' 77 $launcher '' 'msiexec /i x.msi')) $launcher).Count -eq 1) 'msiexec child of the launch flagged'
Require (@(Find-InstallerSignals @() @() @((P 'msiexec.exe' 77 4 '' 'msiexec /i "C:\Temp\WinTool-Install-c\WinTool.msi"')) $launcher).Count -eq 1) 'msiexec on an extracted folder flagged'
$olderNo=(Get-Definition $helperAst 'Observe-OlderNo').Extent.Text
Require ($olderNo.IndexOf('Require-Yes') -lt $olderNo.IndexOf('Assert-InstalledLaunch') -and $olderNo.IndexOf('Assert-InstalledLaunch') -lt $olderNo.IndexOf('Close the installed') -and $olderNo.IndexOf('Find-InstallerSignals') -lt $olderNo.IndexOf('Close the installed')) 'older-no captures the open 1.0.4 process and installer signals before it is closed'
Require ($helperText -match '(?m)^\s+Observe-OlderNo\r?$' -and $helperText -notmatch "Observe-Product 'older-no'") 'older-no no longer rests on exit 0 alone'
Require ((Get-Definition $helperAst 'Fixture-Case').Extent.Text -match 'Assert-NoInstallerSignals') 'every fixture case checks launch-specific installer signals'

# --- R1: fixture names, variants and Finish coverage ---
foreach($pair in @(@('UnsafeOlder','OLDER'),@('UnsafeSame','SAME'),@('UnsafeNewer','NEWER'),@('ProtectedNewer','NEWER'),@('Failure','SAME'),@('Changing','OLDER'),
    @('ProtectedInconsistent','INCONSISTENT'),@('ProtectedVersionless','VERSIONLESS'),@('Missing','MISSING'))) {
    Require ((Fixture-Variant $pair[0]) -ceq $pair[1]) ('fixture variant '+$pair[0])
}
foreach($name in @('Unknown','missing','UnsafeMissing')) {Reject {Fixture-Variant $name} ('unknown fixture '+$name)}
Require ($helperText -match "FixtureNames=@\('UnsafeOlder','UnsafeSame','UnsafeNewer','ProtectedNewer','Failure','Changing','ProtectedInconsistent','ProtectedVersionless','Missing'\)") 'session lists every fixture'
Require ($helperText -match "foreach\(\`$name in @\('ProtectedInconsistent','ProtectedVersionless'\)\)" -and $helperText -match "foreach\(\`$flag in @\('','--portable','--portable-chosen'\)\) \{Fixture-Case \`$name \`$flag 6 " -and
    $helperText -match "Fixture-Case \`$name '' 6 '[^']+' \`$true") 'versionless and inconsistent each expect exit 6 for normal, portable, portable-chosen and restart intent'
Require ($helperText -match "Fixture-Case 'Missing' '' 0 ") 'missing registered file reaches the chooser and Cancel returns 0'
Require ((Get-Definition $helperAst 'Assert-Fixture').Extent.Text -match "-ceq 'MISSING'") 'missing fixture is checked as an empty protected folder'

# --- R4: builder provenance from a clean checkout, with repository line-ending rules ---
$repo=Join-Path $temp 'Repo';New-Item -ItemType Directory -Path $repo | Out-Null
& git -C $repo init -q;if($LASTEXITCODE -ne 0) {throw 'git init failed.'}
[IO.File]::WriteAllText((Join-Path $repo '.gitattributes'),"*.ps1 text eol=crlf`n*.md text eol=lf`n")
[IO.File]::WriteAllText((Join-Path $repo 'tool.ps1'),"Write-Host 'a'`r`nWrite-Host 'b'`r`n")
[IO.File]::WriteAllText((Join-Path $repo 'doc.md'),"# doc`n")
& git -C $repo add -A;& git -C $repo -c user.name=contract -c user.email=contract@example.invalid -c commit.gpgsign=false commit -q -m fixture
if($LASTEXITCODE -ne 0) {throw 'git commit failed.'}
$copyDir=Join-Path $temp 'Copies';New-Item -ItemType Directory -Path $copyDir | Out-Null
Copy-Item -LiteralPath (Join-Path $repo 'tool.ps1') -Destination (Join-Path $copyDir 'tool.ps1')
Copy-Item -LiteralPath (Join-Path $repo 'doc.md') -Destination (Join-Path $copyDir 'README.txt')
$copies=@([pscustomobject]@{Repo='tool.ps1';Copy=(Join-Path $copyDir 'tool.ps1')},[pscustomobject]@{Repo='doc.md';Copy=(Join-Path $copyDir 'README.txt')})
$pinned=Assert-Issue29Provenance $repo $copies
Require ($pinned -ceq [string](& git -C $repo rev-parse HEAD)) 'clean checkout pins HEAD'
[IO.File]::WriteAllText((Join-Path $copyDir 'tool.ps1'),"Write-Host 'a'`nWrite-Host 'b'`n")
$null=Assert-Issue29Provenance $repo $copies;Pass
[IO.File]::WriteAllText((Join-Path $copyDir 'tool.ps1'),"Write-Host 'a'`r`nWrite-Host 'c'`r`n")
Reject {Assert-Issue29Provenance $repo $copies} 'copied helper differs from HEAD'
Copy-Item -LiteralPath (Join-Path $repo 'tool.ps1') -Destination (Join-Path $copyDir 'tool.ps1') -Force
Reject {Assert-Issue29Provenance $repo @([pscustomobject]@{Repo='untracked.ps1';Copy=(Join-Path $copyDir 'tool.ps1')})} 'copy of an untracked path'
[IO.File]::WriteAllText((Join-Path $repo 'new.txt'),'x')
Reject {Assert-Issue29Provenance $repo $copies} 'untracked file in the checkout'
Remove-Item -LiteralPath (Join-Path $repo 'new.txt')
[IO.File]::AppendAllText((Join-Path $repo 'doc.md'),"more`n")
Reject {Assert-Issue29Provenance $repo $copies} 'modified tracked file in the checkout'
$builderText=[IO.File]::ReadAllText($build)
Require ($builderText -match "head=Assert-Issue29Provenance \`$repo" -and @([regex]::Matches($builderText,'rev-parse HEAD')).Count -eq 1) 'builder pins HelperHead only through the provenance check'

# --- R5: lease wording ---
$readmeText=[IO.File]::ReadAllText($readme)
Require ($readmeText -notmatch 'no lease is held during product launches' -and $readmeText -match 'Update dialog is already open') 'README describes the changed-trust lease exception'

# --- Fixture PE metadata, including the two invalid-metadata fixtures. Compiled, never invoked. ---
$compiler=Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$stub=Join-Path $PSScriptRoot '..\fixtures\Issue29-InstalledStub.cs'
$pe=Join-Path $temp 'PE';New-Item -ItemType Directory -Path $pe | Out-Null
foreach($variant in @('OLDER','SAME','NEWER','INCONSISTENT','VERSIONLESS')) {
    Build-Issue29Fixture $compiler $stub $variant (Join-Path $pe ($variant+'.exe')) $pe;Pass
}
$inconsistent=(Get-Item -LiteralPath (Join-Path $pe 'INCONSISTENT.exe')).VersionInfo
Require ($inconsistent.ProductVersion -ceq '1.0.4' -and $inconsistent.FileVersion -ceq '1.0.5.9000' -and $inconsistent.ProductName -like '*TEST FIXTURE*') 'inconsistent fixture: readable, product 1.0.4 with file 1.0.5.9000'
$versionless=(Get-Item -LiteralPath (Join-Path $pe 'VERSIONLESS.exe')).VersionInfo
Require ([string]::IsNullOrEmpty($versionless.ProductVersion) -and [string]::IsNullOrEmpty($versionless.FileVersion)) 'versionless fixture has no version resource'
Reject {Build-Issue29Fixture $compiler $stub 'MISSING' (Join-Path $pe 'MISSING.exe') $pe} 'unknown fixture variant'
Require (@(Get-ChildItem -LiteralPath $temp -Recurse -Filter 'executed.marker' -File).Count -eq 0) 'no fixture executed'
Write-Host ('Issue29 helper contracts PASS: '+$count+' cases. '+$aclNote+'. No registry, product Main, kit phase or fixture entry point invoked. Temporary folder: '+$temp)

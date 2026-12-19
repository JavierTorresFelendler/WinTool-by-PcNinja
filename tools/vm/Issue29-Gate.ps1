[CmdletBinding()]
param(
    [ValidateSet('Install','Run')][string]$Action,
    [ValidateSet('Prepare','StandardUser','Finish','Recover')][string]$Phase,
    [string]$ZipPath,
    [string]$ZipSha256,
    [string]$ManifestSha256,
    [string]$GateSha256,
    [switch]$ConfirmDisposableVM,
    [switch]$ConfirmReviewedKit,
    [string]$SnapshotLabel,
    [string]$StandardUserName
)
# Issue #29 kit gate (B1). It is the trust anchor and is delivered BESIDE the kit ZIP, never inside it.
# It is never run from where it was delivered. The reviewed bootstrap in ISSUE-29-KIT.md reads it once,
# compares those bytes with the published GateSha256 before any gate code runs, writes the same bytes
# into a new admin-only Program Files folder, and starts that copy. The gate then:
#   Install: re-checks its own copy and GateSha256, hashes the ZIP bytes, extracts exactly the expected entries from those same bytes into a
#            fresh folder under Program Files that is protected from creation, and verifies it.
#   Run:     re-verifies the protected copy (ownership, ACLs, no links, exact file set, manifest digest,
#            product pins) immediately before every phase, then starts the helper from that copy.
# No kit code runs before these checks pass. The gate changes nothing outside its own new folder.
$ErrorActionPreference='Stop'
Set-StrictMode -Version 2

$script:AdminSid='S-1-5-32-544'
$script:SystemSid='S-1-5-18'
$script:UsersSid='S-1-5-32-545'
$script:RootPattern='^PcNinja-Issue29-Kit-[0-9a-f]{32}$'
$script:BootPattern='^PcNinja-Issue29-Boot-[0-9a-f]{32}$'
$script:RootFolders=@('Evidence','Gate','Kit','State')
$script:GateName='Issue29-Gate.ps1'
# Every file the kit may contain. Anything else, or anything missing, is refused.
$script:KitFiles=@(
    'Baseline/WinTool-by-PcNinja.msi','Candidate.json','Candidate/WinTool-by-PcNinja.exe','Candidate/WinTool-by-PcNinja.msi',
    'Fixtures/INCONSISTENT.exe','Fixtures/InstalledStub.cs','Fixtures/NEWER.exe','Fixtures/OLDER.exe','Fixtures/SAME.exe','Fixtures/VERSIONLESS.exe',
    'Issue29-Launch.ps1','Library/WinTool.Core.dll','README.txt','SHA256SUMS.txt')
# The four shipped product files (run 50534722449 and the published 1.0.4 MSI). The installed plain EXE
# is a separate build input; it is not in the kit and the helper pins it on its own.
$script:ProductPins=@{
    'Candidate/WinTool-by-PcNinja.exe'='42EACB2D2A553161F0D7F65B3F9C6BE601581698BB591E70B51B008D3A1BF18E'
    'Candidate/WinTool-by-PcNinja.msi'='C19923D1A177358E0BD4DF32214EB7771B0908C47D1FD9E6C8D558D08C8EEBFE'
    'Baseline/WinTool-by-PcNinja.msi'='DAFB39CAE766E6BD63B9BD8625FB44C15B6999BC9554A17858F770606F049D3D'
    'Library/WinTool.Core.dll'='C3B28E2EBDDFD6C4928DA8026F8281F8491272EB5A01A282E236CBE028E09D9F'
}
# Rights that let a principal change content, links, attributes, permissions or ownership.
$script:WriteMask=[int64](2+4+16+64+256+65536+262144+524288+0x10000000+0x40000000)
$script:MaxEntryBytes=[int64]32MB
$script:MaxKitBytes=[int64]96MB

function Assert-Sha256Text([string]$value,[string]$label) {
    if($value -notmatch '^[0-9A-Fa-f]{64}$') {throw ($label+' must be a 64-character SHA-256 value from the reviewed pull request.')}
    return $value.ToUpperInvariant()
}
function Get-BytesSha256([byte[]]$bytes) {
    $sha=[Security.Cryptography.SHA256]::Create()
    try {return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-','')} finally {$sha.Dispose()}
}
function Test-Elevated {
    $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Resolve-KitPath([string]$root,[string]$relative) {
    if([IO.Path]::IsPathRooted($relative)) {throw 'Absolute kit path rejected.'}
    $base=[IO.Path]::GetFullPath($root).TrimEnd('\')+'\'
    $full=[IO.Path]::GetFullPath((Join-Path $root $relative))
    if(-not $full.StartsWith($base,[StringComparison]::OrdinalIgnoreCase)) {throw 'Kit path escaped its folder.'}
    return $full
}
function Assert-EntryName([string]$name,[string[]]$expected) {
    if($name -cnotmatch '^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$' -or $name -match '(^|/)\.{1,2}(/|$)') {throw ('Unsafe archive entry: '+$name)}
    if($expected -cnotcontains $name) {throw ('Unexpected archive entry: '+$name)}
}
function Assert-ProtectedItem([string]$path,[bool]$requireProtectedDacl,[bool]$checkOwner=$true) {
    $item=Get-Item -LiteralPath $path -Force
    if(($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {throw ('Link or reparse point refused: '+$path)}
    $acl=Get-Acl -LiteralPath $path
    $owner=$acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    if($checkOwner -and $owner -cne $script:AdminSid -and $owner -cne $script:SystemSid) {throw ('Owner is not Administrators or SYSTEM: '+$path)}
    if($requireProtectedDacl -and -not $acl.AreAccessRulesProtected) {throw ('Inherited permissions refused on the kit root: '+$path)}
    foreach($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
        if($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) {continue}
        $sid=$rule.IdentityReference.Value
        if($sid -ceq $script:AdminSid -or $sid -ceq $script:SystemSid) {continue}
        if(([int64]$rule.FileSystemRights -band $script:WriteMask) -ne 0) {throw ('A non-administrator can change '+$path+' ('+$sid+').')}
    }
}
function Get-TreeEntries([string]$root) {
    # Walk without following links: every reparse point is refused before it could be entered.
    $files=New-Object 'Collections.Generic.List[string]';$dirs=New-Object 'Collections.Generic.List[string]'
    $queue=New-Object 'Collections.Generic.Queue[string]';$queue.Enqueue($root)
    while($queue.Count) {
        $directory=$queue.Dequeue();$dirs.Add($directory)
        if($dirs.Count -gt 200) {throw 'Too many folders in the kit tree.'}
        foreach($entry in [IO.Directory]::GetFileSystemEntries($directory)) {
            $attributes=[IO.File]::GetAttributes($entry)
            if(($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {throw ('Link or reparse point refused: '+$entry)}
            if(($attributes -band [IO.FileAttributes]::Directory) -ne 0) {$queue.Enqueue($entry)} else {$files.Add($entry)}
            if($files.Count -gt 5000) {throw 'Too many files in the kit tree.'}
        }
    }
    return [pscustomobject]@{Directories=$dirs.ToArray();Files=$files.ToArray()}
}
function Read-ManifestEntries([byte[]]$manifestBytes,[string[]]$expected,[hashtable]$pins) {
    $listed=@{}
    foreach($line in ([Text.Encoding]::ASCII.GetString($manifestBytes) -split "`r?`n")) {
        if($line -eq '') {continue}
        if($line -cnotmatch '^([0-9a-fA-F]{64})  ([A-Za-z0-9_./-]+)$') {throw 'Invalid manifest line.'}
        $name=$Matches[2];$hash=$Matches[1].ToUpperInvariant()
        if($listed.ContainsKey($name)) {throw ('Duplicate manifest entry: '+$name)}
        $listed[$name]=$hash
    }
    $covered=@($expected | Where-Object {$_ -cne 'SHA256SUMS.txt'} | Sort-Object)
    if((@($listed.Keys | Sort-Object) -join '|') -cne ($covered -join '|')) {throw 'The manifest does not list exactly the kit files.'}
    foreach($name in $pins.Keys) {
        if($listed[$name] -cne $pins[$name].ToUpperInvariant()) {throw ('Product pin mismatch: '+$name)}
    }
    return $listed
}
function Assert-KitRoot([string]$root,[string]$programFiles) {
    $full=[IO.Path]::GetFullPath($root).TrimEnd('\')
    $parent=[IO.Path]::GetFullPath($programFiles).TrimEnd('\')
    if([IO.Path]::GetFileName($full) -cnotmatch $script:RootPattern -or [IO.Path]::GetDirectoryName($full) -ine $parent) {throw 'The kit root must be a gate-created PcNinja-Issue29-Kit-<id> folder directly under Program Files.'}
    if(([IO.File]::GetAttributes($parent) -band [IO.FileAttributes]::ReparsePoint) -ne 0) {throw 'Program Files is a link; refused.'}
    return $full
}
function Assert-KitTree([string]$root,[string]$manifestSha256,[string[]]$expected,[hashtable]$pins,[string]$programFiles) {
    $root=Assert-KitRoot $root $programFiles
    $manifestSha256=Assert-Sha256Text $manifestSha256 'ManifestSha256'
    Assert-ProtectedItem $root $true
    $top=@([IO.Directory]::GetFileSystemEntries($root) | ForEach-Object {[IO.Path]::GetFileName($_)} | Sort-Object)
    if(($top -join '|') -cne (($script:RootFolders | Sort-Object) -join '|')) {throw 'The kit root holds unexpected or missing items.'}
    foreach($name in $script:RootFolders) {
        $tree=Get-TreeEntries (Join-Path $root $name)
        # Evidence is written by elevated helper phases, so its items may be owned by the administrator
        # account rather than the group. Only administrators can create there; links and writable ACEs
        # are still refused, and the gate never executes evidence.
        foreach($path in @($tree.Directories)+@($tree.Files)) {Assert-ProtectedItem $path $false ($name -ne 'Evidence')}
        if($name -eq 'Gate' -and (@($tree.Files | ForEach-Object {[IO.Path]::GetFileName($_)}) -join '|') -cne $script:GateName) {throw 'The Gate folder must hold only the gate.'}
    }
    $kit=Join-Path $root 'Kit'
    $actual=@((Get-TreeEntries $kit).Files | ForEach-Object {$_.Substring($kit.Length+1).Replace('\','/')} | Sort-Object)
    if(($actual -join '|') -cne (($expected | Sort-Object) -join '|')) {throw 'The kit holds unexpected or missing files.'}
    # Hash the manifest bytes once and parse those same bytes.
    $manifestBytes=[IO.File]::ReadAllBytes((Join-Path $kit 'SHA256SUMS.txt'))
    if((Get-BytesSha256 $manifestBytes) -cne $manifestSha256) {throw 'SHA256SUMS.txt does not match the separately supplied manifest digest.'}
    $listed=Read-ManifestEntries $manifestBytes $expected $pins
    foreach($name in $listed.Keys) {
        $hash=(Get-FileHash -Algorithm SHA256 -LiteralPath (Resolve-KitPath $kit $name)).Hash
        if($hash -cne $listed[$name]) {throw ('Kit file does not match the manifest: '+$name)}
    }
    return $root
}
function New-ProtectedDirectory([string]$path) {
    if(Test-Path -LiteralPath $path) {throw 'The new kit folder already exists; nothing was adopted.'}
    $admins=New-Object Security.Principal.SecurityIdentifier($script:AdminSid)
    $security=New-Object Security.AccessControl.DirectorySecurity
    $security.SetOwner($admins);$security.SetAccessRuleProtection($true,$false)
    foreach($sid in @($script:AdminSid,$script:SystemSid)) {
        $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier($sid)),'FullControl','ContainerInherit,ObjectInherit','None','Allow')))
    }
    $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier($script:UsersSid)),'ReadAndExecute','ContainerInherit,ObjectInherit','None','Allow')))
    # Protected from creation: no moment exists in which the folder has inherited, writable permissions.
    [void][IO.Directory]::CreateDirectory($path,$security)
}
function Set-AdminOwner([string]$path,[bool]$directory) {
    $admins=New-Object Security.Principal.SecurityIdentifier($script:AdminSid)
    if($directory) {$security=New-Object Security.AccessControl.DirectorySecurity;$security.SetOwner($admins);[IO.Directory]::SetAccessControl($path,$security)}
    else {$security=New-Object Security.AccessControl.FileSecurity;$security.SetOwner($admins);[IO.File]::SetAccessControl($path,$security)}
}
# Defense in depth behind the bootstrap: Install runs only as the admin-only copy the bootstrap made,
# and only if the bytes it reads now still equal the published GateSha256.
function Read-VerifiedGate([string]$self,[string]$gateSha256,[string]$programFiles) {
    $gateSha256=Assert-Sha256Text $gateSha256 'GateSha256'
    $self=[IO.Path]::GetFullPath($self)
    $boot=[IO.Path]::GetDirectoryName($self)
    $parent=[IO.Path]::GetDirectoryName($boot)
    if([IO.Path]::GetFileName($self) -cne $script:GateName -or [IO.Path]::GetFileName($boot) -cnotmatch $script:BootPattern -or
        $parent -ine [IO.Path]::GetFullPath($programFiles).TrimEnd('\')) {throw 'Install runs only from the bootstrap copy in Program Files\PcNinja-Issue29-Boot-<id>. Use the reviewed bootstrap.'}
    Assert-ProtectedItem $boot $true
    Assert-ProtectedItem $self $false $false
    $items=@(Get-ChildItem -LiteralPath $boot -Force)
    if($items.Count -ne 1 -or $items[0].Name -cne $script:GateName) {throw 'The bootstrap folder must hold only the gate.'}
    $bytes=[IO.File]::ReadAllBytes($self)
    if((Get-BytesSha256 $bytes) -cne $gateSha256) {throw 'The gate does not match the published GateSha256. Nothing was installed.'}
    return ,$bytes
}
function Install-Kit([string]$zipPath,[string]$zipSha256,[string]$manifestSha256,[byte[]]$gateBytes,[string]$gateSha256,[string]$programFiles,[string[]]$expected,[hashtable]$pins) {
    $zipSha256=Assert-Sha256Text $zipSha256 'ZipSha256'
    $null=Assert-Sha256Text $manifestSha256 'ManifestSha256'
    $gateSha256=Assert-Sha256Text $gateSha256 'GateSha256'
    if($null -eq $gateBytes -or (Get-BytesSha256 $gateBytes) -cne $gateSha256) {throw 'The gate bytes do not match the published GateSha256. Nothing was extracted.'}
    # Hash and extract the SAME bytes: the ZIP file is read once.
    $zipBytes=[IO.File]::ReadAllBytes($zipPath)
    if((Get-BytesSha256 $zipBytes) -cne $zipSha256) {throw 'The kit ZIP does not match the separately supplied digest. Nothing was extracted.'}
    Add-Type -AssemblyName System.IO.Compression
    $archive=New-Object IO.Compression.ZipArchive((New-Object IO.MemoryStream(,$zipBytes)),[IO.Compression.ZipArchiveMode]::Read)
    try {
        # Validate the whole archive before anything is written.
        $seen=@{};$total=[int64]0
        foreach($entry in $archive.Entries) {
            $name=$entry.FullName.Replace('\','/')
            if($name.EndsWith('/')) {if($entry.Length -ne 0) {throw 'Unsafe folder entry.'};continue}
            Assert-EntryName $name $expected
            if($seen.ContainsKey($name)) {throw ('Duplicate archive entry: '+$name)}
            if($entry.Length -gt $script:MaxEntryBytes) {throw ('Archive entry too large: '+$name)}
            $total+=$entry.Length;if($total -gt $script:MaxKitBytes) {throw 'Archive too large.'}
            $seen[$name]=$entry
        }
        if($seen.Count -ne $expected.Count) {throw 'The archive is missing kit files.'}
        # Verify every entry in memory against the manifest and the pins before anything is written.
        $buffers=@{}
        foreach($name in $seen.Keys) {
            $stream=$seen[$name].Open();$copy=New-Object IO.MemoryStream
            try {$stream.CopyTo($copy)} finally {$stream.Dispose()}
            if($copy.Length -ne $seen[$name].Length) {throw ('Archive entry size mismatch: '+$name)}
            $buffers[$name]=$copy.ToArray()
        }
        if((Get-BytesSha256 $buffers['SHA256SUMS.txt']) -cne $manifestSha256.ToUpperInvariant()) {throw 'SHA256SUMS.txt does not match the separately supplied manifest digest. Nothing was extracted.'}
        $listed=Read-ManifestEntries $buffers['SHA256SUMS.txt'] $expected $pins
        foreach($name in $listed.Keys) {
            if((Get-BytesSha256 $buffers[$name]) -cne $listed[$name]) {throw ('Archive entry does not match the manifest: '+$name+'. Nothing was extracted.')}
        }
        $root=Join-Path ([IO.Path]::GetFullPath($programFiles).TrimEnd('\')) ('PcNinja-Issue29-Kit-'+[Guid]::NewGuid().ToString('N'))
        $null=Assert-KitRoot $root $programFiles
        New-ProtectedDirectory $root
        foreach($name in $script:RootFolders) {[void][IO.Directory]::CreateDirectory((Join-Path $root $name))}
        $kit=Join-Path $root 'Kit'
        foreach($name in $buffers.Keys) {
            $target=Resolve-KitPath $kit $name
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
            $out=New-Object IO.FileStream($target,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
            try {$out.Write($buffers[$name],0,$buffers[$name].Length)} finally {$out.Dispose()}
        }
        $out=New-Object IO.FileStream((Join-Path $root ('Gate\'+$script:GateName)),[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        try {$out.Write($gateBytes,0,$gateBytes.Length)} finally {$out.Dispose()}
    } finally {$archive.Dispose()}
    $tree=Get-TreeEntries $root
    foreach($path in $tree.Directories) {Set-AdminOwner $path $true}
    foreach($path in $tree.Files) {Set-AdminOwner $path $false}
    $null=Assert-KitTree $root $manifestSha256 $expected $pins $programFiles
    # Success only if the installed gate copy, read back from disk, still equals the published digest.
    $installedGate=Get-BytesSha256 ([IO.File]::ReadAllBytes((Join-Path $root ('Gate\'+$script:GateName))))
    if($installedGate -cne $gateSha256) {throw ('The installed gate copy does not match GateSha256. Do not use '+$root+'.')}
    return [pscustomobject]@{Root=$root;GateSha256=$installedGate}
}
function Get-PhaseArguments([string]$phase,[string]$manifestSha256,[string]$snapshotLabel,[string]$standardUserName) {
    $arguments=@('-Phase',$phase,'-ConfirmDisposableVM','-ConfirmReviewedKit','-ManifestSha256',(Assert-Sha256Text $manifestSha256 'ManifestSha256'))
    if($phase -eq 'Prepare') {
        if($snapshotLabel -notmatch '^[A-Za-z0-9 _.()-]{1,64}$') {throw 'SnapshotLabel: use 1-64 letters, digits, spaces or _ . ( ) -.'}
        if($standardUserName -notmatch '^[A-Za-z0-9_.-]{1,20}$') {throw 'StandardUserName: use the local account name (1-20 letters, digits, _ . -).'}
        $arguments+=@('-SnapshotLabel',$snapshotLabel,'-StandardUserName',$standardUserName)
    }
    return ,$arguments
}
function Invoke-GatedPhase([string]$phase,[string]$root,[string]$manifestSha256,[string]$gateSha256,[string[]]$arguments,[bool]$elevated,[string]$programFiles,[string[]]$expected,[hashtable]$pins,[scriptblock]$starter) {
    if(($phase -eq 'StandardUser') -eq $elevated) {throw 'Prepare, Finish and Recover need elevated Windows PowerShell; StandardUser needs the non-elevated standard account.'}
    $gateSha256=Assert-Sha256Text $gateSha256 'GateSha256'
    # Verify the protected copy immediately before the helper starts, on every phase including Recover.
    $root=Assert-KitTree $root $manifestSha256 $expected $pins $programFiles
    # The installed gate copy must still equal the separately supplied GateSha256 on every phase.
    if((Get-BytesSha256 ([IO.File]::ReadAllBytes((Join-Path $root ('Gate\'+$script:GateName))))) -cne $gateSha256) {throw 'The kit gate copy does not match GateSha256. The helper was not started.'}
    return (& $starter (Join-Path $root 'Kit\Issue29-Launch.ps1') $arguments)
}

# Script body. Contract tests load only the functions above and never run this part.
if(-not $ConfirmDisposableVM -or -not $ConfirmReviewedKit) {throw 'Disposable VM and reviewed-kit confirmations are required.'}
if($PSVersionTable.PSEdition -ne 'Desktop' -or [IntPtr]::Size -ne 8) {throw 'Use 64-bit Windows PowerShell 5.1.'}
$programFiles=[Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
$self=[IO.Path]::GetFullPath($PSCommandPath)
if($Action -eq 'Install') {
    if(-not (Test-Elevated)) {throw 'Install needs elevated Windows PowerShell.'}
    $gateBytes=Read-VerifiedGate $self $GateSha256 $programFiles
    $installed=Install-Kit $ZipPath $ZipSha256 $ManifestSha256 $gateBytes $GateSha256 $programFiles $script:KitFiles $script:ProductPins
    Write-Host ('Kit verified and installed: '+$installed.Root)
    Write-Host ('Installed gate copy matches GateSha256: '+$installed.GateSha256)
    Write-Host ('Next, from elevated Windows PowerShell 5.1: & "'+(Join-Path $installed.Root ('Gate\'+$script:GateName))+'" -Action Run -Phase Prepare ...')
    exit 0
}
if($Action -ne 'Run') {throw 'Use -Action Install or -Action Run.'}
Write-Host ('Gate SHA-256: '+(Get-FileHash -Algorithm SHA256 -LiteralPath $self).Hash)
# Run only from the protected copy that Install created, never from a download or user folder.
$root=[IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($self))
if([IO.Path]::GetFileName([IO.Path]::GetDirectoryName($self)) -cne 'Gate' -or [IO.Path]::GetFileName($self) -cne $script:GateName) {throw 'Run the gate copy inside the protected kit folder.'}
$arguments=Get-PhaseArguments $Phase $ManifestSha256 $SnapshotLabel $StandardUserName
$starter={param($helper,$helperArguments)
    # A child process on the same console: prompts stay visible and nothing is captured or re-parsed.
    $all=@('-NoProfile','-ExecutionPolicy','Bypass','-File',$helper)+@($helperArguments)
    if(@($all | Where-Object {$_ -match '["\r\n]' -or $_.EndsWith('\')}).Count) {throw 'Unsafe helper argument.'}
    $info=New-Object Diagnostics.ProcessStartInfo((Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'))
    $info.UseShellExecute=$false
    $info.Arguments=(@($all | ForEach-Object {'"'+$_+'"'}) -join ' ')
    $process=[Diagnostics.Process]::Start($info)
    try {$process.WaitForExit();return $process.ExitCode} finally {$process.Dispose()}
}
$code=Invoke-GatedPhase $Phase $root $ManifestSha256 $GateSha256 $arguments (Test-Elevated) $programFiles $script:KitFiles $script:ProductPins $starter
exit $code

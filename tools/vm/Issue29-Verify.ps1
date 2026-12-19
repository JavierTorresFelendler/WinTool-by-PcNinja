# Issue #29 outer kit verifier. It is reviewed on GitHub and delivered NEXT TO the kit ZIP, never inside it.
# Load it only through the digest-checked block in docs/testing/ISSUE-29-KIT.md, which hashes these exact
# bytes before creating the script block. Loading only defines functions; Invoke-Issue29Kit is the only entry.
# The functions between the SHARED markers are byte-identical copies in Issue29-Launch.ps1 (contract-checked).

# SHARED-BEGIN
function Get-Issue29Sha256([byte[]]$bytes) {
    $algorithm=[Security.Cryptography.SHA256]::Create()
    try {return [BitConverter]::ToString($algorithm.ComputeHash($bytes)).Replace('-','')} finally {$algorithm.Dispose()}
}
function Get-Issue29KitInventory {
    # Every file the kit may contain besides SHA256SUMS.txt. Anything else is rejected.
    return @('Baseline/WinTool-by-PcNinja.msi','Candidate.json','Candidate/WinTool-by-PcNinja.exe','Candidate/WinTool-by-PcNinja.msi',
        'Fixtures/INCONSISTENT.exe','Fixtures/InstalledStub.cs','Fixtures/NEWER.exe','Fixtures/OLDER.exe','Fixtures/SAME.exe','Fixtures/VERSIONLESS.exe',
        'Issue29-Launch.ps1','Library/WinTool.Core.dll','README.txt')
}
function Get-Issue29ShippedPins {
    # The four shipped product files. The installed plain EXE is a separate build input, pinned in the helper.
    return @{
        'Baseline/WinTool-by-PcNinja.msi'='DAFB39CAE766E6BD63B9BD8625FB44C15B6999BC9554A17858F770606F049D3D'
        'Candidate/WinTool-by-PcNinja.exe'='42EACB2D2A553161F0D7F65B3F9C6BE601581698BB591E70B51B008D3A1BF18E'
        'Candidate/WinTool-by-PcNinja.msi'='C19923D1A177358E0BD4DF32214EB7771B0908C47D1FD9E6C8D558D08C8EEBFE'
        'Library/WinTool.Core.dll'='C3B28E2EBDDFD6C4928DA8026F8281F8491272EB5A01A282E236CBE028E09D9F'
    }
}
function Read-Issue29Manifest([string]$text,[string[]]$inventory) {
    if(-not $text.EndsWith("`r`n")) {throw 'Manifest must end with CRLF.'}
    $entries=@{}
    foreach($line in $text.Substring(0,$text.Length-2).Split([string[]]@("`r`n"),[StringSplitOptions]::None)) {
        if($line -cnotmatch '^([0-9a-f]{64})  ([A-Za-z0-9_-][A-Za-z0-9_.-]*(?:/[A-Za-z0-9_-][A-Za-z0-9_.-]*)*)$') {throw 'Invalid manifest line.'}
        $hash=$Matches[1];$name=$Matches[2]
        if($name -cnotin $inventory) {throw ('Unexpected manifest entry: '+$name)}
        if($entries.ContainsKey($name)) {throw ('Duplicate manifest entry: '+$name)}
        $entries[$name]=$hash.ToUpperInvariant()
    }
    foreach($name in $inventory) {if(-not $entries.ContainsKey($name)) {throw ('Manifest omits: '+$name)}}
    return $entries
}
function Test-Issue29SafeAcl($security,[bool]$requireProtected) {
    # Owner and every Allow ACE that grants any write, delete, ownership or permission right must be
    # Administrators, SYSTEM or TrustedInstaller. Deny ACEs are harmless here.
    $trusted=@('S-1-5-32-544','S-1-5-18','S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    $owner=$security.GetOwner([Security.Principal.SecurityIdentifier])
    if($null -eq $owner -or $owner.Value -notin $trusted) {return $false}
    if($requireProtected -and -not $security.AreAccessRulesProtected) {return $false}
    # WriteData, AppendData, WriteExtendedAttributes, DeleteSubdirectoriesAndFiles, WriteAttributes, Delete,
    # ChangePermissions, TakeOwnership, GENERIC_ALL and GENERIC_WRITE.
    $write=0x2 -bor 0x4 -bor 0x10 -bor 0x40 -bor 0x100 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x10000000 -bor 0x40000000
    foreach($rule in $security.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
        if($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) {continue}
        if(([int]$rule.FileSystemRights -band $write) -eq 0) {continue}
        if($rule.IdentityReference.Value -notin $trusted) {return $false}
    }
    return $true
}
function Get-Issue29KitItems([string]$root) {
    # Walks the tree without following any reparse point (junction, symlink, mount point).
    $top=New-Object IO.DirectoryInfo($root)
    if(-not $top.Exists -or ($top.Attributes -band [IO.FileAttributes]::ReparsePoint)) {throw 'Kit root missing or redirected.'}
    $items=New-Object 'Collections.Generic.List[object]'
    $queue=New-Object 'Collections.Generic.Queue[IO.DirectoryInfo]';$queue.Enqueue($top)
    while($queue.Count) {
        foreach($item in $queue.Dequeue().GetFileSystemInfos()) {
            if($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {throw ('Redirected kit item: '+$item.FullName)}
            $items.Add($item)
            if($item -is [IO.DirectoryInfo]) {$queue.Enqueue($item)}
            if($items.Count -gt 100) {throw 'Too many kit items.'}
        }
    }
    return ,$items.ToArray()
}
function Assert-Issue29Inventory([string]$root,[object[]]$items,[string[]]$inventory) {
    $base=$root.TrimEnd('\').Length+1
    $files=@($inventory)+@('SHA256SUMS.txt')
    $folders=@($files | Where-Object {$_.Contains('/')} | ForEach-Object {$_.Substring(0,$_.LastIndexOf('/'))} | Sort-Object -Unique)
    $seen=@()
    foreach($item in $items) {
        $name=$item.FullName.Substring($base).Replace('\','/')
        $allowed=if($item -is [IO.DirectoryInfo]) {$folders} else {$files}
        if($name -cnotin $allowed) {throw ('Unexpected kit item: '+$name)}
        if($item -is [IO.FileInfo]) {$seen+=$name}
    }
    foreach($name in $files) {if($name -cnotin $seen) {throw ('Kit item missing: '+$name)}}
}
function Assert-Issue29KitAcl([string]$root,[object[]]$items) {
    if(-not (Test-Issue29SafeAcl ((New-Object IO.DirectoryInfo($root)).GetAccessControl()) $true)) {throw 'Kit root is writable or owned by a non-administrator.'}
    foreach($item in $items) {
        if(-not (Test-Issue29SafeAcl $item.GetAccessControl() $false)) {throw ('Kit item is writable or owned by a non-administrator: '+$item.FullName)}
    }
}
function Assert-Issue29KitContent([string]$root,[string]$manifestSha256,[string[]]$inventory,[hashtable]$pins) {
    $bytes=[IO.File]::ReadAllBytes((Join-Path $root 'SHA256SUMS.txt'))
    if($manifestSha256 -notmatch '^[0-9a-fA-F]{64}$' -or (Get-Issue29Sha256 $bytes) -ine $manifestSha256) {throw 'SHA256SUMS.txt does not match the separately supplied digest.'}
    $entries=Read-Issue29Manifest ([Text.Encoding]::ASCII.GetString($bytes)) $inventory
    foreach($name in $pins.Keys) {if($entries[$name] -ine $pins[$name]) {throw ('Manifest pin differs from the reviewed pin: '+$name)}}
    foreach($name in $entries.Keys) {
        if((Get-FileHash -LiteralPath (Join-Path $root $name.Replace('/','\')) -Algorithm SHA256).Hash -ine $entries[$name]) {throw ('Kit file hash mismatch: '+$name)}
    }
}
function Test-Issue29KitTree([string]$root,[string]$manifestSha256,[string[]]$inventory,[hashtable]$pins) {
    $items=Get-Issue29KitItems $root
    Assert-Issue29Inventory $root $items $inventory
    Assert-Issue29KitAcl $root $items
    Assert-Issue29KitContent $root $manifestSha256 $inventory $pins
}
# SHARED-END

function New-Issue29ProtectedDirectory([string]$path) {
    # Protected from creation: owner Administrators, Administrators/SYSTEM full, Users read/execute, no inheritance.
    if(Test-Path -LiteralPath $path) {throw ('Refusing to adopt an existing directory: '+$path)}
    $acl=New-Object Security.AccessControl.DirectorySecurity
    $admins=New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $acl.SetOwner($admins);$acl.SetAccessRuleProtection($true,$false)
    foreach($sid in @('S-1-5-32-544','S-1-5-18')) {$acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier($sid)),'FullControl','ContainerInherit,ObjectInherit','None','Allow')))}
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')),'ReadAndExecute','ContainerInherit,ObjectInherit','None','Allow')))
    $null=[IO.Directory]::CreateDirectory($path,$acl)
    if(-not (Test-Issue29SafeAcl ((New-Object IO.DirectoryInfo($path)).GetAccessControl()) $true)) {throw 'Fresh kit directory is not protected.'}
}
function Install-Issue29Kit([string]$archive,[string]$archiveSha256,[string]$root,[string[]]$inventory) {
    if($archiveSha256 -notmatch '^[0-9a-fA-F]{64}$') {throw 'Supply the archive SHA-256 from the review packet.'}
    Add-Type -AssemblyName System.IO.Compression
    # One handle that denies writers: the bytes hashed are the bytes extracted.
    $stream=[IO.File]::Open($archive,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try {
        if((Get-Issue29Sha256Stream $stream) -ine $archiveSha256) {throw 'Archive does not match the separately supplied digest. Nothing was extracted.'}
        $null=$stream.Seek(0,[IO.SeekOrigin]::Begin)
        $zip=New-Object IO.Compression.ZipArchive($stream,[IO.Compression.ZipArchiveMode]::Read,$true)
        try {
            $files=@($inventory)+@('SHA256SUMS.txt')
            $folders=@($files | Where-Object {$_.Contains('/')} | ForEach-Object {$_.Substring(0,$_.LastIndexOf('/'))})
            $wanted=@{}
            foreach($entry in $zip.Entries) {
                $name=$entry.FullName
                if($name.EndsWith('/')) {if($name.TrimEnd('/') -cnotin $folders) {throw ('Unexpected archive folder: '+$name)};continue}
                if($name -cnotin $files) {throw ('Unexpected archive entry: '+$name)}
                if($wanted.ContainsKey($name)) {throw ('Duplicate archive entry: '+$name)}
                $wanted[$name]=$entry
            }
            foreach($name in $files) {if(-not $wanted.ContainsKey($name)) {throw ('Archive omits: '+$name)}}
            New-Issue29ProtectedDirectory $root
            foreach($name in ($files | Sort-Object)) {
                $target=Join-Path $root $name.Replace('/','\')
                $null=[IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
                $source=$wanted[$name].Open()
                try {
                    $file=New-Object IO.FileStream($target,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
                    try {$source.CopyTo($file)} finally {$file.Dispose()}
                } finally {$source.Dispose()}
            }
        } finally {$zip.Dispose()}
    } finally {$stream.Dispose()}
}
function Get-Issue29Sha256Stream([IO.Stream]$stream) {
    $algorithm=[Security.Cryptography.SHA256]::Create()
    try {return [BitConverter]::ToString($algorithm.ComputeHash($stream)).Replace('-','')} finally {$algorithm.Dispose()}
}
function Invoke-Issue29Kit {
    param(
        [Parameter(Mandatory=$true)][ValidateSet('Prepare','StandardUser','Finish','Recover')][string]$Phase,
        [Parameter(Mandatory=$true)][string]$ManifestSha256,
        [string]$Archive,
        [string]$ArchiveSha256,
        [switch]$ConfirmDisposableVM,
        [switch]$ConfirmReviewedKit,
        [string]$SnapshotLabel,
        [string]$StandardUserName
    )
    $ErrorActionPreference='Stop'
    if(-not $ConfirmDisposableVM -or -not $ConfirmReviewedKit) {throw 'Disposable VM and reviewed-kit confirmations are required.'}
    if($PSVersionTable.PSEdition -ne 'Desktop' -or [IntPtr]::Size -ne 8) {throw 'Use 64-bit Windows PowerShell 5.1.'}
    $programFiles=New-Object IO.DirectoryInfo($env:ProgramFiles)
    if($programFiles.Attributes -band [IO.FileAttributes]::ReparsePoint) {throw 'Program Files is redirected.'}
    $root=Join-Path $programFiles.FullName 'PcNinja-Issue29-Kit'
    $inventory=Get-Issue29KitInventory
    if($Phase -eq 'Prepare') {
        # Windows PowerShell drops empty native arguments, which would shift the remaining ones.
        if([string]::IsNullOrWhiteSpace($SnapshotLabel) -or [string]::IsNullOrWhiteSpace($StandardUserName)) {throw 'Provide the actual clean snapshot and existing standard local account name.'}
        $admin=([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if(-not $admin) {throw 'Prepare requires an elevated administrator.'}
        if([string]::IsNullOrWhiteSpace($Archive)) {throw 'Prepare needs -Archive and -ArchiveSha256.'}
        Install-Issue29Kit $Archive $ArchiveSha256 $root $inventory
    } elseif(-not [string]::IsNullOrWhiteSpace($Archive)) {throw 'Only Prepare extracts the archive. Nothing was changed.'}
    Test-Issue29KitTree $root $ManifestSha256 $inventory (Get-Issue29ShippedPins)
    Write-Host ('Kit verified outside the kit: '+$root)
    $arguments=@('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $root 'Issue29-Launch.ps1'),'-Phase',$Phase,
        '-ConfirmDisposableVM','-ConfirmReviewedKit','-ManifestSha256',$ManifestSha256)
    if($Phase -eq 'Prepare') {$arguments+=@('-SnapshotLabel',$SnapshotLabel,'-StandardUserName',$StandardUserName)}
    & (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') @arguments
    return $LASTEXITCODE
}

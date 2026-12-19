[CmdletBinding()]
param(
    [ValidateSet('Prepare','StandardUser','Finish','Recover')][string]$Phase='Prepare',
    [switch]$ConfirmDisposableVM,
    [switch]$ConfirmReviewedKit,
    [string]$SnapshotLabel,
    [string]$StandardUserName,
    [string]$ManifestSha256
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version 2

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

function Assert-Hash([string]$path,[string]$expected) {
    if($expected -notmatch '^[a-fA-F0-9]{64}$' -or (Get-FileHash -LiteralPath $path).Hash -ne $expected) {throw ('Hash mismatch: '+$path)}
}
function Assert-RootPath([string]$root,[string]$programFiles) {
    $item=New-Object IO.DirectoryInfo([IO.Path]::GetFullPath($root))
    if($item.Name -notmatch '^PcNinja-Issue29-[0-9a-f]{32}$' -or $item.Parent.FullName -ine [IO.Path]::GetFullPath($programFiles).TrimEnd('\')) {throw 'Invalid protected lab root.'}
}
function Assert-UserProof($proof,[string]$runId,[string]$sid) {
    if($proof.RunId -cne $runId -or $proof.UserSid -cne $sid -or $proof.IsAdministrator -ne $false -or
        $proof.AdministratorsInToken -isnot [bool] -or $proof.AdministratorsInToken -ne $false -or [int]$proof.TokenGroupCount -lt 1 -or
        $proof.UnsafeWritable -ne $true -or $proof.ProtectedWritable -ne $false -or $proof.Result -cne 'PASS') {throw 'Standard-user proof missing or inconsistent.'}
}
function Test-TokenWithoutAdministrators([object[]]$rows) {
    # whoami lists every token group, deny-only included. Everyone is in every token, so its absence
    # means the evidence was not read; fail closed instead of treating that as a standard account.
    $sids=@($rows | Where-Object {$null -ne $_} | ForEach-Object {[string]$_.Sid})
    if($sids.Count -eq 0 -or 'S-1-1-0' -cnotin $sids) {throw 'Token group evidence unavailable.'}
    return ('S-1-5-32-544' -cnotin $sids)
}
function Get-TokenGroupRows {
    $lines=@(& (Join-Path $env:WINDIR 'System32\whoami.exe') /groups /fo csv /nh)
    if($LASTEXITCODE -ne 0) {throw 'Token group evidence unavailable: whoami failed.'}
    return @($lines | ConvertFrom-Csv -Header 'Name','Type','Sid','Attributes')
}
function Save-Json($value,[string]$path) {ConvertTo-Json -InputObject $value -Depth 10 | Set-Content -LiteralPath $path -Encoding UTF8}
function Save-Outcome {
    Save-Json ([pscustomobject]@{Phase=$Phase;Result=$result;Failure=$failure;RestoreError=$restoreError;
        RunId=if($null -ne $session){$session.RunId}else{$null};Steps=$steps.ToArray();ProductHead=$candidate.ProductHead;HelperHead=$candidate.HelperHead}) (Join-Path $ev 'summary.json')
}
function Is-Admin {
    $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Require-Yes([string]$text) {
    if((Read-Host ($text+' Type YES')) -cne 'YES') {throw 'Observation not confirmed. Exit zero alone is not acceptance.'}
    $steps.Add([pscustomobject]@{Observation=$text;Confirmed=$true})
}
function Wait-Quiet {
    $clock=[Diagnostics.Stopwatch]::StartNew();$quiet=0
    while($clock.Elapsed.TotalSeconds -lt 120) {
        if(@(Get-Process -Name 'WinTool-by-PcNinja' -ErrorAction SilentlyContinue).Count -eq 0) {$quiet++} else {$quiet=0}
        if($quiet -ge 3) {return}
        Start-Sleep -Seconds 1
    }
    throw 'WinTool process remains. Nothing was killed; stop and return evidence.'
}
function Assert-NoTasks {
    if(@(Get-ScheduledTask | Where-Object {$_.TaskPath -eq '\PcNinja\' -and $_.TaskName -like 'WinTool*'}).Count) {throw 'Unexpected own task. No task was started or removed.'}
}
function Assert-Exit($process,[int]$expected,[string]$label) {
    if(-not $process.WaitForExit(15000)) {throw ($label+': process still running; nothing was killed.')}
    $steps.Add([pscustomobject]@{Name=$label;ExitCode=$process.ExitCode;Expected=$expected})
    if($process.ExitCode -ne $expected) {throw ($label+': unexpected exit '+$process.ExitCode)}
}
function Start-Product([string]$arguments='',[bool]$restart=$false) {
    $info=New-Object Diagnostics.ProcessStartInfo($universal)
    $info.UseShellExecute=$false;$info.Arguments=$arguments
    if($restart) {$info.EnvironmentVariables['WINTOOL_WAIT_FOR_PID']='2147483647'}
    return [Diagnostics.Process]::Start($info)
}
function Observe-Product([string]$label,[string]$arguments,[int]$exit,[string]$instruction) {
    Write-Host $instruction
    $p=Start-Product $arguments
    Require-Yes 'After observing exactly that behavior, close its windows normally.'
    Assert-Exit $p $exit $label
    Wait-Quiet
}
function Get-ExtractedInstallers {
    return @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'WinTool-Install-*' | Sort-Object Name | Select-Object -ExpandProperty Name)
}
function Get-LaunchProcesses {
    return @(Get-CimInstance Win32_Process -Filter "Name='WinTool-by-PcNinja.exe' OR Name='msiexec.exe'" | Select-Object Name,ProcessId,ParentProcessId,ExecutablePath,CommandLine)
}
function Find-InstallerSignals([string[]]$before,[string[]]$after,[object[]]$processes,[int]$launcherId) {
    # Only installer activity attributable to this launch; unrelated Windows Installer work is not flagged.
    $new=@($after | Where-Object {$_ -cnotin @($before)})
    $signals=@($new | ForEach-Object {'Extracted installer folder: '+$_})
    foreach($process in @($processes)) {
        if($null -eq $process -or [string]$process.Name -ine 'msiexec.exe') {continue}
        $line=[string]$process.CommandLine
        if($process.ParentProcessId -eq $launcherId -or $line.IndexOf('WinTool-Install-',[StringComparison]::OrdinalIgnoreCase) -ge 0) {$signals+=('msiexec '+$process.ProcessId+': '+$line)}
    }
    return $signals
}
function Assert-InstalledLaunch([object[]]$processes,[string]$installedPath,[int]$launcherId) {
    $own=@($processes | Where-Object {$null -ne $_ -and [string]$_.Name -ieq 'WinTool-by-PcNinja.exe' -and [string]$_.ExecutablePath -ieq $installedPath -and $_.ParentProcessId -eq $launcherId})
    if($own.Count -ne 1) {throw 'The installed process started by this launch was not observed.'}
}
function Assert-NoInstallerSignals([string[]]$before,[int]$launcherId,[string]$label) {
    $processes=Get-LaunchProcesses
    $signals=@(Find-InstallerSignals $before (Get-ExtractedInstallers) $processes $launcherId)
    if($signals.Count) {Save-Json $processes (Join-Path $ev ($label+'-installer-signals.json'));throw ($label+': installer activity from this launch: '+($signals -join '; '))}
}
function Observe-OlderNo {
    # Exit 0 alone cannot tell No from Cancel: require the installed 1.0.4 process started by this launch.
    Wait-Quiet
    $before=Get-ExtractedInstallers
    Write-Host 'Expect Update 1.0.4 to 1.0.5-rc.2. Choose NO. The installed 1.0.4 window should open: LEAVE IT OPEN. No installer.'
    $p=Start-Product
    Require-Yes 'Is the installed 1.0.4 window open after NO, with no installer? Leave it open.'
    Assert-Exit $p 0 'older-no'
    $processes=Get-LaunchProcesses
    Save-Json $processes (Join-Path $ev 'older-no-processes.json')
    Assert-InstalledLaunch $processes $installed $p.Id
    if((Get-Item -LiteralPath $installed).VersionInfo.FileVersion -notlike '1.0.4.*') {throw 'The installed copy is not 1.0.4.'}
    $signals=@(Find-InstallerSignals $before (Get-ExtractedInstallers) $processes $p.Id)
    if($signals.Count) {throw ('older-no: installer activity from this launch: '+($signals -join '; '))}
    Read-Host 'Close the installed 1.0.4 window normally, then press Enter' | Out-Null
    Wait-Quiet
    Assert-NoInstallerSignals $before $p.Id 'older-no-after-close'
}
function Observe-Installed([string]$label) {
    Write-Host 'Expect the installed window with NO Install/Portable chooser and NO MSI. Leave it open. Normal UAC is allowed.'
    $p=Start-Product
    Require-Yes 'Did that installed window open without a chooser/installer? Leave it open.'
    $processes=@(Get-CimInstance Win32_Process -Filter "Name='WinTool-by-PcNinja.exe'" | Select-Object ProcessId,ParentProcessId,ExecutablePath,CommandLine)
    Save-Json $processes (Join-Path $ev ($label+'-processes.json'))
    if(Is-Admin) {
        if(@($processes | Where-Object {$_.ExecutablePath -ieq $installed}).Count -ne 1) {throw 'Installed path not observed.'}
    }
    $second=Start-Product
    Assert-Exit $second 0 ($label+'-activate')
    Require-Yes 'Did the second launch activate the SAME window without a chooser/installer?'
    Read-Host 'Close the installed window normally, then press Enter' | Out-Null
    Assert-Exit $p 0 $label
    Wait-Quiet
}
function Run-Msi([string]$action,[string]$path,[string]$label) {
    $arguments=$action+' "'+$path+'" /qn /norestart /L*v "'+(Join-Path $ev ($label+'.log'))+'"'
    if($action -eq '/i') {$arguments+=' WINTOOL_ENABLE_SCHEDULE=0'}
    $p=Start-Process msiexec.exe -ArgumentList $arguments -WindowStyle Hidden -Wait -PassThru
    $steps.Add([pscustomobject]@{Name=$label;ExitCode=$p.ExitCode})
    if($p.ExitCode -ne 0) {throw ($label+' needs review (including restart-required 3010): '+$p.ExitCode)}
    Wait-Quiet
}
function With-Lease([scriptblock]$action) {
    $lease=[WinTool.Core.Operations.OperationLock]::TryAcquire('Issue29 disposable VM fixture',[TimeSpan]::Zero)
    if($null -eq $lease) {throw 'Operation busy. No fixture change attempted.'}
    try {& $action} finally {$lease.Dispose()}
}
function Set-LabDirectory([string]$path,[Security.Principal.SecurityIdentifier]$writer=$null) {
    if(Test-Path -LiteralPath $path) {throw 'Fixture directory already exists; not adopted or repaired.'}
    New-Item -ItemType Directory -Path $path | Out-Null
    $acl=New-Object Security.AccessControl.DirectorySecurity
    $acl.SetOwner($admins);$acl.SetAccessRuleProtection($true,$false)
    foreach($sid in @($admins,$system)) {$acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sid,'FullControl','ContainerInherit,ObjectInherit','None','Allow')))}
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($users,'ReadAndExecute','ContainerInherit,ObjectInherit','None','Allow')))
    if($null -ne $writer) {$acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($writer,'Modify','ContainerInherit,ObjectInherit','None','Allow')))}
    Set-Acl -LiteralPath $path -AclObject $acl
}
function Set-AdminOwner([string]$path) {$acl=Get-Acl -LiteralPath $path;$acl.SetOwner($admins);Set-Acl -LiteralPath $path -AclObject $acl}
function Assert-StateRoot {
    $item=New-Object IO.DirectoryInfo($stateRoot)
    if(-not $item.Exists -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not (Test-Issue29SafeAcl $item.GetAccessControl() $true)) {throw 'Protected state folder missing or unsafe. Restore the snapshot.'}
}
function New-AdminEvidence {
    $path=Join-Path $stateRoot ('Evidence\'+$Phase+'-'+[DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')+'-'+[Guid]::NewGuid().ToString('N').Substring(0,6))
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    return $path
}
function Fixture-Exe([string]$name) {return (Join-Path $session.Root ($name+'\WinTool-by-PcNinja.exe'))}
function Fixture-Variant([string]$name) {
    if($name -ceq 'ProtectedInconsistent') {return 'INCONSISTENT'}
    if($name -ceq 'ProtectedVersionless') {return 'VERSIONLESS'}
    if($name -ceq 'Missing') {return 'MISSING'}
    if($name -in @('UnsafeOlder','Changing')) {return 'OLDER'}
    if($name -in @('UnsafeNewer','ProtectedNewer')) {return 'NEWER'}
    if($name -in @('UnsafeSame','Failure')) {return 'SAME'}
    throw 'Unknown fixture name.'
}
function Assert-Fixture([string]$name) {
    $exe=Fixture-Exe $name
    if((Fixture-Variant $name) -ceq 'MISSING') {
        if(@(Get-ChildItem -LiteralPath ([IO.Path]::GetDirectoryName($exe)) -Force).Count) {throw 'Missing-file fixture folder is not empty.'}
    } else {Assert-Hash $exe (Get-FileHash -LiteralPath (Join-Path $kit ('Fixtures\'+(Fixture-Variant $name)+'.exe'))).Hash}
}
function Set-RegisteredFolder([string]$folder) {
    With-Lease {
        $machine=[Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine','Registry64')
        try {
            $key=$machine.OpenSubKey('SOFTWARE\PcNinja\WinTool',$true)
            if($null -eq $key) {throw 'Expected existing product registry key; none was created.'}
            try {$key.SetValue('InstallFolder',$folder,[Microsoft.Win32.RegistryValueKind]$session.OriginalKind)} finally {$key.Dispose()}
        } finally {$machine.Dispose()}
    }
}
function Restore-RegisteredFolder {
    $current=[WinTool.Core.Updates.InstalledCopy]::ReadInstallFolder()
    $allowed=@($session.OriginalFolder)+@($session.FixtureNames | ForEach-Object {Join-Path $session.Root $_})
    if($current -notin $allowed) {throw 'Registry changed by another actor; refused to overwrite it. Restore snapshot.'}
    Set-RegisteredFolder $session.OriginalFolder
    if([WinTool.Core.Updates.InstalledCopy]::ReadInstallFolder() -ine $session.OriginalFolder) {throw 'Registry restoration not confirmed.'}
}
function Snapshot-Boundary {
    Assert-NoTasks
    $data=Join-Path $env:ProgramData 'PcNinja-WinTool'
    $files=@(if(Test-Path -LiteralPath $data) {Get-ChildItem -LiteralPath $data -Recurse -File | Where-Object {$_.FullName -notlike ($data+'\Logs\*')} | Sort-Object FullName | ForEach-Object {
        $_.FullName.Substring($data.Length)+' '+(Get-FileHash -LiteralPath $_.FullName).Hash
    }})
    return [pscustomobject]@{DataFiles=$files;InstallHash=(Get-FileHash -LiteralPath $installed).Hash;
        ExtractedMsis=@(Get-ExtractedInstallers)}
}
function Assert-Boundary($before) {
    $after=Snapshot-Boundary
    if((ConvertTo-Json $before -Compress -Depth 5) -cne (ConvertTo-Json $after -Compress -Depth 5)) {throw 'Non-log data, installed file, tasks or extracted-MSI folders changed.'}
}
function Collect-UserEvidence([string]$source,[string]$destination) {
    # The standard account owns these inputs. Never recurse/copy through links.
    New-Item -ItemType Directory -Path $destination | Out-Null
    $queue=New-Object 'Collections.Generic.Queue[string]';$queue.Enqueue($source)
    $count=0;$directories=0
    while($queue.Count) {
        $directory=$queue.Dequeue();$directories++
        if($directories -gt 10) {throw 'Too many user-evidence directories.'}
        foreach($file in [WinTool.Core.Security.ProtectedMachineData]::PlainFiles($directory)) {
            $count++;if($count -gt 50) {throw 'Too many user-evidence files.'}
            $text=[WinTool.Core.Security.ProtectedMachineData]::ReadUntrustedFile($file)
            $name=$count.ToString('D3')+'-'+[IO.Path]::GetFileName($file)
            $text | Set-Content -LiteralPath (Join-Path $destination $name) -Encoding UTF8
        }
        foreach($child in [IO.Directory]::GetDirectories($directory)) {$queue.Enqueue($child)}
    }
}
function Fixture-Case([string]$name,[string]$arguments,[int]$exit,[string]$instruction,[bool]$restart=$false,[bool]$positive=$false) {
    Wait-Quiet
    $exe=Fixture-Exe $name
    Assert-Fixture $name
    if(Test-Path -LiteralPath (Join-Path ([IO.Path]::GetDirectoryName($exe)) 'executed.marker')) {throw 'Pre-existing fixture marker.'}
    Set-RegisteredFolder ([IO.Path]::GetDirectoryName($exe))
    try {
        $before=Snapshot-Boundary
        $p=Start-Product $arguments $restart
        if(-not $positive) {Write-Host $instruction;Require-Yes 'Observe that exact message/choice, dismiss it; NO Install/Update/Portable selection.'}
        Assert-Exit $p $exit ($name+' '+$arguments+' restart='+$restart)
        Wait-Quiet
        Assert-NoInstallerSignals $before.ExtractedMsis $p.Id ($name+'-'+$arguments.Replace('-','')+'-'+$restart)
        $marker=Test-Path -LiteralPath (Join-Path ([IO.Path]::GetDirectoryName($exe)) 'executed.marker')
        if($marker -ne $positive) {throw 'Unexpected fixture execution (or expected redirect missing).'}
        Assert-Boundary $before
    } finally {Restore-RegisteredFolder}
}

if(-not $ConfirmDisposableVM -or -not $ConfirmReviewedKit) {throw 'Disposable VM and exact-head fixture-kit PASS are required.'}
if($PSVersionTable.PSEdition -ne 'Desktop' -or [IntPtr]::Size -ne 8) {throw 'Use 64-bit Windows PowerShell 5.1.'}
$kit=[IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\')
if($kit -ine (Join-Path $env:ProgramFiles 'PcNinja-Issue29-Kit')) {throw 'Start the kit only through Invoke-Issue29Kit, which verifies and extracts it into Program Files.'}
if(($Phase -eq 'StandardUser') -eq (Is-Admin)) {throw 'Prepare/Finish/Recover require elevation; StandardUser requires a non-elevated real standard account.'}
# The outer verifier checked this tree before starting this script; repeat it before anything is loaded.
$pins=Get-Issue29ShippedPins
Test-Issue29KitTree $kit $ManifestSha256 (Get-Issue29KitInventory) $pins
$universal=Join-Path $kit 'Candidate\WinTool-by-PcNinja.exe'
$msi=Join-Path $kit 'Candidate\WinTool-by-PcNinja.msi'
# The installed plain EXE is a build input, never a kit file. Only this reviewed constant authorizes it.
$PlainInstalledSha256='E957696C233A2D6FCA3CBE7465C3D1046D8CA753083088D3A2910DEBA0937530'
$candidate=Get-Content -LiteralPath (Join-Path $kit 'Candidate.json') -Raw | ConvertFrom-Json
if($candidate.Run -ne 50534722449 -or $candidate.ProductHead -cne '77d6465ae10fc374ff1d3c4cbec6a78a60f0d81b' -or $candidate.Version -cne '1.0.5-rc.2' -or
    $candidate.PlainBuildInputSha256 -ine $PlainInstalledSha256) {throw 'Wrong product pin.'}
# Hash and load the same bytes, so the file cannot change between the check and the load.
$coreBytes=[IO.File]::ReadAllBytes((Join-Path $kit 'Library\WinTool.Core.dll'))
if((Get-Issue29Sha256 $coreBytes) -ine $pins['Library/WinTool.Core.dll']) {throw 'Core bytes differ from the reviewed pin.'}
$null=[Reflection.Assembly]::Load($coreBytes)
$admins=New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
$system=New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
$users=New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')
$installed=Join-Path $env:ProgramFiles 'PcNinja\WinTool\WinTool-by-PcNinja.exe'
$steps=New-Object 'Collections.Generic.List[object]'
$session=$null;$failure=$null;$result='REVIEW';$restoreError=$null
$oldEnv=@{};foreach($name in @('WINTOOL_DATA_ROOT','WINTOOL_UPDATE_FEED','WINTOOL_WAIT_FOR_PID','WINTOOL_NO_ELEVATION')) {
    $oldEnv[$name]=[Environment]::GetEnvironmentVariable($name,'Process');[Environment]::SetEnvironmentVariable($name,$null,'Process')
}
# Mutable admin state (session pointer and evidence) lives apart from the immutable kit.
$stateRoot=Join-Path $env:ProgramFiles 'PcNinja-Issue29-State'
$pointerPath=Join-Path $stateRoot 'Session.json'
$ev=$null
try {
    if($Phase -eq 'Prepare') {
        if(Test-Path -LiteralPath $stateRoot) {throw 'Existing Issue 29 state folder. Restore a clean snapshot. Nothing removed.'}
        Set-LabDirectory $stateRoot
        Assert-StateRoot
        $ev=New-AdminEvidence
    } elseif($Phase -ne 'StandardUser') {
        Assert-StateRoot
        $ev=New-AdminEvidence
    }
    $os=Get-CimInstance Win32_OperatingSystem
    if($null -ne $ev) {Save-Json ([pscustomobject]@{Caption=$os.Caption;Build=$os.BuildNumber;ProductType=$os.ProductType;Candidate=$candidate;
        Kit=$kit;ManifestSha256=$ManifestSha256.ToUpperInvariant();KitAcl=(Get-Acl -LiteralPath $kit).Sddl;StateAcl=(Get-Acl -LiteralPath $stateRoot).Sddl}) (Join-Path $ev 'identity.json')}
    if($os.ProductType -ne 1 -or [int]$os.BuildNumber -lt 18362) {throw ('Windows 10 1903+ or Windows 11 client required. Found '+$os.Caption+' build '+$os.BuildNumber)}
    if($Phase -eq 'Prepare') {
        if([string]::IsNullOrWhiteSpace($SnapshotLabel) -or [string]::IsNullOrWhiteSpace($StandardUserName)) {throw 'Provide the actual clean snapshot and existing standard local account name.'}
        if(@(Get-ChildItem -LiteralPath $env:ProgramFiles -Directory -Filter 'PcNinja-Issue29-*' | Where-Object {$_.Name -notin @('PcNinja-Issue29-Kit','PcNinja-Issue29-State')}).Count) {throw 'Earlier Issue 29 lab folder present. Restore a clean snapshot. Nothing removed.'}
        foreach($path in @($installed,'HKLM:\SOFTWARE\PcNinja\WinTool','HKLM:\SOFTWARE\WOW6432Node\PcNinja\WinTool',(Join-Path $env:ProgramData 'PcNinja-WinTool'),(Join-Path $env:ProgramData 'PcNinja\WinTool'))) {
            if(Test-Path -LiteralPath $path) {throw ('Existing WinTool path: '+$path+'. Restore a clean snapshot. Nothing removed.')}
        }
        $registrations=@(foreach($root in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')) {
            Get-ChildItem -LiteralPath $root | ForEach-Object {$entry=Get-ItemProperty -LiteralPath $_.PSPath;if($entry.PSObject.Properties['DisplayName'] -and $entry.DisplayName -match 'WinTool by PcNinja|WinUpdate Tool') {$entry.DisplayName}}
        })
        if($registrations.Count) {throw 'Existing WinTool/WinUpdate uninstall registration.'}
        Assert-NoTasks
        if(@(Get-Process -Name 'WinTool-by-PcNinja' -ErrorAction SilentlyContinue).Count) {throw 'Existing WinTool process.'}
        $user=Get-LocalUser -Name $StandardUserName
        if(-not $user.Enabled) {throw 'The standard account is disabled.'}
        if(@(Get-LocalGroupMember -SID $admins | Where-Object {$_.SID.Value -eq $user.SID.Value}).Count) {throw 'The chosen account is a local administrator.'}
        $runId=[Guid]::NewGuid().ToString('N')
        $session=[pscustomobject]@{RunId=$runId;Root=(Join-Path $env:ProgramFiles ('PcNinja-Issue29-'+$runId));UserSid=$user.SID.Value;Snapshot=$SnapshotLabel;OriginalFolder=$null;OriginalKind=$null;Status='Preparing';FixtureNames=@('UnsafeOlder','UnsafeSame','UnsafeNewer','ProtectedNewer','Failure','Changing','ProtectedInconsistent','ProtectedVersionless','Missing')}
        With-Lease {Set-LabDirectory $session.Root;Set-LabDirectory (Join-Path $session.Root 'UserEvidence') $user.SID}
        Observe-Product 'clean-cancel' '' 0 'Expect the original Install / Portable / Cancel question. Choose CANCEL.'
        Observe-Product 'explicit-portable' '--portable' 0 'Expect a normal portable main window, with NO chooser. Close it; do not scan/install/schedule.'
        foreach($arguments in @('--portable --json','--portable-chosen --json')) {$p=Start-Product $arguments;Assert-Exit $p 2 $arguments}
        Assert-Hash (Join-Path $kit 'Baseline\WinTool-by-PcNinja.msi') $pins['Baseline/WinTool-by-PcNinja.msi']
        Run-Msi '/i' (Join-Path $kit 'Baseline\WinTool-by-PcNinja.msi') 'baseline-install'
        Observe-OlderNo
        Observe-Product 'older-yes' '' 0 'Expect the SAME update question. Choose YES. Finish the one installer wizard with SCHEDULING DISABLED. Close any app opened at Finish. Do not scan or install Windows updates.'
        Assert-Hash $installed $PlainInstalledSha256
        Assert-NoTasks
        $session.OriginalFolder=[WinTool.Core.Updates.InstalledCopy]::ReadInstallFolder()
        $machine=[Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine','Registry64')
        try {$key=$machine.OpenSubKey('SOFTWARE\PcNinja\WinTool');try {$session.OriginalKind=$key.GetValueKind('InstallFolder').ToString()} finally {$key.Dispose()}} finally {$machine.Dispose()}
        if($session.OriginalFolder -ine [IO.Path]::GetDirectoryName($installed) -or -not [WinTool.Core.Security.ProtectedMachineData]::IsProtectedExecutable($installed)) {throw 'Expected protected normal installation missing.'}
        Observe-Installed 'admin-redirect'
        With-Lease {
            foreach($name in $session.FixtureNames) {
                $folder=Join-Path $session.Root $name
                if($name -like 'Unsafe*') {Set-LabDirectory $folder $users} else {Set-LabDirectory $folder}
                $variant=Fixture-Variant $name
                if($variant -ceq 'MISSING') {continue}
                $exe=Fixture-Exe $name
                Copy-Item -LiteralPath (Join-Path $kit ('Fixtures\'+$variant+'.exe')) -Destination $exe
                Set-AdminOwner $exe
                if($name -eq 'Failure') {
                    $acl=Get-Acl -LiteralPath $exe
                    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier('S-1-1-0')),'ExecuteFile','Deny')))
                    Set-Acl -LiteralPath $exe -AclObject $acl
                }
                $safe=[WinTool.Core.Security.ProtectedMachineData]::IsProtectedExecutable($exe)
                if($safe -ne ($name -notlike 'Unsafe*')) {throw ('Fixture protection precondition failed: '+$name)}
            }
            $session.Status='STANDARD_USER_PENDING'
            Save-Json $session (Join-Path $session.Root 'Session.json');Set-AdminOwner (Join-Path $session.Root 'Session.json')
            Save-Json ([pscustomobject]@{Root=$session.Root}) $pointerPath;Set-AdminOwner $pointerPath
        }
        $result='PREPARE_PASS_STANDARD_USER_PENDING'
    } else {
        Assert-StateRoot
        if(-not [WinTool.Core.Security.ProtectedMachineData]::IsProtectedExecutable($pointerPath)) {throw 'Untrusted session pointer.'}
        $pointer=Get-Content -LiteralPath $pointerPath -Raw | ConvertFrom-Json
        Assert-RootPath $pointer.Root $env:ProgramFiles
        $statePath=Join-Path $pointer.Root 'Session.json'
        if(-not [WinTool.Core.Security.ProtectedMachineData]::IsProtectedExecutable($statePath)) {throw 'Untrusted session file.'}
        $session=Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
        if($session.Root -ine $pointer.Root -or $session.RunId -cne ([IO.Path]::GetFileName($pointer.Root).Substring(16))) {throw 'Session identity mismatch.'}
        foreach($fixture in $session.FixtureNames) {Assert-Fixture $fixture}
        if($Phase -eq 'StandardUser') {
            $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            if($sid -cne $session.UserSid -or $session.Status -cne 'STANDARD_USER_PENDING') {throw 'Wrong account or phase.'}
            $ev=Join-Path $session.Root ('UserEvidence\'+[Guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $ev | Out-Null
            Assert-Hash $installed $PlainInstalledSha256
            Observe-Installed 'standard-redirect'
            Observe-Product 'standard-uac-cancel' '' 0 'At the installed copy UAC credential prompt choose CANCEL. Confirm no alternate installer or portable main window opens. The launching parent may exit zero; this is an observation.'
            $unsafe=$false;$protected=$false
            try {$file=[IO.File]::Open((Fixture-Exe 'UnsafeSame'),'Open','ReadWrite','ReadWrite');$file.Dispose();$unsafe=$true} catch [UnauthorizedAccessException] {}
            try {$file=[IO.File]::Open((Fixture-Exe 'ProtectedNewer'),'Open','ReadWrite','ReadWrite');$file.Dispose();$protected=$true} catch [UnauthorizedAccessException] {}
            $groups=Get-TokenGroupRows
            Save-Json $groups (Join-Path $ev 'token-groups.json')
            $adminFree=Test-TokenWithoutAdministrators $groups
            $proof=[pscustomobject]@{RunId=$session.RunId;UserSid=$sid;IsAdministrator=(Is-Admin);AdministratorsInToken=(-not $adminFree);TokenGroupCount=$groups.Count;
                UnsafeWritable=$unsafe;ProtectedWritable=$protected;Result='PASS'}
            Assert-UserProof $proof $session.RunId $session.UserSid
            Save-Json $proof (Join-Path $session.Root 'UserEvidence\standard-user.json')
            $result='STANDARD_USER_PASS'
        } elseif($Phase -eq 'Recover') {
            Restore-RegisteredFolder
            $result='REGISTRY_RESTORED_ONLY'
        } else {
            if($session.Status -cne 'STANDARD_USER_PENDING') {throw 'Finish already ran or phase is invalid. Restore snapshot; do not repeat.'}
            $proof=[WinTool.Core.Security.ProtectedMachineData]::ReadUntrustedFile((Join-Path $session.Root 'UserEvidence\standard-user.json')) | ConvertFrom-Json
            Assert-UserProof $proof $session.RunId $session.UserSid
            Assert-Hash $installed $PlainInstalledSha256
            if([WinTool.Core.Updates.InstalledCopy]::ReadInstallFolder() -ine $session.OriginalFolder) {throw 'Registry not at its expected installed value; use Recover or restore snapshot.'}
            Fixture-Case 'UnsafeOlder' '' 0 'Expect Update / Portable / Cancel with unsafe path warning. Choose CANCEL.'
            Fixture-Case 'UnsafeSame' '' 0 'Expect only Portable (OK) / Cancel with unsafe path warning. Choose CANCEL.'
            Fixture-Case 'UnsafeNewer' '' 6 'Expect older-copy block only. Dismiss. Do not open that fixture.'
            foreach($flag in @('--portable','--portable-chosen')) {Fixture-Case 'ProtectedNewer' $flag 6 'Expect older-copy block; dismiss it.'}
            Fixture-Case 'ProtectedNewer' '' 6 'Expect older-copy block on self-update restart intent; dismiss it.' $true
            Fixture-Case 'ProtectedNewer' '' 0 '' $false $true
            Fixture-Case 'Failure' '' 6 'Expect installed-launch failure with path/reason. Dismiss. No installer or portable main window.'
            foreach($name in @('ProtectedInconsistent','ProtectedVersionless')) {
                foreach($flag in @('','--portable','--portable-chosen')) {Fixture-Case $name $flag 6 'Expect the installed-copy version-data block naming the path. Dismiss it. No chooser, installer or portable window.'}
                Fixture-Case $name '' 6 'Expect the same version-data block on the self-update restart intent. Dismiss it.' $true
            }
            Fixture-Case 'Missing' '' 0 'Expect the original Install / Portable / Cancel question (registered file missing). Choose CANCEL.'
            $changing=Fixture-Exe 'Changing'
            Set-RegisteredFolder ([IO.Path]::GetDirectoryName($changing))
            try {
                $before=Snapshot-Boundary
                $p=Start-Product
                Require-Yes 'Leave the Update question OPEN. Do not answer it yet.'
                With-Lease {
                    $acl=Get-Acl -LiteralPath $changing
                    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($users,'Modify','Allow')))
                    Set-Acl -LiteralPath $changing -AclObject $acl
                }
                if([WinTool.Core.Security.ProtectedMachineData]::IsProtectedExecutable($changing)) {throw 'Trust-change fixture still protected.'}
                Require-Yes 'NOW choose NO. Expect changed/protection error, dismiss it. No installed fixture, MSI or portable main window.'
                Assert-Exit $p 6 'changed-trust'
                Wait-Quiet
                Assert-NoInstallerSignals $before.ExtractedMsis $p.Id 'changed-trust'
                if(Test-Path -LiteralPath (Join-Path ([IO.Path]::GetDirectoryName($changing)) 'executed.marker')) {throw 'Changed target was executed.'}
                Assert-Boundary $before
            } finally {Restore-RegisteredFolder}
            $session.Status='FIXTURES_PASS'
            With-Lease {Save-Json $session $statePath;Set-AdminOwner $statePath}
            Run-Msi '/x' $msi 'candidate-uninstall'
            if(Test-Path -LiteralPath $installed) {throw 'Installed EXE remains after uninstall.'}
            Assert-NoTasks
            $result='SCOPED_LAUNCH_PASS'
        }
    }
} catch {$failure=$_.Exception.ToString();Write-Warning $_.Exception.Message}
finally {
    # Only restore a fixture override; never recreate the registration after successful uninstall.
    if($null -ne $session -and -not [string]::IsNullOrWhiteSpace($session.OriginalFolder) -and (Is-Admin)) {
        try {
            $now=[WinTool.Core.Updates.InstalledCopy]::ReadInstallFolder()
            if($now -in @($session.FixtureNames | ForEach-Object {Join-Path $session.Root $_})) {Restore-RegisteredFolder}
        } catch {$restoreError=$_.Exception.ToString();$result='RESTORE_REQUIRED';Write-Warning 'Registry restoration needs review. Use Recover before any product launch, or restore snapshot.'}
    }
    foreach($name in $oldEnv.Keys) {[Environment]::SetEnvironmentVariable($name,$oldEnv[$name],'Process')}
    if($null -ne $ev -and (Test-Path -LiteralPath $ev)) {
        try {
            # Persist the phase result before optional collection/ZIP work, including failures.
            Save-Outcome
            if(Is-Admin) {
                $logs=Join-Path $env:ProgramData 'PcNinja-WinTool\Logs'
                if(Test-Path -LiteralPath $logs) {Copy-Item -LiteralPath $logs -Destination (Join-Path $ev 'ProductLogs') -Recurse}
                if($null -ne $session) {Copy-Item -LiteralPath (Join-Path $session.Root 'Session.json') -Destination (Join-Path $ev 'session.json') -ErrorAction SilentlyContinue}
                if($null -ne $session -and (Test-Path -LiteralPath (Join-Path $session.Root 'UserEvidence'))) {Collect-UserEvidence (Join-Path $session.Root 'UserEvidence') (Join-Path $ev 'UserEvidence')}
            } else {
                $userLogs=Join-Path $env:LOCALAPPDATA 'PcNinja\WinTool\Logs'
                if(Test-Path -LiteralPath $userLogs) {Copy-Item -LiteralPath $userLogs -Destination (Join-Path $ev 'UserLogs') -Recurse}
            }
            if(Is-Admin) {Compress-Archive -LiteralPath $ev -DestinationPath ($ev+'.zip');Write-Host ('Return privately: '+$ev+'.zip')}
        } catch {
            $result='EVIDENCE_REVIEW';$failure=$_.Exception.ToString()
            try {Save-Outcome} catch {Write-Warning 'Could not save the evidence-review summary.'}
            Write-Warning ('Evidence archive unavailable. Preserve raw folder: '+$ev+'; '+$failure)
        }
    }
    Write-Host ($Phase+': '+$result+'. No merge/tag/release. No Windows Update/Office/Setup operation or task start was requested.')
}
if($null -ne $failure -or $null -ne $restoreError) {exit 1}

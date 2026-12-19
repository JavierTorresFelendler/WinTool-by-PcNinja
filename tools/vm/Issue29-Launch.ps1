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

function Resolve-KitPath([string]$root,[string]$relative) {
    if([IO.Path]::IsPathRooted($relative)) {throw 'Absolute manifest path rejected.'}
    $base=[IO.Path]::GetFullPath($root).TrimEnd('\')+'\'
    $full=[IO.Path]::GetFullPath((Join-Path $root $relative))
    if(-not $full.StartsWith($base,[StringComparison]::OrdinalIgnoreCase)) {throw 'Manifest path escaped kit.'}
    return $full
}
function Assert-InstallFolder([string]$registered,[string]$exe) {
    # MSI directory properties include a trailing separator. Preserve the raw value for restoration.
    $expected=[IO.Path]::GetDirectoryName($exe)
    if(-not [string]::Equals($registered,$expected,[StringComparison]::OrdinalIgnoreCase) -and
       -not [string]::Equals($registered,($expected+'\'),[StringComparison]::OrdinalIgnoreCase)) {
        throw ('Unexpected InstallFolder: ['+$registered+']. Expected ['+$expected+'] with optional trailing backslash.')
    }
}
function Assert-Hash([string]$path,[string]$expected) {
    if($expected -notmatch '^[a-fA-F0-9]{64}$' -or (Get-FileHash -LiteralPath $path).Hash -ne $expected) {throw ('Hash mismatch: '+$path)}
}
function Get-BytesSha256([byte[]]$bytes) {
    $sha=[Security.Cryptography.SHA256]::Create()
    try {return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-','')} finally {$sha.Dispose()}
}
function Assert-NoUserWrite([string]$path) {
    # Defense in depth only: Issue29-Gate.ps1 verifies the whole protected tree before starting this helper.
    $item=Get-Item -LiteralPath $path -Force
    if(($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {throw ('Link or reparse point refused: '+$path)}
    $acl=Get-Acl -LiteralPath $path
    if($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin @('S-1-5-32-544','S-1-5-18')) {throw ('Untrusted owner: '+$path)}
    foreach($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
        if($rule.AccessControlType -ne 'Allow' -or $rule.IdentityReference.Value -in @('S-1-5-32-544','S-1-5-18')) {continue}
        if(([int64]$rule.FileSystemRights -band [int64](2+4+16+64+256+65536+262144+524288+0x10000000+0x40000000)) -ne 0) {throw ('Writable by a non-administrator: '+$path)}
    }
}
function Assert-RootPath([string]$root,[string]$programFiles) {
    $item=New-Object IO.DirectoryInfo([IO.Path]::GetFullPath($root))
    if($item.Name -notmatch '^PcNinja-Issue29-[0-9a-f]{32}$' -or $item.Parent.FullName -ine [IO.Path]::GetFullPath($programFiles).TrimEnd('\')) {throw 'Invalid protected lab root.'}
}
function Assert-UserProof($proof,[string]$runId,[string]$sid) {
    foreach($field in @('RunId','UserSid','IsAdministrator','TokenHasAdministrators','TokenGroupSids','UnsafeWritable','ProtectedWritable','Result')) {
        if($null -eq $proof -or $null -eq $proof.PSObject.Properties[$field]) {throw ('Standard-user proof missing field: '+$field)}
    }
    if($proof.RunId -cne $runId -or $proof.UserSid -cne $sid -or $proof.IsAdministrator -ne $false -or $proof.TokenHasAdministrators -ne $false -or
        @($proof.TokenGroupSids).Count -eq 0 -or @($proof.TokenGroupSids | Where-Object {$_ -isnot [string] -or $_ -cnotmatch '^S-1-[0-9]+(-[0-9]+)+$'}).Count -or @($proof.TokenGroupSids) -contains 'S-1-5-32-544' -or
        $proof.UnsafeWritable -ne $true -or $proof.ProtectedWritable -ne $false -or $proof.Result -cne 'PASS') {throw 'Standard-user proof missing or inconsistent.'}
}
function Get-TokenGroupSids {
    # whoami lists every token group, including the deny-only Administrators SID of a UAC-filtered admin.
    $lines=@(& (Join-Path $env:WINDIR 'System32\whoami.exe') /groups /fo csv /nh)
    if($LASTEXITCODE -ne 0 -or $lines.Count -eq 0) {throw 'Token group evidence is unavailable; refusing to treat this account as standard.'}
    $sids=@($lines | ConvertFrom-Csv -Header 'Name','Type','Sid','Attributes' | ForEach-Object {$_.Sid} | Where-Object {$_ -match '^S-1-'})
    if($sids.Count -eq 0) {throw 'Token group evidence could not be parsed; refusing to treat this account as standard.'}
    $identity=@([Security.Principal.WindowsIdentity]::GetCurrent().Groups | ForEach-Object {$_.Value})
    return ,@(@($sids)+@($identity) | Sort-Object -Unique)
}
function Get-LaunchInstallers([int]$parentId) {
    # Only installer activity attributable to this launch: msiexec started by it, or for its extracted MSI.
    return @(Get-CimInstance Win32_Process -Filter "Name='msiexec.exe'" | Where-Object {
        $_.ParentProcessId -eq $parentId -or ($null -ne $_.CommandLine -and $_.CommandLine -match 'WinTool-Install-[0-9a-f]{32}')
    } | Select-Object ProcessId,ParentProcessId,CommandLine)
}
function Assert-NoLaunchInstaller([int]$parentId,[string]$label) {
    $found=@(Get-LaunchInstallers $parentId)
    if($found.Count) {Save-Json $found (Join-Path $ev ($label+'-installer.json'));throw ($label+': installer activity from this launch.')}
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
function Fixture-Exe([string]$name) {return (Join-Path $session.Root ($name+'\WinTool-by-PcNinja.exe'))}
function Fixture-Variant([string]$name) {
    if($name -cin @('UnsafeOlder','Changing')) {return 'OLDER'}
    if($name -cin @('UnsafeNewer','ProtectedNewer')) {return 'NEWER'}
    if($name -cin @('UnsafeSame','Failure')) {return 'SAME'}
    if($name -ceq 'ProtectedInconsistent') {return 'INCONSISTENT'}
    if($name -ceq 'ProtectedVersionless') {return 'VERSIONLESS'}
    throw 'Unknown fixture name.'
}
function Assert-MissingFolder([string]$root) {
    $folder=Join-Path $root 'Missing'
    if(-not (Test-Path -LiteralPath $folder -PathType Container) -or @(Get-ChildItem -LiteralPath $folder -Force).Count) {throw 'The Missing fixture folder must exist and stay empty.'}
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
        ExtractedMsis=@(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'WinTool-Install-*' | Sort-Object Name | Select-Object -ExpandProperty Name)}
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
    Assert-Hash $exe (Get-FileHash -LiteralPath (Join-Path $kit ('Fixtures\'+(Fixture-Variant $name)+'.exe'))).Hash
    if(Test-Path -LiteralPath (Join-Path ([IO.Path]::GetDirectoryName($exe)) 'executed.marker')) {throw 'Pre-existing fixture marker.'}
    Set-RegisteredFolder ([IO.Path]::GetDirectoryName($exe))
    try {
        $before=Snapshot-Boundary
        $p=Start-Product $arguments $restart
        if(-not $positive) {Write-Host $instruction;Require-Yes 'Observe that exact message/choice, dismiss it; NO Install/Update/Portable selection.'}
        Assert-Exit $p $exit ($name+' '+$arguments+' restart='+$restart)
        Assert-NoLaunchInstaller $p.Id ($name+'-'+$arguments.TrimStart('-')+'-'+$restart)
        Wait-Quiet
        $marker=Test-Path -LiteralPath (Join-Path ([IO.Path]::GetDirectoryName($exe)) 'executed.marker')
        if($marker -ne $positive) {throw 'Unexpected fixture execution (or expected redirect missing).'}
        Assert-Boundary $before
    } finally {Restore-RegisteredFolder}
}

if(-not $ConfirmDisposableVM -or -not $ConfirmReviewedKit) {throw 'Disposable VM and exact-head fixture-kit PASS are required.'}
if($PSVersionTable.PSEdition -ne 'Desktop' -or [IntPtr]::Size -ne 8) {throw 'Use 64-bit Windows PowerShell 5.1.'}
if(($Phase -eq 'StandardUser') -eq (Is-Admin)) {throw 'Prepare/Finish/Recover require elevation; StandardUser requires a non-elevated real standard account.'}
# Independent pins. The plain EXE is a build input installed by the candidate MSI; it is never in the kit.
$PlainSha256='7384A76170990A02DFEE94F0D81978EE870534175B78EF24C84205568AB5DF26'
$CoreSha256='AB60A3AC98531E805BEC552FF29E80F14FD2A001AF8F27FE0239856D725E0B18'
# Started only by Issue29-Gate.ps1 from the protected copy it created and verified under Program Files.
$kit=[IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\')
$kitRoot=[IO.Path]::GetDirectoryName($kit)
$programFiles=[IO.Path]::GetFullPath([Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)).TrimEnd('\')
if([IO.Path]::GetFileName($kit) -cne 'Kit' -or [IO.Path]::GetFileName($kitRoot) -cnotmatch '^PcNinja-Issue29-Kit-[0-9a-f]{32}$' -or [IO.Path]::GetDirectoryName($kitRoot) -ine $programFiles) {
    throw 'Start the kit only with Issue29-Gate.ps1 -Action Run from its protected Program Files folder.'
}
$state=Join-Path $kitRoot 'State'
$adminEvidence=Join-Path $kitRoot 'Evidence'
foreach($path in @($kitRoot,$kit,$state,$adminEvidence,$PSCommandPath,(Join-Path $kit 'SHA256SUMS.txt'))) {Assert-NoUserWrite $path}
if($ManifestSha256 -notmatch '^[0-9A-Fa-f]{64}$') {throw 'Start the kit through the gate with the published manifest digest.'}
$manifestBytes=[IO.File]::ReadAllBytes((Join-Path $kit 'SHA256SUMS.txt'))
if((Get-BytesSha256 $manifestBytes) -ne $ManifestSha256) {throw 'SHA256SUMS.txt does not match the published manifest digest.'}
foreach($line in ([Text.Encoding]::ASCII.GetString($manifestBytes) -split "`r?`n")) {
    if($line -eq '') {continue}
    if($line -notmatch '^([a-fA-F0-9]{64})  ([a-zA-Z0-9_./-]+)$') {throw 'Invalid manifest line.'}
    Assert-Hash (Resolve-KitPath $kit $Matches[2]) $Matches[1]
}
$universal=Join-Path $kit 'Candidate\WinTool-by-PcNinja.exe'
$msi=Join-Path $kit 'Candidate\WinTool-by-PcNinja.msi'
Assert-Hash $universal 'f9528524405b724a6bbe16ebecb85ee99144ac3f75e675876c1cba2e113a7c9a'
Assert-Hash $msi 'bc7856a29cf21cb18ea390e3e244c4c5b8e1b099d3e57cde283182e6b46c5124'
$candidate=Get-Content -LiteralPath (Join-Path $kit 'Candidate.json') -Raw | ConvertFrom-Json
if($candidate.Run -ne 50543748813 -or $candidate.ProductHead -cne 'ca894326c31359c18c3d34082c9685bb8eff7b89' -or $candidate.Version -cne '1.0.5-rc.3' -or $candidate.PlainSha256 -ne $PlainSha256) {throw 'Wrong product pin.'}
# Load only the exact Core assembly from the reviewed universal binary: hash the bytes, then load those same bytes.
$library=Join-Path $kit 'Library\WinTool.Core.dll'
$coreBytes=[IO.File]::ReadAllBytes($library)
if((Get-BytesSha256 $coreBytes) -ne $CoreSha256) {throw 'Core library hash mismatch.'}
[void][Reflection.Assembly]::Load($coreBytes)
$admins=New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
$system=New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
$users=New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')
$installed=Join-Path $env:ProgramFiles 'PcNinja\WinTool\WinTool-by-PcNinja.exe'
$steps=New-Object 'Collections.Generic.List[object]'
$session=$null;$failure=$null;$result='REVIEW';$restoreError=$null
$oldEnv=@{};foreach($name in @('WINTOOL_DATA_ROOT','WINTOOL_UPDATE_FEED','WINTOOL_WAIT_FOR_PID','WINTOOL_NO_ELEVATION')) {
    $oldEnv[$name]=[Environment]::GetEnvironmentVariable($name,'Process');[Environment]::SetEnvironmentVariable($name,$null,'Process')
}
$ev=Join-Path $adminEvidence ($Phase+'-'+[DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')+'-'+[Guid]::NewGuid().ToString('N').Substring(0,6))
try {
    if(Is-Admin) {New-Item -ItemType Directory -Path $ev -Force | Out-Null}
    $os=Get-CimInstance Win32_OperatingSystem
    if(Is-Admin) {Save-Json ([pscustomobject]@{Caption=$os.Caption;Build=$os.BuildNumber;ProductType=$os.ProductType;Candidate=$candidate}) (Join-Path $ev 'identity.json')}
    if($os.ProductType -ne 1 -or [int]$os.BuildNumber -lt 18362) {throw ('Windows 10 1903+ or Windows 11 client required. Found '+$os.Caption+' build '+$os.BuildNumber)}
    if($Phase -eq 'Prepare') {
        if([string]::IsNullOrWhiteSpace($SnapshotLabel) -or [string]::IsNullOrWhiteSpace($StandardUserName)) {throw 'Provide the actual clean snapshot and existing standard local account name.'}
        foreach($path in @($installed,(Join-Path $state 'Session.json'),'HKLM:\SOFTWARE\PcNinja\WinTool','HKLM:\SOFTWARE\WOW6432Node\PcNinja\WinTool',(Join-Path $env:ProgramData 'PcNinja-WinTool'),(Join-Path $env:ProgramData 'PcNinja\WinTool'))) {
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
        New-Item -ItemType Directory -Path $ev -Force | Out-Null
        Observe-Product 'clean-cancel' '' 0 'Expect the original Install / Portable / Cancel question. Choose CANCEL.'
        Observe-Product 'explicit-portable' '--portable' 0 'Expect a normal portable main window, with NO chooser. Close it; do not scan/install/schedule.'
        foreach($arguments in @('--portable --json','--portable-chosen --json')) {$p=Start-Product $arguments;Assert-Exit $p 2 $arguments}
        Assert-Hash (Join-Path $kit 'Baseline\WinTool-by-PcNinja.msi') 'dafb39cae766e6bd63b9bd8625fb44c15b6999bc9554a17858f770606f049d3d'
        Run-Msi '/i' (Join-Path $kit 'Baseline\WinTool-by-PcNinja.msi') 'baseline-install'
        Write-Host 'Expect Update 1.0.4 to 1.0.5-rc.3. Choose NO. The installed 1.0.4 window must open; leave it OPEN. No installer.'
        $p=Start-Product
        Require-Yes 'Did you choose NO, and is the installed 1.0.4 window open now, without an installer? Leave it open.'
        $processes=@(Get-CimInstance Win32_Process -Filter "Name='WinTool-by-PcNinja.exe'" | Select-Object ProcessId,ParentProcessId,ExecutablePath,CommandLine)
        Save-Json $processes (Join-Path $ev 'older-no-processes.json')
        if(@($processes | Where-Object {$_.ExecutablePath -ieq $installed}).Count -ne 1 -or (Get-Item -LiteralPath $installed).VersionInfo.FileVersion -cne '1.0.4.9000') {throw 'older-no: the installed 1.0.4 process was not observed (Cancel also exits 0).'}
        Assert-NoLaunchInstaller $p.Id 'older-no'
        Read-Host 'Close the installed 1.0.4 window normally, then press Enter' | Out-Null
        Assert-Exit $p 0 'older-no'
        Wait-Quiet
        Observe-Product 'older-yes' '' 0 'Expect the SAME update question. Choose YES. Finish the one installer wizard with SCHEDULING DISABLED. Close any app opened at Finish. Do not scan or install Windows updates.'
        Assert-Hash $installed $PlainSha256
        Assert-NoTasks
        $session.OriginalFolder=[WinTool.Core.Updates.InstalledCopy]::ReadInstallFolder()
        $machine=[Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine','Registry64')
        try {$key=$machine.OpenSubKey('SOFTWARE\PcNinja\WinTool');try {$session.OriginalKind=$key.GetValueKind('InstallFolder').ToString()} finally {$key.Dispose()}} finally {$machine.Dispose()}
        Assert-InstallFolder $session.OriginalFolder $installed
        if(-not [WinTool.Core.Security.ProtectedMachineData]::IsProtectedExecutable($installed)) {throw ('Installed executable failed the protection check: '+$installed)}
        Observe-Installed 'admin-redirect'
        With-Lease {
            foreach($name in $session.FixtureNames) {
                $folder=Join-Path $session.Root $name
                if($name -like 'Unsafe*') {Set-LabDirectory $folder $users} else {Set-LabDirectory $folder}
                if($name -eq 'Missing') {continue}
                $variant=Fixture-Variant $name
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
            Save-Json ([pscustomobject]@{Root=$session.Root}) (Join-Path $state 'Session.json');Set-AdminOwner (Join-Path $state 'Session.json')
        }
        $result='PREPARE_PASS_STANDARD_USER_PENDING'
    } else {
        # The pointer lives in the admin-only State folder; the gate and Assert-NoUserWrite verified it.
        Assert-NoUserWrite (Join-Path $state 'Session.json')
        $pointer=Get-Content -LiteralPath (Join-Path $state 'Session.json') -Raw | ConvertFrom-Json
        Assert-RootPath $pointer.Root $env:ProgramFiles
        $statePath=Join-Path $pointer.Root 'Session.json'
        if(-not [WinTool.Core.Security.ProtectedMachineData]::IsProtectedExecutable($statePath)) {throw 'Untrusted session file.'}
        $session=Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
        if($session.Root -ine $pointer.Root -or $session.RunId -cne ([IO.Path]::GetFileName($pointer.Root).Substring(16))) {throw 'Session identity mismatch.'}
        foreach($fixture in $session.FixtureNames) {
            if($fixture -eq 'Missing') {Assert-MissingFolder $session.Root;continue}
            Assert-Hash (Fixture-Exe $fixture) (Get-FileHash -LiteralPath (Join-Path $kit ('Fixtures\'+(Fixture-Variant $fixture)+'.exe'))).Hash
        }
        if($Phase -eq 'StandardUser') {
            $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            if($sid -cne $session.UserSid -or $session.Status -cne 'STANDARD_USER_PENDING') {throw 'Wrong account or phase.'}
            # Refuse a UAC-filtered or nested administrator before any observation is recorded.
            $tokenSids=Get-TokenGroupSids
            if($tokenSids -contains 'S-1-5-32-544') {throw 'This token carries the Administrators SID (also deny-only); use a real standard account.'}
            $ev=Join-Path $session.Root ('UserEvidence\'+[Guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $ev | Out-Null
            Assert-Hash $installed $PlainSha256
            Observe-Installed 'standard-redirect'
            Observe-Product 'standard-uac-cancel' '' 0 'At the installed copy UAC credential prompt choose CANCEL. Confirm no alternate installer or portable main window opens. The launching parent may exit zero; this is an observation.'
            $unsafe=$false;$protected=$false
            try {$file=[IO.File]::Open((Fixture-Exe 'UnsafeSame'),'Open','ReadWrite','ReadWrite');$file.Dispose();$unsafe=$true} catch [UnauthorizedAccessException] {}
            try {$file=[IO.File]::Open((Fixture-Exe 'ProtectedNewer'),'Open','ReadWrite','ReadWrite');$file.Dispose();$protected=$true} catch [UnauthorizedAccessException] {}
            $proof=[pscustomobject]@{RunId=$session.RunId;UserSid=$sid;IsAdministrator=(Is-Admin);TokenHasAdministrators=($tokenSids -contains 'S-1-5-32-544');TokenGroupSids=$tokenSids;UnsafeWritable=$unsafe;ProtectedWritable=$protected;Result='PASS'}
            Assert-UserProof $proof $session.RunId $session.UserSid
            Save-Json $proof (Join-Path $session.Root 'UserEvidence\standard-user.json')
            $result='STANDARD_USER_PASS'
        } elseif($Phase -eq 'Recover') {
            New-Item -ItemType Directory -Path $ev -Force | Out-Null
            Restore-RegisteredFolder
            $result='REGISTRY_RESTORED_ONLY'
        } else {
            New-Item -ItemType Directory -Path $ev -Force | Out-Null
            if($session.Status -cne 'STANDARD_USER_PENDING') {throw 'Finish already ran or phase is invalid. Restore snapshot; do not repeat.'}
            $proof=[WinTool.Core.Security.ProtectedMachineData]::ReadUntrustedFile((Join-Path $session.Root 'UserEvidence\standard-user.json')) | ConvertFrom-Json
            Assert-UserProof $proof $session.RunId $session.UserSid
            Assert-Hash $installed $PlainSha256
            if([WinTool.Core.Updates.InstalledCopy]::ReadInstallFolder() -ine $session.OriginalFolder) {throw 'Registry not at its expected installed value; use Recover or restore snapshot.'}
            Fixture-Case 'UnsafeOlder' '' 0 'Expect Update / Portable / Cancel with unsafe path warning. Choose CANCEL.'
            Fixture-Case 'UnsafeSame' '' 0 'Expect only Portable (OK) / Cancel with unsafe path warning. Choose CANCEL.'
            Fixture-Case 'UnsafeNewer' '' 6 'Expect older-copy block only. Dismiss. Do not open that fixture.'
            foreach($flag in @('--portable','--portable-chosen')) {Fixture-Case 'ProtectedNewer' $flag 6 'Expect older-copy block; dismiss it.'}
            Fixture-Case 'ProtectedNewer' '' 6 'Expect older-copy block on self-update restart intent; dismiss it.' $true
            Fixture-Case 'ProtectedNewer' '' 0 '' $false $true
            Fixture-Case 'Failure' '' 6 'Expect installed-launch failure with path/reason. Dismiss. No installer or portable main window.'
            # Readable registered EXE with mismatched or absent version data: exit 6 for every launch intent.
            foreach($name in @('ProtectedInconsistent','ProtectedVersionless')) {
                Fixture-Case $name '' 6 'Expect the "could not verify the installed version" message with the path. Dismiss it. No chooser, installer or portable window.'
                foreach($flag in @('--portable','--portable-chosen')) {Fixture-Case $name $flag 6 'Expect the same verification message. Dismiss it. No portable window.'}
                Fixture-Case $name '' 6 'Expect the same verification message on self-update restart intent. Dismiss it.' $true
            }
            # Registered folder without the EXE: the original Install / Portable / Cancel chooser; Cancel exits 0.
            Wait-Quiet
            Assert-MissingFolder $session.Root
            Set-RegisteredFolder (Join-Path $session.Root 'Missing')
            try {
                $before=Snapshot-Boundary
                $p=Start-Product
                Write-Host 'Expect the original Install / Portable / Cancel question. Choose CANCEL.'
                Require-Yes 'Did the Install / Portable / Cancel question appear, and did you choose CANCEL?'
                Assert-Exit $p 0 'missing-file-cancel'
                Assert-NoLaunchInstaller $p.Id 'missing-file-cancel'
                Wait-Quiet
                Assert-MissingFolder $session.Root
                Assert-Boundary $before
            } finally {Restore-RegisteredFolder}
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
    if(Test-Path -LiteralPath $ev) {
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

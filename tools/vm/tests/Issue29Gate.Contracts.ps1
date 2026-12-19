$ErrorActionPreference='Stop'
Set-StrictMode -Version 2
# B1 contracts for Issue29-Gate.ps1 (Windows PowerShell 5.1, elevated CI runner).
# Only the gate's declarations are loaded; its script body never runs. Every fixture lives under a fresh
# temporary folder that stands in for Program Files. No product, helper, installer or registry code runs:
# the fixture "helper" only throws, and the starter below records instead of starting anything.
$gatePath=Join-Path $PSScriptRoot '..\Issue29-Gate.ps1'
$helperPath=Join-Path $PSScriptRoot '..\Issue29-Launch.ps1'
$builderPath=Join-Path $PSScriptRoot '..\Build-Issue29Kit.ps1'
foreach($path in @($gatePath,$helperPath,$builderPath)) {
    $tokens=$null;$errors=$null;$null=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$tokens,[ref]$errors)
    if(@($errors).Count) {throw ('Does not parse: '+$path+': '+($errors.Message -join '; '))}
}
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($gatePath,[ref]$tokens,[ref]$errors)
foreach($statement in $ast.EndBlock.Statements) {
    $declaration=$statement -is [Management.Automation.Language.FunctionDefinitionAst] -or
        ($statement -is [Management.Automation.Language.AssignmentStatementAst] -and $statement.Left.Extent.Text -like '$script:*')
    if($declaration) {. ([scriptblock]::Create($statement.Extent.Text))}
}
if(-not (Test-Elevated)) {throw 'Gate contracts need an elevated runner; GitHub Windows runners are elevated.'}

$count=0
function Expect-Refusal([string]$label,[scriptblock]$action,[string]$pattern) {
    $message=$null
    try {& $action | Out-Null} catch {$message=$_.Exception.Message}
    if($null -eq $message) {throw ($label+': unsafe input was accepted.')}
    if($message -notmatch $pattern) {throw ($label+': refused for the wrong reason: '+$message)}
    $script:count++
}
function Get-TextSha256([string]$text) {return Get-BytesSha256 ([Text.Encoding]::ASCII.GetBytes($text))}

$base=Join-Path ([IO.Path]::GetTempPath()) ('Issue29-GateContract-'+[Guid]::NewGuid().ToString('N'))
$programFiles=Join-Path $base 'ProgramFiles'
New-Item -ItemType Directory -Path $programFiles | Out-Null
try {
    $gateCopy=Join-Path $base 'Issue29-Gate.ps1'
    Copy-Item -LiteralPath $gatePath -Destination $gateCopy
    $payload="pinned product bytes`r`n"
    $helperText="throw 'The contract fixture helper must never run.'`r`n"
    $expected=@('A/one.bin','Issue29-Launch.ps1','SHA256SUMS.txt')
    $pins=@{'A/one.bin'=(Get-TextSha256 $payload)}
    $manifestText=((Get-TextSha256 $payload).ToLowerInvariant()+'  A/one.bin'+"`r`n"+(Get-TextSha256 $helperText).ToLowerInvariant()+'  Issue29-Launch.ps1'+"`r`n")
    $manifestSha=Get-TextSha256 $manifestText
    $good=[ordered]@{'A/one.bin'=$payload;'Issue29-Launch.ps1'=$helperText;'SHA256SUMS.txt'=$manifestText}
    Add-Type -AssemblyName System.IO.Compression
    function New-TestZip([object[]]$entries) {
        $path=Join-Path $base ('kit-'+[Guid]::NewGuid().ToString('N')+'.zip')
        $stream=[IO.File]::Open($path,'CreateNew','Write','None')
        try {
            $archive=New-Object IO.Compression.ZipArchive($stream,[IO.Compression.ZipArchiveMode]::Create,$true)
            try {
                foreach($pair in $entries) {
                    $writer=New-Object IO.StreamWriter($archive.CreateEntry($pair[0]).Open(),[Text.Encoding]::ASCII)
                    try {$writer.Write($pair[1])} finally {$writer.Dispose()}
                }
            } finally {$archive.Dispose()}
        } finally {$stream.Dispose()}
        return $path
    }
    function Get-GoodEntries {return @($good.Keys | ForEach-Object {,@($_,$good[$_])})}
    function Get-KitFolders {return @(Get-ChildItem -LiteralPath $programFiles -Directory | Select-Object -ExpandProperty Name)}
    function Install-Good {
        $zip=New-TestZip (Get-GoodEntries)
        return (Install-Kit $zip (Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash $manifestSha $gateCopy $programFiles $expected $pins).Root
    }
    $started=New-Object 'Collections.Generic.List[string]'
    $starter={param($helper,$arguments) $started.Add($helper);return 0}.GetNewClosure()
    $elevatedPhases=@('Prepare','Finish','Recover')
    function Assert-AllPhasesRefused([string]$label,[string]$root,[string]$pattern) {
        $before=$started.Count
        foreach($phase in $elevatedPhases) {
            Expect-Refusal ($label+' / '+$phase) {Invoke-GatedPhase $phase $root $manifestSha (Get-PhaseArguments $phase $manifestSha 'clean' 'tester') $true $programFiles $expected $pins $starter} $pattern
        }
        Expect-Refusal ($label+' / StandardUser') {Invoke-GatedPhase 'StandardUser' $root $manifestSha @() $false $programFiles $expected $pins $starter} $pattern
        if($started.Count -ne $before) {throw ($label+': the helper starter ran after a refused verification.')}
    }

    # Positive path: protected from creation, exact tree, gate copy, helper started only after verification.
    $root=Install-Good
    $acl=Get-Acl -LiteralPath $root
    if(-not $acl.AreAccessRulesProtected -or $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -cne 'S-1-5-32-544') {throw 'Kit root is not protected and owned by Administrators.'};$count++
    $users=@($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]) | Where-Object {$_.IdentityReference.Value -eq 'S-1-5-32-545'})
    if($users.Count -ne 1 -or ([int64]$users[0].FileSystemRights -band $script:WriteMask) -ne 0) {throw 'Users must have read and execute only.'};$count++
    if((Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $root 'Gate\Issue29-Gate.ps1')).Hash -cne (Get-FileHash -Algorithm SHA256 -LiteralPath $gatePath).Hash) {throw 'Gate copy differs.'};$count++
    foreach($phase in $elevatedPhases) {
        $arguments=Get-PhaseArguments $phase $manifestSha 'clean snapshot (1)' 'tester'
        if((Invoke-GatedPhase $phase $root $manifestSha $arguments $true $programFiles $expected $pins $starter) -ne 0) {throw 'Starter result lost.'}
        if($started[$started.Count-1] -cne (Join-Path $root 'Kit\Issue29-Launch.ps1')) {throw 'Wrong helper path.'}
        if($arguments -cnotcontains '-ManifestSha256' -or $arguments -cnotcontains $manifestSha) {throw 'Helper does not receive the manifest digest.'}
        $count++
    }
    Expect-Refusal 'StandardUser phase while elevated' {Invoke-GatedPhase 'StandardUser' $root $manifestSha @() $true $programFiles $expected $pins $starter} 'non-elevated'
    Expect-Refusal 'Elevated phase without elevation' {Invoke-GatedPhase 'Finish' $root $manifestSha @() $false $programFiles $expected $pins $starter} 'elevated'

    # Archive refusals: nothing may be created under Program Files.
    $foldersBefore=@(Get-KitFolders).Count
    $goodZip=New-TestZip (Get-GoodEntries)
    $goodZipSha=(Get-FileHash -Algorithm SHA256 -LiteralPath $goodZip).Hash
    Expect-Refusal 'Wrong ZIP digest' {Install-Kit $goodZip ('0'*64) $manifestSha $gateCopy $programFiles $expected $pins} 'ZIP does not match'
    Expect-Refusal 'Malformed ZIP digest' {Install-Kit $goodZip 'abc' $manifestSha $gateCopy $programFiles $expected $pins} '64-character'
    Expect-Refusal 'Wrong manifest digest' {Install-Kit $goodZip $goodZipSha ('0'*64) $gateCopy $programFiles $expected $pins} 'manifest digest'
    $variants=@(
        @('Unexpected entry',(@(Get-GoodEntries)+,@('B/extra.bin','x')),'Unexpected archive entry'),
        @('Parent traversal',(@(Get-GoodEntries)+,@('../escape.bin','x')),'Unsafe archive entry'),
        @('Drive path',(@(Get-GoodEntries)+,@('C:/escape.bin','x')),'Unsafe archive entry'),
        @('Duplicate entry',(@(Get-GoodEntries)+,@('A/one.bin','x')),'Duplicate archive entry'),
        @('Missing entry',@(Get-GoodEntries | Where-Object {$_[0] -ne 'A/one.bin'}),'missing kit files'),
        @('Entry differs from manifest',@(Get-GoodEntries | ForEach-Object {if($_[0] -eq 'Issue29-Launch.ps1') {,@($_[0],'Write-Host changed')} else {,$_}}),'does not match the manifest')
    )
    foreach($variant in $variants) {
        $zip=New-TestZip $variant[1]
        Expect-Refusal $variant[0] {Install-Kit $zip (Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash $manifestSha $gateCopy $programFiles $expected $pins} $variant[2]
    }
    $badPins=@{'A/one.bin'=('F'*64)}
    $zip=New-TestZip (Get-GoodEntries)
    Expect-Refusal 'Product pin mismatch' {Install-Kit $zip (Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash $manifestSha $gateCopy $programFiles $expected $badPins} 'Product pin mismatch'
    if(@(Get-KitFolders).Count -ne $foldersBefore) {throw 'A refused archive left a kit folder behind.'};$count++

    # Tampering after install: every phase, including Recover and StandardUser, refuses before the helper starts.
    $usersSid=New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')
    $tampering=@(
        @('Changed helper',{param($r) [IO.File]::AppendAllText((Join-Path $r 'Kit\Issue29-Launch.ps1'),'# changed')},'does not match the manifest'),
        @('Changed manifest',{param($r) [IO.File]::AppendAllText((Join-Path $r 'Kit\SHA256SUMS.txt'),"`r`n")},'manifest digest'),
        @('Replaced manifest and helper together',{param($r)
            $text="Write-Host 'replaced'`r`n";[IO.File]::WriteAllText((Join-Path $r 'Kit\Issue29-Launch.ps1'),$text)
            [IO.File]::WriteAllText((Join-Path $r 'Kit\SHA256SUMS.txt'),((Get-TextSha256 $payload).ToLowerInvariant()+'  A/one.bin'+"`r`n"+(Get-TextSha256 $text).ToLowerInvariant()+'  Issue29-Launch.ps1'+"`r`n"))},'manifest digest'),
        @('Unexpected kit file',{param($r) [IO.File]::WriteAllText((Join-Path $r 'Kit\extra.ps1'),'x')},'unexpected or missing files'),
        @('Removed kit file',{param($r) Remove-Item -LiteralPath (Join-Path $r 'Kit\A\one.bin')},'unexpected or missing files'),
        @('Extra root item',{param($r) [IO.File]::WriteAllText((Join-Path $r 'note.txt'),'x')},'unexpected or missing items'),
        @('Extra gate item',{param($r) [IO.File]::WriteAllText((Join-Path $r 'Gate\other.ps1'),'x')},'only the gate'),
        @('Users can write a kit file',{param($r) $p=Join-Path $r 'Kit\A\one.bin';$a=Get-Acl -LiteralPath $p;$a.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($usersSid,'Modify','Allow')));Set-Acl -LiteralPath $p -AclObject $a},'non-administrator can change'),
        @('Users can write State',{param($r) $p=Join-Path $r 'State';$a=Get-Acl -LiteralPath $p;$a.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($usersSid,'Modify','ContainerInherit,ObjectInherit','None','Allow')));Set-Acl -LiteralPath $p -AclObject $a},'non-administrator can change'),
        @('Users can write Evidence',{param($r) $p=Join-Path $r 'Evidence';$a=Get-Acl -LiteralPath $p;$a.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($usersSid,'Write','Allow')));Set-Acl -LiteralPath $p -AclObject $a},'non-administrator can change'),
        @('Inherited root permissions',{param($r) $a=Get-Acl -LiteralPath $r;$a.SetAccessRuleProtection($false,$true);Set-Acl -LiteralPath $r -AclObject $a},'Inherited permissions'),
        @('Kit folder redirected by a junction',{param($r)
            $elsewhere=Join-Path $base ('Elsewhere-'+[Guid]::NewGuid().ToString('N'));New-Item -ItemType Directory -Path $elsewhere | Out-Null
            Copy-Item -LiteralPath (Join-Path $r 'Kit\A\one.bin') -Destination $elsewhere
            [IO.Directory]::Delete((Join-Path $r 'Kit\A'),$true)
            & cmd.exe /c mklink /J (Join-Path $r 'Kit\A') $elsewhere | Out-Null
            if($LASTEXITCODE -ne 0) {throw 'Could not create the junction fixture.'}},'Link or reparse point')
    )
    foreach($case in $tampering) {
        $root=Install-Good
        & $case[1] $root
        Assert-AllPhasesRefused $case[0] $root $case[2]
    }
    $root=Install-Good
    $outside=Join-Path $base 'PcNinja-Issue29-Kit-0123456789abcdef0123456789abcdef'
    Expect-Refusal 'Kit root outside Program Files' {Assert-KitTree $outside $manifestSha $expected $pins $programFiles} 'directly under Program Files'
    Expect-Refusal 'Kit root with a foreign name' {Assert-KitTree (Join-Path $programFiles 'Other') $manifestSha $expected $pins $programFiles} 'directly under Program Files'
    Expect-Refusal 'Wrong manifest digest at run time' {Invoke-GatedPhase 'Recover' $root ('0'*64) @() $true $programFiles $expected $pins $starter} 'manifest digest'
    Expect-Refusal 'Snapshot label with a quote' {Get-PhaseArguments 'Prepare' $manifestSha 'a"b' 'tester'} 'SnapshotLabel'
    Expect-Refusal 'User name with a space' {Get-PhaseArguments 'Prepare' $manifestSha 'clean' 'a b'} 'StandardUserName'

    # Real constants: twelve kit files, four shipped product pins, the plain EXE kept out of both.
    if($script:KitFiles.Count -ne 14 -or @($script:KitFiles | Where-Object {$_ -like 'Fixtures/*.exe'}).Count -ne 5 -or $script:ProductPins.Count -ne 4) {throw 'Gate kit list or product pins changed shape.'};$count++
    $helperText=[IO.File]::ReadAllText($helperPath)
    foreach($pin in $script:ProductPins.Values) {if($helperText.IndexOf($pin,[StringComparison]::OrdinalIgnoreCase) -lt 0) {throw ('Helper and gate pins disagree: '+$pin)}};$count++
    if(($script:ProductPins.Values -join '|') -match 'E957696C233A2D6FCA3CBE7465C3D1046D8CA753083088D3A2910DEBA0937530') {throw 'The plain EXE must not be a kit pin.'};$count++
    # Helper order: protection and manifest checks first, then hash the Core bytes, then load those bytes.
    $guard=$helperText.IndexOf('{Assert-NoUserWrite $path}')
    $manifest=$helperText.IndexOf('does not match the published manifest digest')
    $hash=$helperText.IndexOf('(Get-BytesSha256 $coreBytes) -ne $CoreSha256')
    $load=$helperText.IndexOf('[Reflection.Assembly]::Load($coreBytes)')
    if($guard -lt 0 -or $manifest -lt 0 -or $hash -lt 0 -or $load -lt 0 -or -not ($guard -lt $manifest -and $manifest -lt $hash -and $hash -lt $load)) {throw 'Helper must verify protection and manifest, hash Core bytes, then load those bytes.'};$count++
    if($helperText -match 'Add-Type\s+-Path' -or $helperText -match 'candidate\.PlainSha256\)' -or $helperText -match "Assert-Hash \`$installed \`$candidate") {throw 'Helper loads Core by path or trusts Candidate.json for the plain EXE.'};$count++
    if($helperText -match 'C:\\WinTool-Issue29') {throw 'Helper still accepts the unprotected extraction folder.'};$count++
    $builderText=[IO.File]::ReadAllText($builderPath)
    if($builderText -notmatch "Join-Path \`$publish 'Issue29-Gate.ps1'" -or $builderText -match "Join-Path \`$output 'Issue29-Gate.ps1'") {throw 'The builder must deliver the gate beside the ZIP, never inside.'};$count++
} finally {
    Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ('Issue29 gate contracts PASS: '+$count+' cases. Only temporary fixtures were changed; no product, helper, installer or registry code ran.')

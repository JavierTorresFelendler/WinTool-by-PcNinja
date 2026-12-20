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
    $gateBytes=[IO.File]::ReadAllBytes($gatePath)
    $gateSha=Get-BytesSha256 $gateBytes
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
        return (Install-Kit $zip (Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash $manifestSha $gateBytes $gateSha $programFiles $expected $pins).Root
    }
    $started=New-Object 'Collections.Generic.List[string]'
    $starter={param($helper,$arguments) $started.Add($helper);return 0}.GetNewClosure()
    $elevatedPhases=@('Prepare','Finish','Recover')
    function Assert-AllPhasesRefused([string]$label,[string]$root,[string]$pattern) {
        $before=$started.Count
        foreach($phase in $elevatedPhases) {
            Expect-Refusal ($label+' / '+$phase) {Invoke-GatedPhase $phase $root $manifestSha $gateSha (Get-PhaseArguments $phase $manifestSha 'clean' 'tester') $true $programFiles $expected $pins $starter} $pattern
        }
        Expect-Refusal ($label+' / StandardUser') {Invoke-GatedPhase 'StandardUser' $root $manifestSha $gateSha @() $false $programFiles $expected $pins $starter} $pattern
        if($started.Count -ne $before) {throw ($label+': the helper starter ran after a refused verification.')}
    }

    # Positive path: protected from creation, exact tree, gate copy, helper started only after verification.
    $root=Install-Good
    $acl=Get-Acl -LiteralPath $root
    if(-not $acl.AreAccessRulesProtected -or $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -cne 'S-1-5-32-544') {throw 'Kit root is not protected and owned by Administrators.'};$count++
    $users=@($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]) | Where-Object {$_.IdentityReference.Value -eq 'S-1-5-32-545'})
    if($users.Count -ne 1 -or ([int64]$users[0].FileSystemRights -band $script:WriteMask) -ne 0) {throw 'Users must have read and execute only.'};$count++
    if((Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $root 'Gate\Issue29-Gate.ps1')).Hash -cne $gateSha) {throw 'Gate copy differs from GateSha256.'};$count++
    foreach($phase in $elevatedPhases) {
        $arguments=Get-PhaseArguments $phase $manifestSha 'clean snapshot (1)' 'tester'
        if((Invoke-GatedPhase $phase $root $manifestSha $gateSha $arguments $true $programFiles $expected $pins $starter) -ne 0) {throw 'Starter result lost.'}
        if($started[$started.Count-1] -cne (Join-Path $root 'Kit\Issue29-Launch.ps1')) {throw 'Wrong helper path.'}
        if($arguments -cnotcontains '-ManifestSha256' -or $arguments -cnotcontains $manifestSha) {throw 'Helper does not receive the manifest digest.'}
        $count++
    }
    Expect-Refusal 'StandardUser phase while elevated' {Invoke-GatedPhase 'StandardUser' $root $manifestSha $gateSha @() $true $programFiles $expected $pins $starter} 'non-elevated'
    Expect-Refusal 'Elevated phase without elevation' {Invoke-GatedPhase 'Finish' $root $manifestSha $gateSha @() $false $programFiles $expected $pins $starter} 'elevated'

    # Archive refusals: nothing may be created under Program Files.
    $foldersBefore=@(Get-KitFolders).Count
    $goodZip=New-TestZip (Get-GoodEntries)
    $goodZipSha=(Get-FileHash -Algorithm SHA256 -LiteralPath $goodZip).Hash
    Expect-Refusal 'Wrong ZIP digest' {Install-Kit $goodZip ('0'*64) $manifestSha $gateBytes $gateSha $programFiles $expected $pins} 'ZIP does not match'
    Expect-Refusal 'Malformed ZIP digest' {Install-Kit $goodZip 'abc' $manifestSha $gateBytes $gateSha $programFiles $expected $pins} '64-character'
    Expect-Refusal 'Wrong manifest digest' {Install-Kit $goodZip $goodZipSha ('0'*64) $gateBytes $gateSha $programFiles $expected $pins} 'manifest digest'
    # Gate bytes that differ from GateSha256 are refused before the ZIP is read or anything is created.
    $changedGate=[byte[]]($gateBytes+[byte]0x20)
    Expect-Refusal 'Changed gate bytes' {Install-Kit $goodZip $goodZipSha $manifestSha $changedGate $gateSha $programFiles $expected $pins} 'GateSha256'
    Expect-Refusal 'Wrong GateSha256' {Install-Kit $goodZip $goodZipSha $manifestSha $gateBytes ('0'*64) $programFiles $expected $pins} 'GateSha256'
    Expect-Refusal 'Malformed GateSha256' {Install-Kit $goodZip $goodZipSha $manifestSha $gateBytes 'abc' $programFiles $expected $pins} '64-character'
    Expect-Refusal 'Missing gate bytes' {Install-Kit $goodZip $goodZipSha $manifestSha $null $gateSha $programFiles $expected $pins} 'GateSha256'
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
        Expect-Refusal $variant[0] {Install-Kit $zip (Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash $manifestSha $gateBytes $gateSha $programFiles $expected $pins} $variant[2]
    }
    $badPins=@{'A/one.bin'=('F'*64)}
    $zip=New-TestZip (Get-GoodEntries)
    Expect-Refusal 'Product pin mismatch' {Install-Kit $zip (Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash $manifestSha $gateBytes $gateSha $programFiles $expected $badPins} 'Product pin mismatch'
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
        @('Changed kit gate copy',{param($r) [IO.File]::AppendAllText((Join-Path $r 'Gate\Issue29-Gate.ps1'),'# changed')},'gate copy does not match GateSha256'),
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
    $before=$started.Count
    foreach($phase in @('Prepare','Finish','Recover')) {
        Expect-Refusal ('Wrong GateSha256 / '+$phase) {Invoke-GatedPhase $phase $root $manifestSha ('0'*64) @() $true $programFiles $expected $pins $starter} 'gate copy does not match GateSha256'
        Expect-Refusal ('Malformed GateSha256 / '+$phase) {Invoke-GatedPhase $phase $root $manifestSha 'abc' @() $true $programFiles $expected $pins $starter} '64-character'
    }
    Expect-Refusal 'Wrong GateSha256 / StandardUser' {Invoke-GatedPhase 'StandardUser' $root $manifestSha ('0'*64) @() $false $programFiles $expected $pins $starter} 'gate copy does not match GateSha256'
    if($started.Count -ne $before) {throw 'The helper starter ran after a refused gate digest.'};$count++
    Expect-Refusal 'Wrong manifest digest at run time' {Invoke-GatedPhase 'Recover' $root ('0'*64) $gateSha @() $true $programFiles $expected $pins $starter} 'manifest digest'
    Expect-Refusal 'Snapshot label with a quote' {Get-PhaseArguments 'Prepare' $manifestSha 'a"b' 'tester'} 'SnapshotLabel'
    Expect-Refusal 'User name with a space' {Get-PhaseArguments 'Prepare' $manifestSha 'clean' 'a b'} 'StandardUserName'

    # Bootstrap: the exact block from ISSUE-29-KIT.md, run in a child Windows PowerShell 5.1 with a fake
    # Program Files. The stand-in gate only records that it ran; a refused digest must leave no trace.
    $readme=[IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\..\docs\testing\ISSUE-29-KIT.md'))
    $match=[regex]::Match($readme,'<!-- issue29-bootstrap:start -->\s*```powershell\r?\n(?<code>.*?)\r?\n\s*```\s*<!-- issue29-bootstrap:end -->','Singleline')
    if(-not $match.Success) {throw 'Reviewed bootstrap block not found in ISSUE-29-KIT.md.'}
    $bootstrap=$match.Groups['code'].Value
    # Windows recomputes %ProgramFiles% for every new process, so the one Program Files lookup is the only
    # text the test replaces; everything else runs exactly as reviewed.
    $lookup="`$programFiles=[Environment]::GetFolderPath('ProgramFiles')"
    if(([regex]::Matches($bootstrap,[regex]::Escape($lookup))).Count -ne 1 -or $bootstrap -match '\$env:ProgramFiles') {throw 'The bootstrap must look up Program Files exactly once.'}
    $bootPF=Join-Path $base 'BootProgramFiles';New-Item -ItemType Directory -Path $bootPF | Out-Null
    $work=Join-Path $base 'Delivered';New-Item -ItemType Directory -Path $work | Out-Null
    $standIn="Set-Content -LiteralPath `$env:ISSUE29_BOOT_MARKER -Value (@(`$PSCommandPath)+@(`$args)) -Encoding ASCII`r`nexit 0`r`n"
    $standInPath=Join-Path $work 'Issue29-Gate.ps1'
    [IO.File]::WriteAllText($standInPath,$standIn,[Text.Encoding]::ASCII)
    [IO.File]::WriteAllBytes((Join-Path $work 'Issue29-Kit.zip'),[byte[]](1,2,3))
    $standInSha=Get-BytesSha256 ([IO.File]::ReadAllBytes($standInPath))
    $marker=Join-Path $base 'boot-marker.txt'
    function Invoke-Bootstrap([string]$digest) {
        $file=Join-Path $base ('bootstrap-'+[Guid]::NewGuid().ToString('N')+'.ps1')
        [IO.File]::WriteAllText($file,$bootstrap.Replace($lookup,"`$programFiles='"+$bootPF+"'").Replace('<GateSha256>',$digest).Replace('<ZipSha256>',('A'*64)).Replace('<ManifestSha256>',$manifestSha),[Text.Encoding]::ASCII)
        $info=New-Object Diagnostics.ProcessStartInfo((Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'))
        $info.Arguments='-NoProfile -ExecutionPolicy Bypass -File "'+$file+'"'
        $info.UseShellExecute=$false;$info.WorkingDirectory=$work
        $info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true
        $info.EnvironmentVariables['ISSUE29_BOOT_MARKER']=$marker
        $process=[Diagnostics.Process]::Start($info)
        try {$text=$process.StandardOutput.ReadToEnd()+$process.StandardError.ReadToEnd();$process.WaitForExit();return [pscustomobject]@{Code=$process.ExitCode;Text=$text}} finally {$process.Dispose()}
    }
    function Expect-BootstrapRefusal([string]$label,[string]$digest,[string]$pattern) {
        $result=Invoke-Bootstrap $digest
        if($result.Code -eq 0) {throw ($label+': the bootstrap accepted an unverified gate.')}
        if($result.Text -notmatch $pattern) {throw ($label+': refused for the wrong reason: '+$result.Text)}
        if(Test-Path -LiteralPath $marker) {throw ($label+': gate code ran before its digest was verified.')}
        if(@(Get-ChildItem -LiteralPath $bootPF -Force).Count) {throw ($label+': the bootstrap created a folder before verification.')}
        $script:count++
    }
    Expect-BootstrapRefusal 'Bootstrap with a wrong GateSha256' ('0'*64) 'Gate digest mismatch'
    Expect-BootstrapRefusal 'Bootstrap with the placeholder left in' '<GateSha256>' 'full GateSha256'
    Expect-BootstrapRefusal 'Bootstrap with a truncated GateSha256' $standInSha.Substring(0,63) 'full GateSha256'
    Add-Content -LiteralPath $standInPath -Value '# changed after the digest was published'
    Expect-BootstrapRefusal 'Bootstrap with changed gate bytes' $standInSha 'Gate digest mismatch'
    [IO.File]::WriteAllText($standInPath,$standIn,[Text.Encoding]::ASCII)
    $result=Invoke-Bootstrap $standInSha.ToLowerInvariant()
    if($result.Code -ne 0 -or -not (Test-Path -LiteralPath $marker)) {throw ('Bootstrap did not start the verified gate: '+$result.Text)};$count++
    $recorded=@(Get-Content -LiteralPath $marker)
    $boots=@(Get-ChildItem -LiteralPath $bootPF -Directory)
    if($boots.Count -ne 1 -or $boots[0].Name -cnotmatch $script:BootPattern) {throw 'Bootstrap must create exactly one Boot folder.'};$count++
    $bootGate=Join-Path $boots[0].FullName 'Issue29-Gate.ps1'
    # Compare names, not full strings: the runner's temp path may be in 8.3 form.
    if([IO.Path]::GetFileName($recorded[0]) -cne 'Issue29-Gate.ps1' -or [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($recorded[0])) -cne $boots[0].Name) {throw ('The bootstrap ran something other than its verified copy: '+$recorded[0])};$count++
    if($recorded -cnotcontains '-GateSha256' -or $recorded -cnotcontains $standInSha.ToLowerInvariant() -or $recorded -cnotcontains 'Install') {throw 'Gate did not receive Install and GateSha256.'};$count++
    if((Get-FileHash -Algorithm SHA256 -LiteralPath $bootGate).Hash -cne $standInSha) {throw 'Bootstrap copy differs from the verified bytes.'};$count++
    Assert-ProtectedItem $boots[0].FullName $true
    $bootUsers=@((Get-Acl -LiteralPath $boots[0].FullName).GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]) | Where-Object {$_.IdentityReference.Value -notin @('S-1-5-32-544','S-1-5-18')})
    if($bootUsers.Count) {throw 'Bootstrap folder must be Administrators and SYSTEM only.'};$count++
    # Run bootstrap: the exact README block hashes the installed gate before starting it, on every phase.
    $runMatch=[regex]::Match($readme,'<!-- issue29-run:start -->\s*```powershell\r?\n(?<code>.*?)\r?\n\s*```\s*<!-- issue29-run:end -->','Singleline')
    if(-not $runMatch.Success) {throw 'Reviewed run bootstrap block not found in ISSUE-29-KIT.md.'}
    $runBootstrap=$runMatch.Groups['code'].Value
    if($runBootstrap.IndexOf('ReadAllBytes($gate)') -lt 0 -or $runBootstrap.IndexOf('ReadAllBytes($gate)') -gt $runBootstrap.IndexOf('-File $gate')) {throw 'The run bootstrap must hash the gate before starting it.'};$count++
    $runKit=Join-Path $base 'RunKit';New-Item -ItemType Directory -Path (Join-Path $runKit 'Gate') | Out-Null
    $runGate=Join-Path $runKit 'Gate\Issue29-Gate.ps1'
    [IO.File]::WriteAllText($runGate,$standIn,[Text.Encoding]::ASCII)
    function Invoke-RunBootstrap([string]$phase,[string]$digest) {
        $file=Join-Path $base ('run-'+[Guid]::NewGuid().ToString('N')+'.ps1')
        [IO.File]::WriteAllText($file,$runBootstrap.Replace('<kit>',$runKit).Replace('<Phase>',$phase).Replace('<GateSha256>',$digest).Replace('<ManifestSha256>',$manifestSha),[Text.Encoding]::ASCII)
        $info=New-Object Diagnostics.ProcessStartInfo((Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'))
        $info.Arguments='-NoProfile -ExecutionPolicy Bypass -File "'+$file+'"'
        $info.UseShellExecute=$false;$info.WorkingDirectory=$base
        $info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true
        $info.EnvironmentVariables['ISSUE29_BOOT_MARKER']=$marker
        $process=[Diagnostics.Process]::Start($info)
        try {$text=$process.StandardOutput.ReadToEnd()+$process.StandardError.ReadToEnd();$process.WaitForExit();return [pscustomobject]@{Code=$process.ExitCode;Text=$text}} finally {$process.Dispose()}
    }
    foreach($phase in @('Prepare','StandardUser','Finish','Recover')) {
        Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
        $result=Invoke-RunBootstrap $phase $standInSha
        if($result.Code -ne 0 -or -not (Test-Path -LiteralPath $marker)) {throw ('Run bootstrap did not start the verified gate for '+$phase+': '+$result.Text)}
        $recorded=@(Get-Content -LiteralPath $marker)
        if($recorded -cnotcontains $phase -or $recorded -cnotcontains '-GateSha256' -or $recorded -cnotcontains $standInSha -or $recorded -cnotcontains 'Run') {throw ('Gate did not receive Run, the phase and GateSha256: '+$phase)}
        $count++
    }
    Remove-Item -LiteralPath $marker -Force
    function Expect-RunRefusal([string]$label,[string]$phase,[string]$digest,[string]$pattern) {
        $result=Invoke-RunBootstrap $phase $digest
        if($result.Code -eq 0) {throw ($label+': the run bootstrap started an unverified gate.')}
        if($result.Text -notmatch $pattern) {throw ($label+': refused for the wrong reason: '+$result.Text)}
        if(Test-Path -LiteralPath $marker) {throw ($label+': gate code ran before its digest was verified.')}
        $script:count++
    }
    [IO.File]::AppendAllText($runGate,'# changed after install')
    foreach($phase in @('Prepare','StandardUser','Finish','Recover')) {
        Expect-RunRefusal ('Run bootstrap with a changed installed gate / '+$phase) $phase $standInSha 'Installed gate digest mismatch'
    }
    [IO.File]::WriteAllText($runGate,$standIn,[Text.Encoding]::ASCII)
    Expect-RunRefusal 'Run bootstrap with a wrong GateSha256' 'Recover' ('0'*64) 'Installed gate digest mismatch'
    Expect-RunRefusal 'Run bootstrap with the placeholder left in' 'Finish' '<GateSha256>' 'full GateSha256'
    Expect-RunRefusal 'Run bootstrap with an unknown phase' 'Install' $standInSha 'Phase must be'
    Expect-RunRefusal 'Run bootstrap with the phase placeholder left in' '<Phase>' $standInSha 'Phase must be'
    $readmeText=$readme -replace '(?s)<!-- issue29-(bootstrap|run):start -->.*?<!-- issue29-(bootstrap|run):end -->',''
    if($readmeText -match '-File\s+<gate>|-File\s+\$gate|Issue29-Gate\.ps1"?\s+-Action') {throw 'The README still starts the gate outside the reviewed bootstraps.'};$count++
    # The gate's own re-check (defense in depth) accepts only that copy with matching bytes.
    if((Get-BytesSha256 (Read-VerifiedGate $bootGate $standInSha $bootPF)) -cne $standInSha) {throw 'Verified gate bytes lost.'};$count++
    Expect-Refusal 'Gate re-check with a wrong GateSha256' {Read-VerifiedGate $bootGate ('0'*64) $bootPF} 'GateSha256'
    Expect-Refusal 'Gate run from the delivery folder' {Read-VerifiedGate $standInPath $standInSha $bootPF} 'bootstrap copy'
    Expect-Refusal 'Gate run from another Program Files' {Read-VerifiedGate $bootGate $standInSha $programFiles} 'bootstrap copy'
    [IO.File]::WriteAllText((Join-Path $boots[0].FullName 'extra.txt'),'x')
    Expect-Refusal 'Extra file beside the bootstrap copy' {Read-VerifiedGate $bootGate $standInSha $bootPF} 'only the gate'
    Remove-Item -LiteralPath (Join-Path $boots[0].FullName 'extra.txt') -Force
    $original=[IO.File]::ReadAllBytes($bootGate)
    [IO.File]::AppendAllText($bootGate,' ')
    Expect-Refusal 'Bootstrap copy changed after verification' {Read-VerifiedGate $bootGate $standInSha $bootPF} 'GateSha256'
    [IO.File]::WriteAllBytes($bootGate,$original)
    $unsafe=Get-Acl -LiteralPath $boots[0].FullName
    $unsafe.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')),'Modify','ContainerInherit,ObjectInherit','None','Allow')))
    Set-Acl -LiteralPath $boots[0].FullName -AclObject $unsafe
    Expect-Refusal 'User-writable bootstrap folder' {Read-VerifiedGate $bootGate $standInSha $bootPF} 'non-administrator'

    # Real constants: fourteen kit files, four shipped product pins, the plain EXE kept out of both.
    if($script:KitFiles.Count -ne 14 -or @($script:KitFiles | Where-Object {$_ -like 'Fixtures/*.exe'}).Count -ne 5 -or $script:ProductPins.Count -ne 4) {throw 'Gate kit list or product pins changed shape.'};$count++
    $helperText=[IO.File]::ReadAllText($helperPath)
    foreach($pin in $script:ProductPins.Values) {if($helperText.IndexOf($pin,[StringComparison]::OrdinalIgnoreCase) -lt 0) {throw ('Helper and gate pins disagree: '+$pin)}};$count++
    if(($script:ProductPins.Values -join '|') -match '7384A76170990A02DFEE94F0D81978EE870534175B78EF24C84205568AB5DF26') {throw 'The plain EXE must not be a kit pin.'};$count++
    # Helper order: protection and manifest checks first, then hash the Core bytes, then load those bytes.
    $guard=$helperText.IndexOf('{Assert-NoUserWrite $path}')
    $manifest=$helperText.IndexOf('does not match the published manifest digest')
    $hash=$helperText.IndexOf('(Get-BytesSha256 $coreBytes) -ne $CoreSha256')
    $load=$helperText.IndexOf('[Reflection.Assembly]::Load($coreBytes)')
    if($guard -lt 0 -or $manifest -lt 0 -or $hash -lt 0 -or $load -lt 0 -or -not ($guard -lt $manifest -and $manifest -lt $hash -and $hash -lt $load)) {throw 'Helper must verify protection and manifest, hash Core bytes, then load those bytes.'};$count++
    if($helperText -match 'Add-Type\s+-Path' -or $helperText -match 'candidate\.PlainSha256\)' -or $helperText -match "Assert-Hash \`$installed \`$candidate") {throw 'Helper loads Core by path or trusts Candidate.json for the plain EXE.'};$count++
    if($helperText -match 'C:\\WinTool-Issue29') {throw 'Helper still accepts the unprotected extraction folder.'};$count++
    $gateText=[IO.File]::ReadAllText($gatePath)
    $read=$gateText.IndexOf('$gateBytes=Read-VerifiedGate $self $GateSha256 $programFiles')
    $install=$gateText.IndexOf('$installed=Install-Kit $ZipPath $ZipSha256 $ManifestSha256 $gateBytes $GateSha256')
    if($read -lt 0 -or $install -lt $read -or $gateText -match 'ReadAllBytes\(\$gateSource\)') {throw 'Install must verify the gate bytes, then pass those same bytes to Install-Kit.'};$count++
    $builderText=[IO.File]::ReadAllText($builderPath)
    if($builderText -notmatch "Join-Path \`$publish 'Issue29-Gate.ps1'" -or $builderText -match "Join-Path \`$output 'Issue29-Gate.ps1'") {throw 'The builder must deliver the gate beside the ZIP, never inside.'};$count++
} finally {
    Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ('Issue29 gate contracts PASS: '+$count+' cases. Only temporary fixtures were changed; no product, helper, installer or registry code ran.')

$ErrorActionPreference='Stop'
Set-StrictMode -Version 2
$helper=Join-Path $PSScriptRoot '..\Issue29-Launch.ps1'
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($helper,[ref]$tokens,[ref]$errors)
if(@($errors).Count) {throw ($errors.Message -join '; ')}
# Load only pure declarations from the real helper. Its script body never runs.
foreach($name in @('Resolve-KitPath','Assert-RootPath','Assert-UserProof','Fixture-Variant','Assert-InstallFolder')) {
    $definition=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
    if($null -eq $definition) {throw ('Missing contract function '+$name)}
    . ([scriptblock]::Create($definition.Extent.Text))
}
$count=0
function Reject([scriptblock]$action) {
    $failed=$false;try {& $action | Out-Null} catch {$failed=$true}
    if(-not $failed) {throw 'Unsafe contract accepted.'}
    $script:count++
}
$folder='C:\Program Files\PcNinja\WinTool'
$exe=$folder+'\WinTool-by-PcNinja.exe'
foreach($registered in @($folder,($folder+'\'),($folder.ToLowerInvariant()+'\'))) {
    Assert-InstallFolder $registered $exe
    $count++
}
foreach($registered in @($null,'',($folder+'2'),($folder+'\Other\'),($folder+'\..\WinTool\'),($folder+'\\'),'WinTool\')) {
    Reject {Assert-InstallFolder $registered $exe}
}
if((Resolve-KitPath 'C:\Lab' 'Candidate/WinTool.exe') -cne 'C:\Lab\Candidate\WinTool.exe') {throw 'Valid relative path rejected.'};$count++
foreach($path in @('..\escape.exe','..\LabOther\escape.exe','C:\outside.exe','\\server\share\x.exe','C:relative.exe')) {Reject {Resolve-KitPath 'C:\Lab' $path}}
Assert-RootPath 'C:\Program Files\PcNinja-Issue29-0123456789abcdef0123456789abcdef' 'C:\Program Files';$count++
foreach($path in @('C:\Program Files\PcNinja-Issue29-bad','C:\Other\PcNinja-Issue29-0123456789abcdef0123456789abcdef','C:\Program Files\Other\PcNinja-Issue29-0123456789abcdef0123456789abcdef')) {Reject {Assert-RootPath $path 'C:\Program Files'}}
function New-Proof {[pscustomobject]@{RunId='run';UserSid='sid';IsAdministrator=$false;TokenHasAdministrators=$false;TokenGroupSids=@('S-1-1-0','S-1-5-32-545','S-1-5-11');UnsafeWritable=$true;ProtectedWritable=$false;Result='PASS'}}
Assert-UserProof (New-Proof) 'run' 'sid';$count++
foreach($field in @('RunId','UserSid','IsAdministrator','TokenHasAdministrators','UnsafeWritable','ProtectedWritable','Result')) {
    $proof=New-Proof
    $proof.$field=if($proof.$field -is [bool]) {-not $proof.$field} else {'wrong'}
    Reject {Assert-UserProof $proof 'run' 'sid'}
}
# R3: every field is required, and the token group list must exist and exclude Administrators (also deny-only).
foreach($field in @('RunId','UserSid','IsAdministrator','TokenHasAdministrators','TokenGroupSids','UnsafeWritable','ProtectedWritable','Result')) {
    $proof=New-Proof;$proof.PSObject.Properties.Remove($field)
    Reject {Assert-UserProof $proof 'run' 'sid'}
}
foreach($groups in @(@(),$null,@('S-1-1-0','S-1-5-32-544'),@('S-1-5-32-544'),@('S-1-1-0',$null),@('S-1-1-0','Administrators'),@('S-1-1-0',5))) {
    $proof=New-Proof;$proof.TokenGroupSids=$groups
    Reject {Assert-UserProof $proof 'run' 'sid'}
}
Reject {Assert-UserProof $null 'run' 'sid'}
foreach($pair in @(@('UnsafeOlder','OLDER'),@('UnsafeSame','SAME'),@('UnsafeNewer','NEWER'),@('ProtectedNewer','NEWER'),@('Failure','SAME'),@('Changing','OLDER'),@('ProtectedInconsistent','INCONSISTENT'),@('ProtectedVersionless','VERSIONLESS'))) {
    if((Fixture-Variant $pair[0]) -cne $pair[1]) {throw 'Wrong fixture version selection.'};$count++
}
# Missing has no executable on purpose; asking for its variant must fail rather than copy a file.
foreach($name in @('Unknown','Missing','unsafeolder')) {Reject {Fixture-Variant $name}}
$build=Join-Path $PSScriptRoot '..\Build-Issue29Kit.ps1'
$tokens=$null;$errors=$null;$null=[Management.Automation.Language.Parser]::ParseFile($build,[ref]$tokens,[ref]$errors)
if(@($errors).Count) {throw 'Kit factory does not parse.'};$count++
$buildAst=[Management.Automation.Language.Parser]::ParseFile($build,[ref]$tokens,[ref]$errors)
foreach($name in @('Get-FixtureSpecs','New-FixtureExe','Assert-CommittedCopy')) {
    $definition=$buildAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
    if($null -eq $definition) {throw ('Missing kit factory function '+$name)}
    . ([scriptblock]::Create($definition.Extent.Text))
}
$specs=Get-FixtureSpecs
if((@($specs.Keys) -join ',') -cne 'OLDER,SAME,NEWER,INCONSISTENT,VERSIONLESS') {throw 'Fixture set changed.'};$count++
# The product must refuse these two: InstalledCopy.TryReadVersion needs ProductVersion and FileVersion to agree.
if($specs['INCONSISTENT'][0] -cne '1.0.5.9000' -or $specs['INCONSISTENT'][1] -cne '1.0.4' -or $specs['VERSIONLESS'][0] -cne '' -or $specs['VERSIONLESS'][1] -cne '') {throw 'Invalid-metadata fixtures changed meaning.'};$count++
# R4 provenance: a committed file passes; a changed copy and an uncommitted path are refused.
$repo=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
$provenance=Join-Path ([IO.Path]::GetTempPath()) ('Issue29-Provenance-'+[Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $provenance | Out-Null
try {
    $copy=Join-Path $provenance 'Issue29-Launch.ps1'
    Copy-Item -LiteralPath $helper -Destination $copy
    $committed=(& git -C $repo rev-parse 'HEAD:tools/vm/Issue29-Launch.ps1')
    $working=(& git -C $repo hash-object '--path=tools/vm/Issue29-Launch.ps1' -- $helper)
    if($committed -ceq $working) {Assert-CommittedCopy $repo 'tools/vm/Issue29-Launch.ps1' $copy;$count++} else {Write-Host 'Provenance positive case skipped: the working helper differs from HEAD.'}
    Add-Content -LiteralPath $copy -Value '# tampered'
    Reject {Assert-CommittedCopy $repo 'tools/vm/Issue29-Launch.ps1' $copy}
    Reject {Assert-CommittedCopy $repo 'tools/vm/Not-Committed.ps1' $copy}
} finally {Remove-Item -LiteralPath $provenance -Recurse -Force}
# Compile and read PE resource metadata; NEVER invoke these fixture executables.
$temp=Join-Path ([IO.Path]::GetTempPath()) ('Issue29-CompileContract-'+[Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temp | Out-Null
$compiler=Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$source=Join-Path $PSScriptRoot '..\fixtures\Issue29-InstalledStub.cs'
# The same builder function that makes the kit compiles every variant and checks its PE metadata.
foreach($variant in @($specs.Keys)) {
    $exe=Join-Path $temp ($variant+'.exe')
    New-FixtureExe $compiler $source $variant $exe
    $version=(Get-Item -LiteralPath $exe).VersionInfo
    if([string]$version.FileVersion -cne $specs[$variant][0] -or [string]$version.ProductVersion -cne $specs[$variant][1]) {throw 'Mislabelled fixture PE metadata.'};$count++
}
if(@(Get-ChildItem -LiteralPath $temp -Filter '*.res' -File).Count) {throw 'Temporary resource file left behind.'};$count++
Reject {New-FixtureExe $compiler $source 'BOGUS' (Join-Path $temp 'BOGUS.exe')}
if(@(Get-ChildItem -LiteralPath $temp -Filter 'executed.marker' -File).Count) {throw 'Fixture was executed during metadata tests.'}
Write-Host ('Issue29 helper contracts PASS: '+$count+' cases. No registry, ACL, product Main or fixture entry point invoked. Temporary PE fixtures: '+$temp)

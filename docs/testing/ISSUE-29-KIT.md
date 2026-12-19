# Issue #29 launch kit: review before VM execution

The product is 1.0.5-rc.3 at ca894326c31359c18c3d34082c9685bb8eff7b89
from [CI run 50543748813](https://github.com/JavierTorresFelendler/WinTool-by-PcNinja/actions/runs/50543748813).
The baseline is the public 1.0.4 MSI. No GitHub sign-in is needed inside the VM.
Review the exact product and helper commits independently. No merge, tag or release.
Use one disposable Windows client VM, clean snapshot, and an existing enabled real
standard local account. Keep protections enabled. Do not scan/install Windows updates,
run Windows Setup/Office, enable scheduling, or start tasks. Only the fixture's
explicit application MSI install/update/uninstall is intended.

## Trust anchor: verify before anything from the kit runs

Three digests are published on the reviewed pull request, not in the kit:
`ZipSha256`, `ManifestSha256` and `GateSha256`. Copy `Issue29-Kit.zip` and
`Issue29-Gate.ps1` to the VM **as two separate files** (for example on an ISO or a
read-only share). No GitHub sign-in is needed inside the VM. Do not extract the ZIP
yourself, never run a script from inside it, and never run the delivered gate
directly: only the bootstrap below starts it, after checking its digest.

1. **Administrator, elevated 64-bit Windows PowerShell 5.1**, in the folder that holds
   the two files. Paste this bootstrap and replace the three placeholders with the
   full digests from the pull request. Paste the whole block at once; it runs as one
   statement, so a failed check stops everything after it. It reads the gate **once** and compares those
   bytes with `GateSha256` before any gate code runs. It writes the same bytes into a
   new admin-only folder `C:\Program Files\PcNinja-Issue29-Boot-<id>` and starts only
   that copy. A wrong, changed or truncated gate stops here, and nothing is created.

   <!-- issue29-bootstrap:start -->
   ```powershell
   & { # one block: any failed check stops every later step
      $ErrorActionPreference='Stop'
      $GateSha256='<GateSha256>'; $ZipSha256='<ZipSha256>'; $ManifestSha256='<ManifestSha256>'
      if($PSVersionTable.PSEdition -ne 'Desktop' -or [IntPtr]::Size -ne 8) {throw 'Use 64-bit Windows PowerShell 5.1.'}
      if($GateSha256 -notmatch '^[0-9A-Fa-f]{64}$') {throw 'Paste the full GateSha256. Nothing ran.'}
      $bytes=[IO.File]::ReadAllBytes((Resolve-Path -LiteralPath '.\Issue29-Gate.ps1').ProviderPath)
      $sha=[Security.Cryptography.SHA256]::Create()
      try {$actual=[BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','')} finally {$sha.Dispose()}
      if($actual -cne $GateSha256.ToUpperInvariant()) {throw ('Gate digest mismatch ('+$actual+'). Nothing ran.')}
      $acl=New-Object Security.AccessControl.DirectorySecurity
      $acl.SetOwner([Security.Principal.SecurityIdentifier]'S-1-5-32-544'); $acl.SetAccessRuleProtection($true,$false)
      foreach($sid in 'S-1-5-32-544','S-1-5-18') {$acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule([Security.Principal.SecurityIdentifier]$sid,'FullControl','ContainerInherit,ObjectInherit','None','Allow')))}
      $programFiles=[Environment]::GetFolderPath('ProgramFiles')
      $boot=Join-Path $programFiles ('PcNinja-Issue29-Boot-'+[Guid]::NewGuid().ToString('N'))
      [void][IO.Directory]::CreateDirectory($boot,$acl)
      $gate=Join-Path $boot 'Issue29-Gate.ps1'
      $out=New-Object IO.FileStream($gate,'CreateNew','Write','None'); try {$out.Write($bytes,0,$bytes.Length)} finally {$out.Dispose()}
      & (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -NoProfile -ExecutionPolicy Bypass -File $gate -Action Install -ConfirmDisposableVM -ConfirmReviewedKit -ZipPath (Resolve-Path -LiteralPath '.\Issue29-Kit.zip').ProviderPath -ZipSha256 $ZipSha256 -ManifestSha256 $ManifestSha256 -GateSha256 $GateSha256
      if($LASTEXITCODE -ne 0) {throw 'The gate refused the kit. Stop and restore the snapshot.'}
   }
   ```
   <!-- issue29-bootstrap:end -->

2. The bootstrap copy is the gate. It refuses to install unless it is running from
   that admin-only folder, the folder holds only the gate, and the bytes it reads
   again still equal `GateSha256`. It hashes the ZIP bytes and refuses any
   unexpected, missing, absolute, `..` or duplicate entry. It then creates a new
   `C:\Program Files\PcNinja-Issue29-Kit-<id>` folder that is protected from creation
   (owner Administrators; Administrators and SYSTEM full control; Users read and
   execute only; no inheritance), extracts those same bytes into `Kit\`, and writes
   the verified gate bytes to `Gate\`. Install succeeds only if the gate copy, read
   back from disk, equals `GateSha256` and the whole tree verifies. From now on use
   only that copy (`<kit>\Gate\Issue29-Gate.ps1`), and only through the run
   bootstrap below. The bootstrap folder is
   admin-only and can stay until the snapshot is restored.

Before **every** phase, including Recover, the gate re-verifies the protected copy:
folder location and name, owners, that no non-administrator can write anything, no
links or reparse points, exactly the expected files, the manifest against
`ManifestSha256`, every file against the manifest, and the four shipped product pins.
It also requires the installed gate copy to equal `GateSha256`. Only then does it
start the helper from `Kit\`. The helper re-checks its own folder
and the manifest digest, hashes the Core library bytes and loads those same bytes.
The installed plain EXE is a separate build input; the helper pins it on its own
constant, never on `Candidate.json`.

## Three phases, one visit

Start every phase, Recover included, only through this reviewed run bootstrap,
never by calling the gate directly. Paste it as one block and fill in the kit folder
the Install step printed, the phase and the full published digests. It hashes the
installed `<kit>\Gate\Issue29-Gate.ps1` **before** starting it and stops, with no
gate or helper code run, unless the hash equals `GateSha256`. The gate then checks
the kit again and re-hashes its own copy before it starts the helper.

<!-- issue29-run:start -->
```powershell
& { # one block: any failed check stops every later step
   $ErrorActionPreference='Stop'
   $Kit='<kit>'; $Phase='<Phase>'; $GateSha256='<GateSha256>'; $ManifestSha256='<ManifestSha256>'
   $Extra=@() # Prepare only: @('-SnapshotLabel','<actual clean snapshot name>','-StandardUserName','<existing standard local account>')
   if($PSVersionTable.PSEdition -ne 'Desktop' -or [IntPtr]::Size -ne 8) {throw 'Use 64-bit Windows PowerShell 5.1.'}
   if($Phase -cnotin @('Prepare','StandardUser','Finish','Recover')) {throw 'Phase must be Prepare, StandardUser, Finish or Recover.'}
   if($GateSha256 -notmatch '^[0-9A-Fa-f]{64}$') {throw 'Paste the full GateSha256. Nothing ran.'}
   $gate=Join-Path $Kit 'Gate\Issue29-Gate.ps1'
   $bytes=[IO.File]::ReadAllBytes($gate)
   $sha=[Security.Cryptography.SHA256]::Create()
   try {$actual=[BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','')} finally {$sha.Dispose()}
   if($actual -cne $GateSha256.ToUpperInvariant()) {throw ('Installed gate digest mismatch ('+$actual+'). Nothing ran.')}
   & (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -NoProfile -ExecutionPolicy Bypass -File $gate -Action Run -Phase $Phase -ConfirmDisposableVM -ConfirmReviewedKit -ManifestSha256 $ManifestSha256 -GateSha256 $GateSha256 @Extra
   if($LASTEXITCODE -ne 0) {throw ('Phase '+$Phase+' did not pass (exit '+$LASTEXITCODE+'). Stop here.')}
}
```
<!-- issue29-run:end -->

The gate folder is admin-only, so nobody else can change the copy between the hash
and the start.

1. **Administrator, elevated Windows PowerShell 5.1**, after clean rollback: the run
   bootstrap with `$Phase='Prepare'`, and `$Extra` set to the snapshot name and the
   standard account as its comment shows.

   Follow each short prompt. Clean chooser: Cancel; deliberate Portable: close
   without operations. On the older-install question choose No first and leave
   the installed 1.0.4 window open: the helper records the running processes and
   requires the installed path at file version 1.0.4.9000, with no installer
   started by that launch. Close it when asked, then choose Yes on the next
   launch. Finish that application installer with scheduling **off**.
   For a same-version redirect, leave the installed window open when asked,
   confirm activation, then close it. Stop unless the helper reports
   `PREPARE_PASS_STANDARD_USER_PENDING`.

2. **Sign into the named standard account**, ordinary Windows PowerShell 5.1: the run
   bootstrap with `$Phase='StandardUser'`.

   The helper first reads every token group (`whoami /groups` and the token's own
   group list). It stops if the Administrators group is present in any form,
   including the deny-only group of a UAC-filtered administrator, or if the list
   cannot be read. The proof records that list.

   For the first redirect approve the normal UAC prompt with the VM administrator
   credentials; observe the installed window and activation, then close it.
   On the separate cancellation case decline UAC. No alternative window or
   installer should open. The helper opens fixture EXEs for ReadWrite access
   without writing executable contents: unsafe succeeds, protected is denied.
   Continue only after `STANDARD_USER_PASS`.

3. **Return to administrator**, elevated Windows PowerShell 5.1: the run bootstrap
   with `$Phase='Finish'`.

   On unsafe-choice dialogs choose **Cancel**, and dismiss blocked/failure
   messages. Two protected fixtures carry invalid metadata (file and product
   versions disagree; no version resource at all). Each is launched normally,
   with `--portable`, with `--portable-chosen` and as a restart, and must show
   the verification message and exit 6 every time. A registered folder whose EXE
   is missing must show the original Install / Portable / Cancel question;
   choose Cancel (exit 0). After every fixture launch the helper also checks
   that the launch started no installer. The changed-trust case is two prompts:
   leave Update open; press YES in PowerShell; then choose No in the application
   and dismiss its error.
   No fixture installer/Portable selection is intended. Final expected result:
   `SCOPED_LAUNCH_PASS`, after candidate uninstall and zero own tasks.
   Return the Prepare and Finish ZIPs from `<kit>\Evidence` privately; Finish
   includes the standard account's raw evidence. Export them before restoring
   the snapshot.

If the gate refuses at any point, stop: do not run the helper another way. Return
the gate's message and restore the snapshot.

## Fixture containment and recovery

- Test stubs have conspicuous TEST FIXTURE assembly metadata and only write
  `executed.marker` next to themselves; they do not run WinTool operations.
  The variants are 1.0.4, 1.0.5-rc.3, 1.0.5, an inconsistent one (file
  1.0.5.9000, product 1.0.4) and a versionless one (linked with an empty Win32
  resource file). Compilation and kit creation never invoke their entry points.
  The `Missing` lab folder is protected and stays empty.
- Two fresh GUID folders directly under Program Files: the gate's kit folder
  (`Kit\` immutable inputs, `Gate\`, `State\` with the admin-only session
  pointer, `Evidence\` with admin evidence) and the helper's lab folder (session,
  stubs, `UserEvidence\`). Administrators/SYSTEM own both; Users can only read
  and execute. Only the lab's unsafe subfolders and `UserEvidence\` grant the
  standard account Modify, so it can write only its own evidence and the
  intentionally unsafe stubs. Nothing is repaired or adopted.
  Admin collection parses the standard account's evidence through the existing
  Core plain-file reader (no junction/reparse/hard-link traversal), with bounded
  directory/file counts and the reader's 1 MiB per-file limit.
- The failure stub denies Everyone ExecuteFile while keeping read access;
  the unchanged product ACL verifier must still classify it as protected.
  A process-start failure is then expected, with GUI exit 6 and no fallback.
  This is a fixture precondition, not a weakened product protection check.
- Registry writes touch only the existing 64-bit `InstallFolder` value. Its
  original value/type are stored in the protected session. Each case restores
  them in finally, plus an outer recovery finally. Short Core operation leases
  cover fixture/registry changes. The product launch path (`Program.cs`) does not take this lease
  before its decision. One lease is taken while a product dialog is open: in
  the changed-trust case, the helper briefly holds it to change the fixture's
  ACL while the Update question waits, and releases it before you answer.
- If PowerShell is interrupted, do not launch WinTool. Restore the snapshot,
  or first, as administrator, run the run bootstrap with `$Phase='Recover'`. It
  checks the installed gate digest before the gate starts, and the gate verifies
  the kit before the helper starts. Recover only restores a recognised fixture override
  to the saved original value. It does not resume tests or report a PASS.
- No processes are killed, tasks started, protection disabled, directories
  recursively deleted or foreign registry changes overwritten. Lab folders
  remain for evidence and disappear on owner rollback. Stop on every REVIEW.

## Evidence limits and unchanged code notes

The standard-user GUI/UAC observations are owner attestations: the account may
not read an elevated process's executable path. Admin capture checks that path;
the standard-user token/SID, write probes and per-user product logs are saved.
The fake newer target proves routing and markers, not a real newer GUI. It is
not a servicing, feed, MSI custom-path or multi-OS campaign. Prior accepted
whole-product evidence is reused; do not repeat it for this visit.

No prior RC or helper review constitutes acceptance of this new kit.

## Reproducible kit creation (build PC, no fixture execution)

Build from a clean commit: the builder refuses tracked changes, and every
copied source (helper, readme, fixture source, gate) must hash to the committed
blob at `HEAD`. Use 64-bit Windows PowerShell 5.1 with `tools/vm/Build-Issue29Kit.ps1` and explicit
`-CandidateRoot` (the downloaded RC directory with Universal/Plain/MSI children),
`-BaselineMsi` (published 1.0.4), and fresh `-OutputDirectory`. It hash-checks the
inputs, extracts Core reflection-only, compiles harmless stubs, copies the
reviewed helper/readme, writes metadata plus SHA256SUMS, and writes
`Issue29-Kit.zip`, `Issue29-Gate.ps1` (beside the ZIP, never inside) and
`Digests.txt`. Never run the VM helper, gate, candidate or MSI on the build PC.
Publish `ZipSha256`, `ManifestSha256` and `GateSha256` on the reviewed pull request.
`SHA256SUMS.txt` lists the four shipped product files (universal EXE, candidate
MSI, baseline MSI, Core); the plain EXE digest is checked separately against the
build input, the helper constant and the installed EXE.

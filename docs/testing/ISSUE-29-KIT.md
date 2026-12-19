# Issue #29 launch kit: review before VM execution

The product is 1.0.5-rc.2 at 77d6465ae10fc374ff1d3c4cbec6a78a60f0d81b
from [CI run 50534722449](https://github.com/JavierTorresFelendler/WinTool-by-PcNinja/actions/runs/50534722449).
The baseline is the public 1.0.4 MSI. No GitHub sign-in is needed inside the VM.
Review the exact product and helper commits independently. No merge, tag or
release. Use one disposable Windows client VM, clean snapshot, and an existing
enabled real standard local account. Keep protections enabled.

Do not scan/install Windows updates, run Windows Setup/Office, enable
scheduling, or start tasks. Only the fixture's explicit application MSI
install/update/uninstall is intended. Preserve evidence before rollback.

## Trust comes from outside the kit

The review packet supplies three files and three digests, outside the ZIP:

| Item | Where it comes from |
|---|---|
| `Issue29-Kit.zip` | the private kit archive |
| `Issue29-Verify.ps1` | `tools/vm/Issue29-Verify.ps1` at the reviewed helper commit, delivered **next to** the ZIP |
| ZIP, `SHA256SUMS.txt` and verifier SHA-256 | `DIGESTS.txt` from the builder, copied into the review packet on GitHub |

Copy the ZIP and the verifier into the VM, for example into
`C:\Users\Public\Issue29`, so that both accounts can read them. That folder is
not trusted: every step below re-checks the digests before using anything.

The verifier, not the kit, establishes trust:

- **Prepare** hashes the ZIP through one handle that denies writers, accepts
  only the expected entry names, and extracts those same bytes into a fresh
  `C:\Program Files\PcNinja-Issue29-Kit`. That folder is created with its
  protected ACL in the same call (owner Administrators; Administrators and
  SYSTEM full control; Users read/execute; no inheritance). An existing folder
  is never adopted.
- **Every phase**, Recover included, then checks from outside the kit: no
  junction, symlink or other reparse point; no unexpected or missing file; root
  and every item owned by Administrators, SYSTEM or TrustedInstaller with no
  write, delete or ACL right for anyone else; `SHA256SUMS.txt` equal to the
  separately supplied digest; every file equal to the manifest; and the four
  shipped product files equal to the reviewed pins (1.0.4 MSI, universal EXE,
  candidate MSI, embedded Core library).
- Only then does it start `Issue29-Launch.ps1`. The helper repeats the same
  checks before it loads anything, then reads the Core library once, hashes
  those bytes and loads the same bytes.
- The installed plain EXE is a separate build input, never a kit file. The
  helper pins it with its own reviewed constant at every check (after the Yes
  update, in StandardUser and in Finish). `Candidate.json` must agree with it
  but cannot authorize it.

Paste this block into **each** PowerShell window before a phase. Replace the
path and the verifier digest with the values from the review packet:

```powershell
$verifier='C:\Users\Public\Issue29\Issue29-Verify.ps1'
$bytes=[IO.File]::ReadAllBytes($verifier);$sha=[Security.Cryptography.SHA256]::Create()
if([BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','') -ne '<VERIFIER SHA-256>') {throw 'Verifier digest mismatch. Stop.'}
. ([scriptblock]::Create([Text.Encoding]::ASCII.GetString($bytes)))
```

It hashes the verifier's bytes and runs those same bytes, so a changed copy is
refused. Loading only defines functions.

## Three phases, one visit

1. **Administrator, elevated Windows PowerShell 5.1**, after clean rollback,
   load the verifier and run:

   ```powershell
   Invoke-Issue29Kit -Phase Prepare -Archive 'C:\Users\Public\Issue29\Issue29-Kit.zip' -ArchiveSha256 '<ZIP SHA-256>' -ManifestSha256 '<SHA256SUMS SHA-256>' -ConfirmDisposableVM -ConfirmReviewedKit -SnapshotLabel (Read-Host 'Actual clean snapshot name') -StandardUserName (Read-Host 'Existing standard local account name')
   ```

   Follow each short prompt. Clean chooser: Cancel; deliberate Portable: close
   without operations. On the older-install question choose No first and
   **leave the installed 1.0.4 window open** until the helper asks you to close
   it: the helper records that this launch started the installed 1.0.4 process
   and that it started no installer. Then choose Yes on the next launch. Finish
   that application installer with scheduling **off**.
   For a same-version redirect, leave the installed window open when asked,
   confirm activation, then close it. Stop unless the helper reports
   `PREPARE_PASS_STANDARD_USER_PENDING`.

2. **Sign into the named standard account**, ordinary PowerShell, load the
   verifier and run:

   ```powershell
   Invoke-Issue29Kit -Phase StandardUser -ManifestSha256 '<SHA256SUMS SHA-256>' -ConfirmDisposableVM -ConfirmReviewedKit
   ```

   For the first redirect approve the normal UAC prompt with the VM administrator
   credentials; observe the installed window and activation, then close it.
   On the separate cancellation case decline UAC. No alternative window or
   installer should open. The helper opens fixture EXEs for ReadWrite access
   without writing executable contents: unsafe succeeds, protected is denied.
   It also records every token group from `whoami /groups`. If the token holds
   Administrators in any form, including a deny-only (UAC-filtered) entry, or
   the group list cannot be read, the phase fails. Continue only after
   `STANDARD_USER_PASS`.

3. **Return to administrator**, elevated PowerShell, load the verifier and run:

   ```powershell
   Invoke-Issue29Kit -Phase Finish -ManifestSha256 '<SHA256SUMS SHA-256>' -ConfirmDisposableVM -ConfirmReviewedKit
   ```

   On unsafe-choice dialogs choose **Cancel**, and dismiss blocked/failure
   messages. The two invalid-metadata fixtures (no version resource, and
   product 1.0.4 with file version 1.0.5.9000) each show the version-data block
   four times: normal launch, `--portable`, `--portable-chosen` and the
   self-update restart intent. Each must exit 6. A registered folder with no EXE
   must show the original Install / Portable / Cancel chooser: choose Cancel
   (exit 0). The changed-trust case is two prompts: leave Update open; press
   YES in PowerShell; then choose No in the application and dismiss its error.
   No fixture installer/Portable selection is intended. Final expected result:
   `SCOPED_LAUNCH_PASS`, after candidate uninstall and zero own tasks.
   Return the Prepare and Finish ZIPs from
   `C:\Program Files\PcNinja-Issue29-State\Evidence` privately; Finish includes
   the standard account's raw evidence. Export them before restoring the snapshot.

## Where things live

| Location | Contents | Who can write |
|---|---|---|
| `C:\Program Files\PcNinja-Issue29-Kit` | immutable kit inputs | Administrators and SYSTEM only; Users read/execute |
| `C:\Program Files\PcNinja-Issue29-State` | session pointer `Session.json` and admin evidence | Administrators and SYSTEM only |
| `C:\Program Files\PcNinja-Issue29-<run id>` | protected session state and fixtures | Administrators and SYSTEM, except below |
| `...\<run id>\UserEvidence` | standard-user evidence | the named standard account (Modify) |
| `...\<run id>\Unsafe*` | intentionally unsafe fixtures | Users (Modify) |

Prepare refuses to start if the state folder or an earlier lab folder exists.
The kit folder accepts no new files: any extra item fails the next phase.

## Fixture containment and recovery

- Test stubs have conspicuous TEST FIXTURE assembly metadata and only write
  `executed.marker` next to themselves; they do not run WinTool operations.
  The versions are 1.0.4, 1.0.5-rc.2 and 1.0.5, plus two invalid-metadata
  stubs: `INCONSISTENT` (product 1.0.4, file 1.0.5.9000) and `VERSIONLESS`
  (built with an empty Win32 resource, so it has no version resource). The
  `Missing` case registers an empty protected folder. Compilation and kit
  creation never invoke their entry points.
- Every fixture case checks for installer activity caused by that launch only:
  a new `WinTool-Install-*` folder in the administrator's temp folder, or an
  `msiexec.exe` that the launch started or whose command line names such a
  folder. Unrelated Windows Installer work is not flagged.
- A fresh GUID directory directly under Program Files holds the session and
  stubs. Administrators/SYSTEM own it; Users read it. Only unsafe subfolders
  and `UserEvidence` grant Modify. The helper never repairs existing paths.
  Admin collection parses the standard account's evidence through the existing
  Core plain-file reader (no junction/reparse/hard-link traversal), with bounded
  directory/file counts and the reader's 1 MiB per-file limit. The session
  pointer is read only after the product's own protection check passes.
- The failure stub denies Everyone ExecuteFile while keeping read access;
  the unchanged product ACL verifier must still classify it as protected.
  A process-start failure is then expected, with GUI exit 6 and no fallback.
  This is a fixture precondition, not a weakened product protection check.
- Registry writes touch only the existing 64-bit `InstallFolder` value. Its
  original value/type are stored in the protected session. Each case restores
  them in finally, plus an outer recovery finally. Short Core operation leases
  cover fixture/registry changes and are released before each product launch,
  with one exception: in the changed-trust case the helper takes a short lease
  for the fixture ACL change while the product's Update dialog is already open.
  The product takes no operation lock before that decision, so the lease
  neither blocks nor steers it.
- If PowerShell is interrupted, do not launch WinTool. Restore the snapshot,
  or first load the verifier as administrator and run `Invoke-Issue29Kit -Phase
  Recover` with the manifest digest and both confirmation switches. It verifies
  the kit like every other phase, then only restores a recognised fixture
  override to the saved original value. It does not resume tests or report a PASS.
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

Use 64-bit Windows PowerShell 5.1 with `tools/vm/Build-Issue29Kit.ps1` and explicit
`-CandidateRoot` (the downloaded RC directory with Universal/Plain/MSI children),
`-BaselineMsi` (published 1.0.4), and fresh `-OutputDirectory`. It hash-checks the
inputs, extracts Core reflection-only, compiles harmless stubs, copies the
reviewed helper/readme, checks the kit against the verifier inventory and writes
metadata plus SHA256SUMS. It refuses an output folder inside the repository,
requires an empty `git status --porcelain`, and compares every copied source
with `git hash-object --path=<repo path>` against `git rev-parse HEAD:<repo path>`,
so checkout line endings are handled by the repository's own rules. It then writes `Issue29-Kit.zip`, a copy of
`Issue29-Verify.ps1` beside it and `DIGESTS.txt`. Never run the VM helper,
candidate or MSI on the build PC. The three digests belong in the review packet.

# Command Line Reference

`WinTool-by-PcNinja.exe` runs the window with no arguments and the command
line with arguments (decision D-016). Output is English; add `--json` for
machine-readable output with stable camelCase names. Options are
`--name` or `--name value`; an unknown option is an error, never ignored.

The EXE is a Windows application, so `cmd.exe` and PowerShell do not wait
for it: the prompt comes back at once and the output arrives after it
(decision D-020). To wait and get the exit code:

```bat
start /wait WinTool-by-PcNinja.exe update run
```

```powershell
Start-Process .\WinTool-by-PcNinja.exe -ArgumentList 'update','run' -Wait -NoNewWindow -PassThru
```

Scheduled tasks and the MSI always wait.

## Universal EXE GUI launch (D-039, planned for 1.0.5)

With an embedded MSI, a manual launch opens a protected registered installation
of the same or a newer version without a question. An older protected install
gets an Update question: Yes opens the installer, No opens that installed copy,
Cancel closes. With a missing or unreadable executable, Install / Run portable / Cancel
remains available. If the EXE is readable but version metadata is absent or inconsistent,
the universal GUI stops with exit 6 before using machine data or starting an installer.
Only explicit consent starts the installer.

Use `WinTool-by-PcNinja.exe --portable` alone for deliberate portable GUI intent.
The internal `--portable-chosen` marker and a self-update restart carry the same
intent, never permission: each elevated child rediscovers the installation.
A known newer installation blocks an older portable GUI before machine-data
migration, task maintenance or the main window. Early logging and per-user UI
settings reads still occur. CLI commands are outside this compatibility fence.
An existing running window is activated first, including an older one.

An unprotected installed file is never opened by the downloaded EXE. A newer
download offers Update / Portable / Cancel; an equal download offers Portable
/ Cancel; an older download shows the block and closes. No permissions are
repaired and no install is relocated. A failed protected-copy launch shows its
path and reason and exits 6, without falling back to an installer or Portable.
The same code reports a blocked older GUI or a failed installer start.
Mixing either portable marker with any other argument returns usage exit 2
and writes a usage hint to stderr without opening a window. Plain EXEs without an embedded MSI retain their old launch
behavior; the public `--portable` option is universal-only.

## Windows Update

| Command | Admin | What it does |
| --- | --- | --- |
| `update scan [--windows] [--optional] [--drivers] [--firmware]` | No | Lists available updates and counts; installs nothing (WU-08). Without scope options: everything except firmware, unless firmware is enabled in the settings. |
| `update run [--scheduled\|--retry\|--startup\|--wake] [--snooze] [scope options]` | Yes | Searches, downloads and installs, up to 3 passes (WU-20). Without a run type it is a manual run. `--snooze` (manual only) stops a busy Windows Update and continues (WU-31). |
| `update reset --confirm` | Yes | Stops the update services, rebuilds SoftwareDistribution, moves catroot2 aside, starts the services (WU-70). |
| `update health [--no-network]` | No | The health check (WU-95). |
| `update start-as-system` | Yes | Starts a one-time run as SYSTEM now (WU-56). |

## Schedule

D-027 applies to every SYSTEM task: normal schedules, automatic retries and
`update start-as-system`. A portable or writable custom MSI location provisions a
protected copy under `%ProgramData%\PcNinja-WinTool\Scheduler\<SHA256>\`. The
original file may then be removed without changing the task target. MSI
registration alone does not prove a location is protected.

The CLI never prompts or installs an MSI for scheduling. An explicit scheduling
command provisions the copy as administrator; preparation failure returns exit
23 before task removal. Manual updates start normally with automatic retry
enabled; if a retry is needed but preparation fails, exit 22 reports that no
retry was scheduled. Inspection, removal and disabling remain available from a
portable copy. The GUI offers Install, protected copy (No), or Cancel.

Removing tasks retires only unreferenced managed copies. A busy executable is
retained with retirement.pending; cleanup retries on a later administrative
task change or elevated manual start. MSI install/upgrade automatically refreshes
all existing task targets; elevated manual GUI starts queue the same refresh
without enabling a disabled main schedule. A managed worker never updates itself.
Schedule status reports each worker's version and whether its bytes match the
running image; a mismatch is reported while refresh is pending. Busy startup
refresh waits in the background for up to 15 minutes; closing the application
before it succeeds leaves the next elevated launch to retry. Only changing update
and schedule CLI commands attempt refresh; read-only commands never refresh.
Portable refresh preserves protected installed targets: only managed workers or
unprotected legacy targets are eligible. The installed copy may refresh any task.
A successful portable self-update starts the new EXE's internal waiting refresh.
MSI refresh is best-effort and never blocks installation. Explicit schedule
application and uninstall wait up to 15 minutes on busy. Uninstall logs other
maintenance errors and continues; remaining tasks may require administrator
cleanup. Maintenance exits 1 on refresh errors, 21 on uninstall busy timeout,
and 0 on successful or best-effort removal. See
docs/reviews/S2-PROTECTED-COPY-PLAN.md for limitations and VM checks.

| Command | Admin | What it does |
| --- | --- | --- |
| `schedule show` | No | Settings, task state, next run, whether the task matches the settings. |
| `schedule set [options]` | Yes | Changes only the options given, validates, registers the task, then saves. Nothing is saved when anything fails. |
| `schedule remove` | Yes | Turns the schedule off and removes WinTool's tasks. |
| `schedule import <file>` | Yes | Applies a WinTool settings file, or a WinUpdate Tool `config.json`. |
| `schedule import-v2 [--if-present] [--keep-schedule] [--wait-for-installer]` | Yes | Takes over WinUpdate Tool V1/V2: imports its settings (unless `--keep-schedule`), removes its tasks, registers WinTool's schedule and uninstalls it (D-015, D-025). Exit 1 with "Incomplete" when the uninstall fails. `--if-present` succeeds quietly when there is nothing to take over. |

`schedule set` options: `--enable`, `--disable`,
`--frequency Daily|Weekly|Monthly|Startup`, `--time HH:mm`,
`--day Sunday..Saturday`, `--month-day 1-28`, `--at-startup` / `--no-at-startup`,
`--startup-delay MIN`, `--run-if-missed` / `--no-run-if-missed`,
`--wake` / `--no-wake`, `--reboot-prompt` / `--no-reboot-prompt`,
`--firmware` / `--no-firmware`, `--auto-retry` / `--no-auto-retry`,
`--retry-delay MIN`, `--retry-attempts N`, `--retry-backoff N`, `--cooldown MIN`.

## Windows Upgrade

The commands of the Windows Upgrade Tool, on the same Core as the window
(`docs/specs/WINUPGRADE-BEHAVIOR.md`). They never restart the computer after a
failure, and the command line never asks a question.

| Command | Admin | What it does |
| --- | --- | --- |
| `upgrade status` | No | Windows, upgrade eligibility, download profile, system drive space, previous upgrade attempt. Offline. |
| `upgrade downloads` | No | Recommends a matching download page. Downloads nothing, opens nothing. |
| `upgrade scan` | No | Local ISO files beside the EXE, mounted Windows media, download drives. |
| `upgrade validate --iso <file> \| --mounted <drive-or-folder> [--sha256 HASH] [--image-index N]` | Yes | Validates one source without starting Setup. `--iso` mounts that exact file. |
| `upgrade run --iso <file> \| --mounted <path> \| --download [--destination folder] [--sha256 HASH] [--image-index N] [--no-restart] [--quiet] --yes\|--dry-run` | Yes | Validates, then starts Windows Setup. Without `--yes` nothing starts (exit 2); `--dry-run` validates only. |

A drive or folder that ends in a backslash must not be quoted: in cmd.exe
`"E:\"` reaches the program as `E:"`. Write `--mounted E:\`, or
`--mounted "C:\Win11 Extracted"` (no trailing backslash) when the path has spaces.

`--sha256` (or the `PCNINJA_ISO_SHA256` environment variable) compares the ISO
with a trusted hash. `--no-restart` adds `/noreboot`; restart yourself when
ready. `--quiet` hides the Setup window only.

With `--json` the result keeps the Windows Upgrade Tool's contract
(schemaVersion 1): `resultCode`, `exitCode`, `success`, `message`,
`readyForRestart`, `logPath`, `version`, `build`, plus the command's own
fields with their original names. **A script may restart the computer only
when** `upgrade run --no-restart --yes --json` returns exit 0,
`resultCode` `UPGRADE_PREPARED_RESTART_REQUIRED` and `readyForRestart: true`.
Every other result, including `VALIDATION_PASSED` and `DRY_RUN_COMPLETED`
with exit 0, is not permission to restart.

| resultCode | Exit |
| --- | --- |
| `STATUS_REPORTED`, `DOWNLOAD_RECOMMENDATION`, `SOURCES_SCANNED`, `VALIDATION_PASSED`, `DRY_RUN_COMPLETED` | 0 |
| `UPGRADE_PREPARED_RESTART_REQUIRED`, `UPGRADE_PREPARED_AUTOMATIC_RESTART` | 0 |
| `INVALID_ARGUMENTS` | 2 |
| `CANCELLED` (Ctrl+C before Setup starts) | 3 |
| `ADMINISTRATOR_REQUIRED` | 5 |
| `OPERATION_RUNNING` (another WinTool operation) | 21 |
| `VALIDATION_FAILED` (unsupported computer, media, storage) | 30 |
| `DOWNLOAD_FAILED` | 31 |
| `SETUP_FAILED` (`setupExitCode` holds Setup's code) | 32 |
| `SETUP_OUTCOME_UNCONFIRMED` (check after restarting) | 33 |
| `UNEXPECTED_ERROR` | 1 |

Moving from the Windows Upgrade Tool: commands gain the `upgrade` prefix,
`upgrade` became `upgrade run`, `--yes` is always needed to start Setup, and
the exit codes are WinTool's (D-021). The JSON fields and `resultCode` values
are unchanged, so scripts that read them keep working.

## Office

Install, package or remove Office with Microsoft's Office Deployment Tool
(ODT). WinTool downloads the newest ODT from Microsoft each time and runs it
only when it is signed by Microsoft (D-022). Once the Office installer has
started it is never interrupted; Ctrl+C before that, or during a package
download, cancels.

| Command | Admin | What it does |
| --- | --- | --- |
| `office status` | No | The installed Click-to-Run Office: product, version, platform, channel, apps. |
| `office config [options] [--quiet]` | No | Prints the configuration file the options produce. Changes nothing. |
| `office install [options] [--quiet] [--remove-existing --confirm]` | Yes | Installs Office. `--remove-existing` first removes every installed Office and needs `--confirm`. |
| `office package --output <folder> [options]` | Yes | Downloads Office into `<folder>\OFFICE-OFFLINE` with `setup.exe`, `Office_Config.xml` and `Install-Office.bat`. Copy that folder to the target computer and run `Install-Office.bat` as administrator. |
| `office remove --confirm [--quiet]` | Yes | Removes every Click-to-Run Office product. |
| `office tool-check` | No | Finds the newest Office Deployment Tool, downloads it and checks the Microsoft signature, then deletes it. Runs nothing. Exit 0: found on Microsoft's page and signed; 11: signed, but from WinTool's fixed address; 40/41: not downloaded / not signed. |

Options: `--family m365|ltsc` (default `m365`: Microsoft 365 Apps for
Enterprise; `ltsc`: Office LTSC Professional Plus 2024),
`--channel Current|MonthlyEnterprise|SemiAnnual` (Microsoft 365 only),
`--apps Word,Excel,PowerPoint,Outlook,OneNote,Access,Publisher,Teams,OneDrive`
(default the first five), `--languages en-us,he-il,...` (the first is the
primary language; default Windows' display language, and on Hebrew Windows `he-il,en-us`), `--visio`, `--project`, `--x86`
(32-bit), `--no-activate` (LTSC: do not activate the volume license during
installation). `--quiet` hides the Office installer window.

```bat
start /wait WinTool-by-PcNinja.exe office install --family ltsc --languages he-il,en-us --visio --quiet
```

## WinTool itself

| Command | What it does |
| --- | --- |
| `app-update check [--test-versions] [--json]` | Is a newer WinTool published on GitHub? Test versions only with `--test-versions` (D-023). |
| `app-update install --yes [--test-versions] [--json]` | Managed task copy: refused; update the original, whose next elevated launch refreshes workers. Portable: downloads and verifies the new EXE and replaces this one; the old one stays as `WinTool-by-PcNinja-v<file version>.exe` (D-018), then queues worker refresh from the new EXE. Installed: downloads and verifies the MSI and prints the `msiexec` command to run once WinTool is closed. |
| `version [--json]` | Version; with `--json` also the file and MSI versions (D-024). |

## Other

| Command | What it does |
| --- | --- |
| `status` | Version, computer, Windows, last update run, schedule, pending restart. |
| `logs collect [--output folder\|file.zip]` | Zip with logs, settings, state, task XML and status. Default: `%ProgramData%\PcNinja-WinTool\LogPackages`. |
| `version`, `help`, `--self-test` | Version, this summary, completeness check of the EXE. |

## Machine data

D-028 moves machine data to %ProgramData%\PcNinja-WinTool. Elevated startup and
changing commands perform a once-only, locked migration of validated legacy
settings/state. Existing untrusted objects are retained separately and replaced
with fresh protected objects. Updates and logs are not migrated. The Logs page
and logs collect retain read-only access to old logs at
%ProgramData%\PcNinja\WinTool\Logs. See docs/testing/MACHINE-DATA.md for the
migration report, rejection behavior and pending VM checks.

Initialization failure returns exit 24; no changing command starts.

## Test environment variables

Supported only in **Debug builds** or versions explicitly marked **alpha, beta
or rc** (`AppVersion.IsTest`). A stable Release build ignores both variables
and logs one notice per process. This applies equally to GUI, CLI and processes
that were already started elevated. WinTool works without these variables.

| Variable | Effect |
| --- | --- |
| `WINTOOL_DATA_ROOT` | Debug or alpha/beta/rc builds only; stable Release builds ignore it and log once. An absolute folder. WinTool keeps its machine data (logs, Windows Update and upgrade state, downloaded updates, log packages) in `<root>\ProgramData` and its user settings in `<root>\User`, instead of `%ProgramData%\PcNinja-WinTool` and `%LocalAppData%\PcNinja\WinTool`. The log's first line says so. A relative or empty value is ignored. It does not move the old WinUpdate Tool's configuration, scheduled tasks, the registry or the installed program. |
| `WINTOOL_UPDATE_FEED` | Another releases JSON (https or a local file) for `app-update` and the update question; files beside a local JSON are used as the downloads. |

Windows does not pass a process's variables to the copy it starts with administrator rights. When either variable is set and WinTool is not already running as administrator, the window does not restart itself elevated: it says so and exits with code 5. Set the variables in a command prompt opened as administrator and start WinTool from there. (Passing them on the command line instead would let a standard user steer an administrator process.)

## Exit codes

| Code | `update run` | Other commands |
| --- | --- | --- |
| 0 | Updates installed, none needed, or the pass limit reached | Success |
| 1 | Failed | Failed |
| 2 | Usage error | Usage error (unknown command or option, invalid value) |
| 3 | Cancelled | Cancelled (`upgrade`) |
| 5 | — | Administrator rights required |
| 10 | Restart required | — |
| 11 | Completed, but some updates failed | Completed with warnings (health warnings, reset warnings) |
| 20 | Retry scheduled | — |
| 21 | Skipped: Windows busy, cooldown, or another WinTool operation running | Another WinTool operation is running |
| 22 | Needs attention: retry limit reached, automatic retry off, or protected target unavailable | — |
| 23 | — | Protected local task target could not be prepared |
| 30–33 | — | Windows Upgrade results, see above |
| 40 | — | Office: the Office Deployment Tool could not be downloaded or extracted |
| 41 | — | Office: the Office Deployment Tool is not signed by Microsoft; nothing ran |
| 42 | — | Office: the Office installer failed (`setupExitCode` holds its code) |

## Examples

```bat
start /wait WinTool-by-PcNinja.exe update run --json
```

```bat
WinTool-by-PcNinja.exe schedule set --enable --frequency Weekly --day Sunday --time 03:00 --wake
```

```powershell
$p = Start-Process WinTool-by-PcNinja.exe -ArgumentList 'update','scan','--json' -Wait -PassThru -NoNewWindow -RedirectStandardOutput scan.json
$p.ExitCode
```

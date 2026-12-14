<img src=".github/brand/header.png" alt="Safe Offload to Drive: Move old folders to cloud storage and delete them locally only after a verified copy." width="100%">

# Safe offload to cloud storage

The disk is full and a few folders of old projects are the obvious thing to move. Most people copy them somewhere, look at the destination, and delete. This script does the same thing in five steps, each refusing to run unless the step before it actually worked:

| Step | What it does | Refuses when |
|---|---|---|
| `list` | Freezes the list of subfolders where nothing changed since `-OlderThan` (default 30 days). Writes only its own state files. | |
| `copy` | `rclone copy --immutable` of exactly those folders. Never `sync`, so nothing on the remote is deleted, and a file that already exists on the remote with other content stops the copy instead of being overwritten. Runs in the background unless `-Wait`. | there is no frozen list, or a copy already runs |
| `status` | Is the copy still running, and the end of its log. | |
| `check` | `rclone check --one-way`: every local file must be on the remote with the same size and hash. A failed check exits with 1. | the copy still runs |
| `delete` | Deletes only folders from the frozen list. Each one is first renamed aside (`<name>.offload-pending`), then hashed again against the remote, and only then deleted. | check did not pass; the list was frozen for a different source. Per folder: it changed after the list was frozen, a file in it is open, or the fresh check fails (the folder is renamed back) |

The per-folder refusals are there because `check` and `delete` can be hours apart. Someone (or some agent) can keep working in a folder after it was frozen, a remote can lose files after it was checked, a restore can overwrite a file with one that carries an old date, or a folder can be renamed into a checked name. A timestamp alone misses the last two, so `delete` hashes each folder again right before it removes it. And because a big folder takes a while to hash, it first renames the folder aside: a file written to the old path during the check lands in a new folder that this run never touches, and a file someone holds open blocks the rename, so the folder is skipped. In every case the folder stays (or goes back) where it was and the output says why. `copy` also creates empty subfolders on the remote, so the folder structure survives, not only the files.

One PowerShell file, `safe-offload.ps1` (tested on Windows PowerShell 5.1), plus [rclone](https://rclone.org) with a remote you already set up (`rclone config`). I run it from Claude Code: the agent runs `list`, shows me what got frozen, and only goes on to `copy`, `check` and `delete` when I say so.

## Run it

```
powershell -NoProfile -File safe-offload.ps1 -Step list   -Source D:\old-projects -Remote gdrive:archive/old-projects
powershell -NoProfile -File safe-offload.ps1 -Step copy   -Source D:\old-projects -Remote gdrive:archive/old-projects
powershell -NoProfile -File safe-offload.ps1 -Step status -Source D:\old-projects -Remote gdrive:archive/old-projects
powershell -NoProfile -File safe-offload.ps1 -Step check  -Source D:\old-projects -Remote gdrive:archive/old-projects
powershell -NoProfile -File safe-offload.ps1 -Step delete -Source D:\old-projects -Remote gdrive:archive/old-projects
```

| Parameter | Default | |
|---|---|---|
| `-OlderThan` | 30 days ago | a folder is listed only if nothing inside changed after this date |
| `-Only a,b,c` | all old folders | a smaller batch; names that are missing or changed are reported, not listed |
| `-StateDir` | `~/.safe-offload` | the frozen list, rclone filter, logs and the check stamp; one per source |
| `-Rclone` | `rclone` | path to rclone if it is not on PATH |
| `-Config` | rclone's own | another `rclone.conf` |
| `-Wait` | off | run the copy in the foreground |

Folder names with `[`, `]`, `{` or `}` are escaped in the rclone filter. Without that, rclone would read them as a pattern and quietly skip the folder in both copy and check. State files are read as UTF-8, so a source path or folder name with diacritics works in Windows PowerShell 5.1 too.

## Optional: remove Windows.old

After a Windows upgrade, `C:\Windows.old` keeps the previous version, often 10 to 30 GB. Windows removes it after about 10 days, or through Settings > System > Storage > Temporary files. When that option is missing or never finishes, `remove-windows-old.ps1` does it with the same attitude as the offload: check first, refuse when unsure, say why. Once it has run you can no longer roll back to the previous Windows version.

```
powershell -NoProfile -ExecutionPolicy Bypass -File remove-windows-old.ps1 -WhatIf
powershell -NoProfile -ExecutionPolicy Bypass -File remove-windows-old.ps1 -Force
```

Run it with `-WhatIf` first. It runs the checks on the target and the paths and prints what it would do, without changing anything and without administrator rights. It cannot check `-Force` and administrator rights, and it does not show how long step 3 would take. The real run needs a 64-bit PowerShell opened with "Run as administrator" and `-Force`. There is no yes/no prompt on purpose: a prompt is answered by a single empty line on stdin, so an agent or a wrapper could confirm it without a human.

It refuses (exit 2), and deletes nothing, when:

- the path is not a plain local path: UNC, `\\?\`, another PowerShell provider, `*` or `?`, or `%` and `!`, which `cmd` would expand into another folder. This is checked on the full path too, so `-Target Windows.old` typed in a folder named `%USERNAME%` is refused,
- the target is not a folder named `Windows.old`, or does not look like an old install (no real `Windows\System32` inside; a link there does not count),
- the target is the running Windows folder, sits inside it or contains it. This is compared on the path as written and on the path Windows resolves (a junction higher up in the path, a `subst` drive), and always against this machine's real Windows folder as Windows reports it, whatever `-RunningWindows` says (that parameter exists only for the tests),
- the target itself is a junction or symlink (or its attributes cannot be read), the running Windows kernel cannot be found, or PowerShell runs as 32-bit,
- `-Force` is missing, or PowerShell is not elevated.

Then:

1. A restore point, unless `-SkipRestorePoint`. When Windows skips it (one per 24 hours by default, System Protection off, Windows Server), the output says "NOT created" and the script goes on. A restore point protects the running system; it does not bring Windows.old back.
2. `rd /s /q`. It removes junctions and symlinks inside the folder as links, without deleting what they point to.
3. Only if something is left (most of a real Windows.old belongs to TrustedInstaller): a walk through what is left, one folder at a time, that never follows a link. A link it finds is removed as a link. Each folder gets owner Administrators and one rule, full control for Administrators. The script sets both itself, on a handle opened on the folder (a link would be opened as the link and skipped), with a call that changes only that folder and passes nothing on to what is inside. `takeown /R` and `icacls /T` would walk through a junction inside Windows.old and change the owner and permissions of live files elsewhere on the disk, which is why they are not used. Starting `takeown` and `icacls` once per folder instead would be safe but slow: a real Windows.old has a couple of hundred thousand folders, and at about a tenth of a second per process that is many hours. In-process it should take milliseconds per folder (not timed on a real Windows.old). A read-only file loses that attribute, because `rd` cannot clear it without rights on the file itself; a file with more than one hard link is left as it is, since its attributes would change under its other names too. Folders left behind after exit 4 or 5 keep only the Administrators rule. The walk stops after `-StepTimeoutMinutes` (60).
4. `rd /s /q` again, then a check that the running Windows kernel is still where it was, and the free space before and after.

Exit codes: 0 removed (or nothing to remove, or `-WhatIf`), 1 unexpected error (for example `Add-Type` blocked by AppLocker, WDAC or Constrained Language Mode; the script stops where it is), 2 refused, 3 the running Windows kernel is missing afterwards, 4 part of the folder is still there (locked files; restart and run it again), 5 the walk in step 3 hit its time limit (run it again; it goes on with what is left). Each `rd` gets at most an hour. A log goes to `%TEMP%\remove-windows-old.log`.

## Optional: a nightly backup that does not lie about being complete

`safe-offload.ps1` moves folders away for good. `nightly-backup.ps1` is the other half: a one-way nightly copy of a few user folders, for a laptop that sleeps, wakes up without network and sometimes gets a second, by-hand run on top of the scheduled one.

```
powershell -NoProfile -File nightly-backup.ps1 -Remote gdrive:backup -DryRun
powershell -NoProfile -File nightly-backup.ps1 -Remote gdrive:backup
```

Each folder goes to `<Remote>/current/<folder>` with `rclone sync`. A file deleted or overwritten on the PC is not lost on the remote: it moves to `<Remote>/deleted/<UTC time>_<process id>-<pass>/<folder>`, a new one for every rclone call (for example `deleted/2026-01-15_000312Z_4242-1/Documents`), so neither two runs in the same second nor a clock set back reuse one, and a file changed twice on the same day keeps both older versions. For the same reason rclone runs with `--retries 1`: its own retry would reuse the same backup folder. A folder that fails is tried again by the next run. Nothing ever comes back to the PC. `desktop.ini`, `node_modules`, `__pycache__` and `.tmp.driveupload` are always left out, and so are junctions and symlinks inside a folder (rclone's default); add your own with `-Exclude`.

Why it looks the way it does. My own backup reported "last complete backup" for six weeks while one of the folders had not finished once. Each line below fixes one way that happened:

| Problem | What the script does |
|---|---|
| A run killed after the first folder was written down as complete | `status.json` says `complete` only when every configured folder finished with rclone exit 0. The list is fixed when the run starts, so a folder that fails and then disappears still counts, and a configured folder that is missing (an unplugged drive) makes the run incomplete unless you pass `-AllowMissing`. `last_complete` moves only on a complete run. A dry run is never `complete`; `dry_run_ok` says whether it ran through. `expected` lists the folders the run had to finish, so a by-hand run with fewer folders (it moves `last_complete` too) can be told apart from the nightly one. The first thing a run writes is `complete: false`, so a killed run or a run that refuses to start never leaves the previous run's `complete: true` behind; a killed run also leaves `end` empty. If `status.json` itself cannot be written, the run stops with exit 1 and a FATAL line in the log. The script exits 1 when the run is not complete, so the Task Scheduler result shows it too. |
| `--max-duration` counts sleep, so after the lid was closed a folder was cut off right after wake-up | The per-folder limit (`-PerFolderMinutes`, 300) is awake time (`QueryUnbiasedInterruptTime`). When rclone stops on its time limit (exit 10) and awake time is left, the same folder is started again with the rest. The PC is kept from idle sleep while the script runs. |
| Right after wake-up every folder failed on "no such host" | The script waits up to `-NetworkWaitSeconds` (900) until `-WaitForHost` resolves, then runs anyway and lets rclone report a real failure. |
| A by-hand catch-up run and the scheduled one ran at the same time | A named `Global\` mutex, so a scheduled run in another logon session sees it too. It is taken before anything else, so the second run only writes "skip" to the log, exits 0 and does not touch the status file. Windows frees the mutex when the first process ends, also when it is killed, but the rclone it started keeps running: a run that finds an rclone still syncing into `<Remote>/current/` skips the same way. |
| A folder with many subfolders took 6 to 34 minutes with nothing to copy | `--fast-list --no-update-dir-modtime`: the same folder now takes about 24 seconds. |

| Parameter | Default | |
|---|---|---|
| `-Remote` | (required) | rclone remote and path, for example `gdrive:backup` |
| `-Folders a,b,c` | `Documents,Desktop,Pictures,Downloads` | a name is taken under `-Root`, a full path as it is. Two folders with the same name (case ignored), a drive root and a bare drive letter are refused. With `powershell -File` the list arrives as one string and is split on commas; a folder with a comma in its name is found as long as it exists (`-Folders "Pictures,Tax, 2026"` backs up `Pictures` and `Tax, 2026`) |
| `-AllowMissing` | off | a configured folder that is missing is skipped instead of making the run incomplete |
| `-Root` | your user folder | |
| `-StateDir` | `~/.nightly-backup` | `backup.log` (rotated at 50 MB) and `status.json` |
| `-PerFolderMinutes` | 300 | awake minutes per folder; at least 1 |
| `-MaxDelete` | 500 | rclone `--max-delete` per folder, so a mistake on the PC cannot empty the backup |
| `-WaitForHost`, `-NetworkWaitSeconds`, `-SkipNetworkWait` | `oauth2.googleapis.com`, 900 | which name must resolve before the run starts |
| `-BwLimit` | none | rclone `--bwlimit`, for example `"07:00,4M 23:00,off"` |
| `-Exclude`, `-RcloneArgs` | none | extra rclone filters and flags; to pass more than one, call the script with `-Command` instead of `-File`. these flags are refused, because they skip copies or replace the script's own safeguards: `--dry-run`, `-n` (also as `-n=true` or inside `-cn`), `--interactive`, `-u`/`--update`, `--ignore-existing`, `--size-only`, `--compare-dest`, `--copy-dest`, `--max-depth`, `--backup-dir`, `--suffix`, `--max-delete`, `--log-file`, `--retries`, `--max-duration`. rclone also reads every flag from an `RCLONE_<FLAG>` environment variable, so any `RCLONE_*` variable other than `RCLONE_CONFIG`, `RCLONE_CONFIG_PASS` and `RCLONE_CONFIG_<REMOTE>_*` stops the run. Filters are not checked: `-Exclude '**'` or `--min-age 1y` would make a run that copied nothing count as complete |
| `-Rclone`, `-Config` | `rclone`, rclone's own | |
| `-DryRun` | off | rclone `--dry-run`; never `complete`, never moves `last_complete` |
| `-MutexName` | `Global\NightlyRcloneBackup` | give a second, unrelated backup its own name |

Two one-off overrides work without editing the scheduled task: `$env:NIGHTLY_BACKUP_PER_FOLDER_MIN = 1440` to catch up a large backlog once, and `$env:NIGHTLY_BACKUP_MAX_DELETE_DESKTOP = 50000` after you reorganised one folder and moved many paths (the deletions still go to `deleted/<UTC time>`). Both are logged; a value that is not a number stops the run (`NIGHTLY_BACKUP_PER_FOLDER_MIN`) or is logged and ignored (`MAX_DELETE`).

To run it every night, create a Task Scheduler task that starts `conhost.exe --headless powershell -NoProfile -File C:\path\to\nightly-backup.ps1 -Remote gdrive:backup`. You can also tick "Wake the computer to run this task". With `conhost --headless` there is no console window: when Windows Terminal is the default terminal, a "hidden" PowerShell gets a window, and closing that window kills the run.

## Tests

```
powershell -NoProfile -File tests\run-tests.ps1
powershell -NoProfile -File tests\run-tests.ps1 -Rclone C:\tools\rclone.exe
```

The tests build throwaway folders in the temp directory and use a second local folder as the "remote", which rclone accepts with no config, so nothing leaves the machine. They cover the happy path, a source path and a folder name with diacritics, a folder with brackets in its name, a folder changed after `list`, a corrupted remote file, a remote file lost after `check`, a file overwritten after `check` with an old date, a folder renamed into a checked name, a remote file that `copy` must not overwrite, a file held open during `delete`, empty subfolders, a leftover `.offload-pending` folder (never listed, `list` warns about it), and a state folder from another source. Most of those came from two rounds of blind review: the first found two ways the first version could delete data, the second found a third (a file written during the final check), which the rename-aside step closes. [examples/test-run.txt](examples/test-run.txt) is the output of one run, with the temp path shortened to `%TEMP%` (a non-UTF-8 console prints the diacritics as plain letters, and the Windows error text is shortened to its English wording). CI runs them on Windows.

```
powershell -NoProfile -ExecutionPolicy Bypass -File tests\run-windows-old-tests.ps1
```

In a normal shell the Windows.old tests never let the script delete anything. They build fake layouts in the temp directory (a fake "running Windows" with `System32\ntoskrnl.exe`, a fake `Windows.old` with `Windows\System32`) and run `-WhatIf` and refusals: a valid layout under `-WhatIf` (every check passes, every file is still there), the same target written as a relative path with `..\`, another case and a trailing backslash, a missing target, a target with another name, a `Windows.old` that is not an old install, the target being the running Windows, inside it or containing it, the target being a junction, the target reached through a junction higher up in the path and through a `subst` drive, a `Windows` folder inside the target that is a junction, paths with `%`, `*`, a registry path, UNC and `\\?\`, a real run without `-Force`, without administrator rights, from 32-bit PowerShell, a fake `-RunningWindows` next to a target inside the real Windows folder, and the defaults on the machine itself with `-WhatIf`.

One more normal-shell case: `-Target Windows.old` typed in a folder named `%USERNAME%` is refused on the full path.

In an elevated shell, which is what the CI runner is, two more tests really delete fake `Windows.old` folders in the temp directory. The first has a folder only TrustedInstaller may touch with a read-only file in it, and two junctions pointing at a canary folder outside. It checks that the protected folder really cannot be listed after the setup, that the folder-by-folder step ran, removed the junction inside it as a link and cleared the read-only file, that the fake folder is gone, and that the owner and permissions of the canary folder and file are unchanged. The second runs with `-StepTimeoutMinutes 0`, expects exit 5 with the protected part still there, and then a second run that removes the rest. No test touches a real `C:\Windows.old`; on the machine itself the script has only run with `-WhatIf`.

Most of these cases came from two rounds of blind review. The first found that the fallback step of the first version could never run (one line on stderr ended the script under `$ErrorActionPreference = 'Stop'`), that `takeown /R` and `icacls /T` follow junctions, and that `cmd` would expand `%` in the path into another folder. The second found that `%` still got through in the current folder of a relative target, that one `takeown` and one `icacls` process per folder would take about 13 hours on a real Windows.old, and that the elevated test's own setup used `icacls /T` through the junction it was meant to protect. [examples/windows-old-test-run.txt](examples/windows-old-test-run.txt) is the output of one run in a normal shell.

```
powershell -NoProfile -File tests\run-nightly-backup-tests.ps1
```

The nightly backup tests use a fake user folder in the temp directory and a local folder as the remote. A big file with a low `-BwLimit` makes a folder slow enough to test what happens mid-run: a run killed after the first folder (not complete, `last_complete` unchanged, Desktop not recorded), a folder cut off by the time limit (exit 10 recorded, the next folder still runs, the script exits 1), a second run while one is going (skips, status untouched) and a run after the first one was killed (gets the mutex). They also cover a dry run, a configured folder that is missing (incomplete, or skipped with `-AllowMissing`), a file deleted locally landing in `deleted/<UTC time>_<pid>-1`, a file changed twice on the same day (both older versions kept), a host that never resolves (waits only `-NetworkWaitSeconds`, logs it, still runs), `-PerFolderMinutes 0`, a dry run hidden in `-RcloneArgs` (also as `-cn` and `-n=true`) or in `RCLONE_DRY_RUN`, `RCLONE_EXCLUDE` in the environment (refused) and a remote defined in `RCLONE_CONFIG_*` (allowed), `--backup-dir` and `--ignore-existing` in `-RcloneArgs`, a status file that cannot be written, a locked file (one rclone attempt, no retry into the same backup folder), a refused start replacing an old `complete: true`, an override that is not a number, a drive root, a bare drive letter, two folders whose names differ only in case, a folder with a comma in its name alone and in a list, a folder that disappears before its turn (still counts), an rclone left running by a killed run (the next run skips), a log over 50 MB that cannot be moved (the run goes on), the by-hand overrides and `-MaxDelete` stopping a folder without losing anything. Most of these came from three rounds of blind review. The first found that a second change on the same day lost the older copy and four ways to make the status say "complete" when a folder had not finished. The second found that rclone's own retry lost an older copy the same way, more ways to hide a dry run, and that an orphaned rclone could overlap the next run. A third found two more ways around the dry-run check (`-n=true` and `RCLONE_*` variables) and a backup folder name that two runs in the same second could share. A background run is stopped together with the rclone it started and nothing else, so a real backup using the same rclone is left alone. [examples/nightly-backup-test-run.txt](examples/nightly-backup-test-run.txt) is the output of one run. Sleep and wake-up are not simulated, so the retry after a time limit eaten by sleep is not covered by the tests (a log rotation that fails is; one that works is not): the awake-time limit was checked on a real laptop, not in CI. The `Global\` mutex across logon sessions is not tested either (the tests use their own mutex name).

## License

MIT, see [LICENSE](LICENSE).

---

<sub>Part of <a href="https://github.com/terezakohutova">Tereza Kohutová's collection</a> of tested tools for marketing work with Claude Code.</sub>

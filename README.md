# Safe offload to cloud storage

The disk is full and a few folders of old projects are the obvious thing to move. Most people copy them somewhere, look at the destination, and delete. This script does the same thing in five steps, each refusing to run unless the step before it actually worked:

| Step | What it does | Refuses when |
|---|---|---|
| `list` | Freezes the list of subfolders where nothing changed since `-OlderThan` (default 30 days). Only reads. | |
| `copy` | `rclone copy` of exactly those folders. Never `sync`, so nothing on the remote is ever deleted. Runs in the background unless `-Wait`. | there is no frozen list, or a copy already runs |
| `status` | Is the copy still running, and the end of its log. | |
| `check` | `rclone check --one-way`: every local file must be on the remote with the same size and hash. | the copy still runs |
| `delete` | Deletes only folders from the frozen list. | check did not pass; a folder changed after the list was frozen; the remote holds fewer files than the local folder; the list was frozen for a different source |

The last two refusals are there because `check` and `delete` can be hours apart. Someone (or some agent) can keep working in a folder after it was frozen, and a remote can lose files after it was checked. In both cases the folder stays where it is and the output says why.

One PowerShell file, Windows PowerShell 5.1 or PowerShell 7, plus [rclone](https://rclone.org) with a remote you already set up (`rclone config`). I run it from Claude Code: the agent runs `list`, shows me what got frozen, and only goes on to `copy`, `check` and `delete` when I say so.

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

Folder names with `[`, `]`, `{`, `}`, `*` or `?` are escaped in the rclone filter. Without that, rclone would read them as a pattern and quietly skip the folder in both copy and check.

## Tests

```
powershell -NoProfile -File tests\run-tests.ps1
powershell -NoProfile -File tests\run-tests.ps1 -Rclone C:\tools\rclone.exe
```

The tests build throwaway folders in the temp directory and use a second local folder as the "remote", which rclone accepts with no config, so nothing leaves the machine. They cover the happy path, a folder with brackets in its name, a folder changed after `list`, a corrupted remote file, a remote file lost after `check`, and a state folder from another source. [examples/test-run.txt](examples/test-run.txt) is the unedited output of one run, with the temp path shortened to `%TEMP%`. CI runs them on Windows.

## License

MIT, see [LICENSE](LICENSE).

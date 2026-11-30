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

One PowerShell file (tested on Windows PowerShell 5.1), plus [rclone](https://rclone.org) with a remote you already set up (`rclone config`). I run it from Claude Code: the agent runs `list`, shows me what got frozen, and only goes on to `copy`, `check` and `delete` when I say so.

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

## Tests

```
powershell -NoProfile -File tests\run-tests.ps1
powershell -NoProfile -File tests\run-tests.ps1 -Rclone C:\tools\rclone.exe
```

The tests build throwaway folders in the temp directory and use a second local folder as the "remote", which rclone accepts with no config, so nothing leaves the machine. They cover the happy path, a source path and a folder name with diacritics, a folder with brackets in its name, a folder changed after `list`, a corrupted remote file, a remote file lost after `check`, a file overwritten after `check` with an old date, a folder renamed into a checked name, a remote file that `copy` must not overwrite, a file held open during `delete`, empty subfolders, a leftover `.offload-pending` folder (never listed, `list` warns about it), and a state folder from another source. Most of those came from two rounds of blind review: the first found two ways the first version could delete data, the second found a third (a file written during the final check), which the rename-aside step closes. [examples/test-run.txt](examples/test-run.txt) is the output of one run, with the temp path shortened to `%TEMP%` (a non-UTF-8 console prints the diacritics as plain letters, and the Windows error text is shortened to its English wording). CI runs them on Windows.

## License

MIT, see [LICENSE](LICENSE).

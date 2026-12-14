# One-way nightly backup of a few user folders to an rclone remote. Nothing ever comes back to the PC.
#   <Remote>/current/<folder>              = copy of the local folder (rclone sync, minus the excludes below)
#   <Remote>/deleted/<UTC time>/<folder>   = files deleted or overwritten locally, kept instead of being lost
# Built for a laptop that sleeps: the time limit counts awake time only, the script waits for DNS
# after wake-up, two runs never overlap, and the status file says "complete" only when EVERY
# configured folder really finished.
#
#   powershell -NoProfile -File nightly-backup.ps1 -Remote gdrive:backup
#   powershell -NoProfile -File nightly-backup.ps1 -Remote gdrive:backup -DryRun
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Remote,
    [string[]]$Folders = @('Documents', 'Desktop', 'Pictures', 'Downloads'),
    [string]$Root = $env:USERPROFILE,
    [string]$StateDir = (Join-Path $HOME '.nightly-backup'),
    [string]$Rclone = 'rclone',
    [string]$Config = '',
    [int]$PerFolderMinutes = 300,
    [int]$MaxDelete = 500,
    [string]$WaitForHost = 'oauth2.googleapis.com',
    [int]$NetworkWaitSeconds = 900,
    [switch]$SkipNetworkWait,
    [switch]$AllowMissing,
    [string]$BwLimit = '',
    [string[]]$Exclude = @(),
    [string[]]$RcloneArgs = @(),
    [string]$MutexName = 'Global\NightlyRcloneBackup',
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force $StateDir | Out-Null
$log = Join-Path $StateDir 'backup.log'
$statusFile = Join-Path $StateDir 'status.json'
# The log is best effort: a log viewer holding it open must never stop the backup itself.
function Write-Log([string]$line) {
    try {
        $fs = [IO.File]::Open($log, 'Append', 'Write', 'ReadWrite')
        try { $b = [Text.Encoding]::UTF8.GetBytes("$line`r`n"); $fs.Write($b, 0, $b.Length) } finally { $fs.Close() }
    } catch {}
}

# Never two runs at once (a by-hand catch-up may still be going when the scheduled one starts).
# Global\ so that a scheduled run in another logon session (session 0) and a by-hand run see the same
# mutex. Windows releases it when the process ends, also when it is killed. Nothing else is done
# before this point, so a second run never touches the log rotation or the status file.
$mutex = $null; $got = $false
try {
    $mutex = New-Object System.Threading.Mutex($false, $MutexName)
    try { $got = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $got = $true }  # the previous run was killed
} catch [System.UnauthorizedAccessException] { $got = $false }  # held by a run under another account
if (-not $got) { Write-Log "skip $(Get-Date -Format s): another run is still going"; Write-Output 'Skipped: another run is still going.'; exit 0 }

# Killing this script does not kill the rclone it started: an orphaned rclone may still be syncing
# into the same remote although the mutex is free. Treat it as a run that is still going.
$orphans = @(Get-CimInstance Win32_Process -Filter "Name = 'rclone.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine.Contains("$Remote/current/") })
if ($orphans.Count) {
    Write-Log "skip $(Get-Date -Format s): rclone pid $($orphans.ProcessId -join ',') from an earlier run still syncing to $Remote"
    Write-Output "Skipped: an rclone from an earlier run is still syncing (pid $($orphans.ProcessId -join ','))."
    $mutex.ReleaseMutex(); exit 0
}

$lastComplete = $null
try { $lastComplete = (Get-Content -LiteralPath $statusFile -Raw -Encoding UTF8 | ConvertFrom-Json).last_complete } catch {}
$status = [ordered]@{ start = (Get-Date -Format s); end = $null; pid = $PID; dry_run = [bool]$DryRun; dry_run_ok = $null; complete = $false; expected = @(); error = $null; last_complete = $lastComplete; folders = [ordered]@{} }
function Save-Status {
    # write aside and swap, so a run killed mid-write never leaves half a JSON file
    $tmp = "$statusFile.tmp"
    [IO.File]::WriteAllText($tmp, ($status | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding $false))
    Move-Item -LiteralPath $tmp -Destination $statusFile -Force
}
$items = @(); $expected = @(); $awakeHeld = $false
try {
    Save-Status   # from here on the status says "running, not complete", whatever the previous run said
    # Keep the log from growing forever (INFO lists every file): one previous generation.
    if ((Test-Path $log) -and (Get-Item $log).Length -gt 50MB) {
        try { Move-Item $log "$log.1" -Force } catch { Write-Log "log rotation failed ($_), going on with the same log" }
    }
    Write-Log "start $(Get-Date -Format s)$(if ($DryRun) { ' --dry-run' })"
    # One-off overrides by hand, without editing the scheduled task:
    #   $env:NIGHTLY_BACKUP_PER_FOLDER_MIN = 1440           catch up a large backlog once
    #   $env:NIGHTLY_BACKUP_MAX_DELETE_DESKTOP = 50000      after a reorganisation moved many paths in ONE folder
    $envMin = $env:NIGHTLY_BACKUP_PER_FOLDER_MIN
    if ($envMin) {
        if ($envMin -notmatch '^\s*[0-9]{1,6}\s*$') { throw "NIGHTLY_BACKUP_PER_FOLDER_MIN must be a whole number of minutes, got '$envMin'" }
        $PerFolderMinutes = [int]$envMin; Write-Log "per-folder limit $PerFolderMinutes min (by hand)"
    }
    if ($PerFolderMinutes -lt 1) { throw "PerFolderMinutes must be at least 1 (rclone reads --max-duration 0 as 'no limit')" }
    # Anything that makes rclone skip the copy, or moves the script's own safeguards, would let a run that
    # backed up nothing count as complete. Filters (-Exclude, --min-age and the like) are your call: see README.
    $bad = @($RcloneArgs | Where-Object { $_ -match '^--(dry-run|interactive|backup-dir|suffix|max-delete|log-file|retries|max-duration|ignore-existing|compare-dest|copy-dest|update|size-only|max-depth)(=.*)?$' -or $_ -cmatch '^-[a-zA-Z]*[niu][a-zA-Z]*(=.*)?$' })
    if ($bad.Count) { throw "not allowed in -RcloneArgs: $($bad -join ' ') (use -DryRun for a dry run; the others are set by this script)" }
    # rclone reads every flag from RCLONE_<FLAG> too (RCLONE_DRY_RUN, RCLONE_EXCLUDE, ...). Only the config
    # ones are allowed: RCLONE_CONFIG, RCLONE_CONFIG_PASS and remotes defined as RCLONE_CONFIG_<REMOTE>_<KEY>.
    $envFlags = @(Get-ChildItem Env: | Where-Object { $_.Name -like 'RCLONE_*' -and $_.Name -notlike 'RCLONE_CONFIG*' } | ForEach-Object Name)
    if ($envFlags.Count) { throw "rclone flags set in the environment: $($envFlags -join ', '); unset them (use -DryRun for a dry run, -Exclude and -RcloneArgs for the rest)" }
    if (-not (Get-Command $Rclone -ErrorAction SilentlyContinue)) { throw "rclone not found ($Rclone)" }

    # Folders: "-Folders a,b" through powershell -File arrives as one string, so it is split on commas.
    # A folder may have a comma in its name: from each position the longest run of pieces that, joined
    # back with commas, is an existing folder wins ("Tax, 2026,Pictures" -> "Tax, 2026" and "Pictures").
    $list = foreach ($f in $Folders) {
        $pieces = $f -split ','
        $i = 0
        while ($i -lt $pieces.Count) {
            $take = $null
            for ($j = $pieces.Count - 1; $j -ge $i; $j--) {
                $cand = ($pieces[$i..$j] -join ',').Trim()
                $cp = if ([IO.Path]::IsPathRooted($cand)) { $cand } else { Join-Path $Root $cand }
                if ($cand -and (Test-Path -LiteralPath $cp -PathType Container)) { $take = $cand; $i = $j + 1; break }
            }
            if (-not $take) { $take = $pieces[$i].Trim(); $i++ }   # missing folder: one piece
            if ($take) { $take }
        }
    }
    if (-not @($list).Count) { throw 'no folders to back up' }
    $items = @(foreach ($f in $list) {
        if ($f -match '^[A-Za-z]:$') { throw "cannot back up '$f': write the folder in full (a bare drive letter means that drive's current folder)" }
        $path = [IO.Path]::GetFullPath($(if ([IO.Path]::IsPathRooted($f)) { $f } else { Join-Path $Root $f }))
        $name = Split-Path $path.TrimEnd('\', '/') -Leaf
        if ($path.TrimEnd('\', '/') -eq [IO.Path]::GetPathRoot($path).TrimEnd('\', '/') -or -not $name -or $name -match '[:\\/]') { throw "cannot back up '$f': no folder name to use on the remote (a drive root?)" }
        [pscustomobject]@{ Name = $name; Path = $path; Existed = (Test-Path -LiteralPath $path -PathType Container) }
    })
    $dupes = @($items | Group-Object Name | Where-Object Count -gt 1 | ForEach-Object Name)
    if ($dupes.Count) { throw "two folders would land in the same remote folder: $($dupes -join ', ')" }
    # Which folders must finish for "complete": all of them, decided now, not at the end (a folder that
    # fails and then disappears must not drop out of the count). -AllowMissing: only those there at the start.
    $expected = @($items | Where-Object { $_.Existed -or -not $AllowMissing } | ForEach-Object Name)

    # Keep the system awake while the run lasts. This blocks idle sleep only; closing the lid still suspends.
    Add-Type -Namespace NightlyBackup -Name Power -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags); [DllImport("kernel32.dll")] public static extern bool QueryUnbiasedInterruptTime(out ulong t);'
    [void][NightlyBackup.Power]::SetThreadExecutionState([uint32]2147483649); $awakeHeld = $true  # ES_CONTINUOUS | ES_SYSTEM_REQUIRED (a hex literal is negative in PS 5.1)

    # Right after wake-up the network is often not there yet, and every folder failed on
    # "no such host". Wait for DNS first; if it never comes, run anyway and let rclone report it.
    if ($WaitForHost -and -not $SkipNetworkWait) {
        $waited = 0; $ok = $false
        while ($true) {
            try { [void][System.Net.Dns]::GetHostAddresses($WaitForHost); $ok = $true; break } catch {}
            if ($waited -ge $NetworkWaitSeconds) { break }
            $step = [Math]::Max(1, [Math]::Min(30, $NetworkWaitSeconds - $waited)); Start-Sleep -Seconds $step; $waited += $step
        }
        if (-not $ok) { Write-Log "network not ready after $waited s ($WaitForHost), running anyway" }
        elseif ($waited -gt 0) { Write-Log "network wait $waited s" }
    }

    # rclone's --max-duration counts wall-clock time, sleep included, so a folder was cut off right after
    # wake-up. QueryUnbiasedInterruptTime does not advance during sleep: the per-folder limit counts awake time.
    function Get-AwakeMinutes { $t = [uint64]0; [void][NightlyBackup.Power]::QueryUnbiasedInterruptTime([ref]$t); [double]$t / 600000000 }

    foreach ($it in $items) {
        if (-not (Test-Path -LiteralPath $it.Path -PathType Container)) { Write-Log "$($it.Name) missing ($($it.Path)), skipped"; continue }
        $md = $MaxDelete
        $envMd = [Environment]::GetEnvironmentVariable("NIGHTLY_BACKUP_MAX_DELETE_$($it.Name.ToUpper())")
        if ($envMd -match '^\s*[0-9]{1,9}\s*$') { $md = [int]$envMd; Write-Log "$($it.Name) max-delete $md (by hand)" }
        elseif ($envMd) { Write-Log "$($it.Name) max-delete override '$envMd' ignored (not a number)" }
        $args2 = @('sync', $it.Path, "$Remote/current/$($it.Name)",
            '--exclude', 'desktop.ini', '--exclude', 'node_modules/**', '--exclude', '__pycache__/**', '--exclude', '.tmp.driveupload/**',
            '--max-delete', $md,
            # without these two a folder with many subfolders took 6 to 34 minutes even with nothing to copy; with them, seconds
            '--fast-list', '--no-update-dir-modtime',
            '--cutoff-mode', 'soft', '--transfers', '4', '--checkers', '8',
            # No whole-sync retries inside one rclone call: a retry reuses the same --backup-dir, so a file that
            # changed between two attempts would overwrite its older copy there. A failed folder is retried
            # by the next run instead.
            '--retries', '1',
            '--log-file', $log, '--log-level', 'INFO', '--stats', '10m')
        foreach ($x in $Exclude) { $args2 += @('--exclude', $x) }
        if ($Config) { $args2 += @('--config', $Config) }
        if ($BwLimit) { $args2 += @('--bwlimit', $BwLimit) }
        if ($DryRun) { $args2 += '--dry-run' }
        $args2 += $RcloneArgs

        $t0 = Get-Date; $a0 = Get-AwakeMinutes; $passes = 0; $code = $null; $awake = 0
        do {
            $left = [int][Math]::Floor($PerFolderMinutes - $awake)
            if ($left -lt 1) { break }
            $passes++
            # A new backup folder for every rclone call: a file changed twice keeps both older versions. UTC time
            # plus process id and pass, so neither two runs in the same second nor a clock set back reuse one.
            $stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd_HHmmss') + "Z_$PID-$passes"
            & $Rclone @args2 --backup-dir "$Remote/deleted/$stamp/$($it.Name)" --max-duration "${left}m"
            $code = $LASTEXITCODE   # 0 = folder complete, 10 = time limit hit (partial, the next run continues)
            $awake = (Get-AwakeMinutes) - $a0
            Write-Log "$($it.Name) exit $code (pass $passes, awake $([int]$awake) min)"
            # exit 10 with awake time left = the limit was eaten by sleep; go on with the same folder
        } while ($code -eq 10 -and ($PerFolderMinutes - $awake) -ge 15 -and $passes -lt 8)
        $status.folders[$it.Name] = [ordered]@{ exit = $code; minutes = [int]((Get-Date) - $t0).TotalMinutes; awake_minutes = [int]$awake; passes = $passes; end = (Get-Date -Format s) }
        Save-Status
    }
} catch {
    $status.error = "$_"
    Write-Log "FATAL $(Get-Date -Format s) $_"
} finally {
    $status.end = Get-Date -Format s
    # complete = every expected folder finished with exit 0. Counting "the run ended" as complete
    # once let a run killed after the first folder report a full backup for six weeks.
    $done = @($expected | Where-Object { $status.folders.Contains($_) -and $status.folders[$_].exit -eq 0 })
    $status.expected = $expected
    # a dry run copies nothing, so it is never "complete"; dry_run_ok says whether it would have run through
    $allOk = (-not $status.error -and $expected.Count -gt 0 -and $done.Count -eq $expected.Count)
    if ($DryRun) { $status.dry_run_ok = $allOk } else { $status.complete = $allOk }
    if ($status.complete) { $status.last_complete = $status.end }
    try { Save-Status } catch { $status.error = "cannot write $statusFile ($_)"; $status.complete = $false; Write-Log "FATAL $($status.error)" }
    Write-Log "done $(Get-Date -Format s) complete=$($status.complete)"
    if ($awakeHeld) { [void][NightlyBackup.Power]::SetThreadExecutionState([uint32]2147483648) }  # ES_CONTINUOUS only = release
    $mutex.ReleaseMutex()
}
if ($status.complete) { Write-Output 'Complete: every folder finished.'; exit 0 }
if ($DryRun -and $status.dry_run_ok) { Write-Output 'Dry run: every folder ran through (nothing was copied).'; exit 0 }
if ($status.error) { Write-Output "Not complete: $($status.error)"; exit 1 }
Write-Output "Not complete: $(@($expected | Where-Object { $done -notcontains $_ }) -join ', ') did not finish (see $log)."
exit 1

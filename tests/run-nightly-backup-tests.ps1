# Tests for nightly-backup.ps1 on throwaway folders. The "remote" is a plain local folder, which rclone
# accepts with no config, so nothing leaves the machine.
#   powershell -NoProfile -File tests\run-nightly-backup-tests.ps1
#   powershell -NoProfile -File tests\run-nightly-backup-tests.ps1 -Rclone C:\tools\rclone.exe
param([string]$Rclone = 'rclone')
$ErrorActionPreference = 'Stop'
if (-not (Get-Command $Rclone -ErrorAction SilentlyContinue)) { Write-Host "rclone not found ($Rclone). Install it or pass -Rclone <path>."; exit 1 }
$Rclone = (Get-Command $Rclone).Source
$script = Join-Path (Split-Path $PSScriptRoot -Parent) 'nightly-backup.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) ('nightly-backup-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$home2 = Join-Path $root 'home'; $remote = Join-Path $root 'remote'; $state = Join-Path $root 'state'
$mutexName = 'Local\NightlyBackupTest-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$fails = 0; $passes = 0
$common = @('-Remote', $remote, '-Root', $home2, '-StateDir', $state, '-Rclone', $Rclone, '-MutexName', $mutexName, '-SkipNetworkWait')

function Run([string[]]$extra = @()) {
    $ErrorActionPreference = 'Continue'
    $out = & powershell -NoProfile -File $script @common @extra 2>&1
    "PS> nightly-backup.ps1 $($extra -join ' ')"
    $out | ForEach-Object { "    $_" }
    $script:last = ($out | Out-String)
    $script:code = $LASTEXITCODE
}
function Start-Bg([string[]]$extra = @()) {
    $a = @('-NoProfile', '-File', "`"$script`"") + ($common + $extra | ForEach-Object { if ($_ -match '\s') { "`"$_`"" } else { $_ } })
    Start-Process powershell -ArgumentList $a -PassThru -WindowStyle Hidden
}
function Status { Get-Content -LiteralPath (Join-Path $state 'status.json') -Raw -Encoding UTF8 | ConvertFrom-Json }
function LogText { Get-Content -LiteralPath (Join-Path $state 'backup.log') -Raw -Encoding UTF8 }
function Assert([bool]$cond, [string]$what) {
    if ($cond) { $script:passes++; "  PASS  $what" } else { $script:fails++; "  FAIL  $what" }
}
function Reset-Run {
    Remove-Item -Recurse -Force $home2, $remote, $state -ErrorAction SilentlyContinue
    foreach ($f in 'Documents', 'Desktop', 'Pictures') {
        $d = New-Item -ItemType Directory -Force (Join-Path $home2 $f)
        1..3 | ForEach-Object { "content $f $_" | Set-Content (Join-Path $d "file$_.txt") }
    }
    New-Item -ItemType Directory -Force $remote | Out-Null
}
function Make-Big([string]$folder, [int]$mb) {
    $f = [IO.File]::Create((Join-Path $home2 "$folder\big.bin")); $f.SetLength($mb * 1MB); $f.Close()
}
# Kill a background run and the rclone it started, and nothing else (a real backup may use the same rclone.exe).
function Stop-Run($p) {
    Get-CimInstance Win32_Process -Filter "ParentProcessId = $($p.Id)" | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; $p.WaitForExit()
}
function Wait-For([scriptblock]$cond, [int]$seconds) {
    $t = [Diagnostics.Stopwatch]::StartNew()
    while ($t.Elapsed.TotalSeconds -lt $seconds) { if (& $cond) { return $true }; Start-Sleep -Milliseconds 300 }
    return $false
}

try {
    "== 1. Dry run copies nothing and never counts as a complete backup"
    Reset-Run
    Run @('-Folders', 'Documents,Desktop,Pictures,Downloads', '-DryRun', '-AllowMissing')
    Assert ($code -eq 0 -and $last -match 'Dry run: every folder ran through') 'a dry run that runs through every folder exits 0'
    Assert (-not (Test-Path (Join-Path $remote 'current\Documents\file1.txt'))) 'dry run copies nothing'
    $s = Status
    Assert ($s.dry_run -eq $true -and $s.dry_run_ok -eq $true -and $s.complete -eq $false) 'a dry run is never complete; dry_run_ok says it ran through'
    Assert ($null -eq $s.last_complete) 'a dry run does not set last_complete'
    Assert ((LogText) -match 'Downloads missing \(.*\), skipped') 'a folder that does not exist is skipped and logged'

    "== 2. Real run, then a deleted file goes to deleted\<UTC time>"
    Run @('-Folders', 'Documents,Desktop,Pictures,Downloads')
    Assert ($code -eq 1 -and $last -match 'Not complete: Downloads') 'a configured folder that does not exist makes the run incomplete'
    Assert ($null -eq (Status).last_complete) 'and last_complete stays empty'
    Run @('-Folders', 'Documents,Desktop,Pictures,Downloads', '-AllowMissing')
    Assert ($code -eq 0) 'with -AllowMissing, a run where every existing folder finishes exits 0'
    Assert (Test-Path (Join-Path $remote 'current\Pictures\file3.txt')) 'files reach current\<folder>'
    $s = Status
    Assert ($s.complete -eq $true -and $s.last_complete -eq $s.end) 'complete run sets last_complete to its end'
    Assert (@($s.folders.PSObject.Properties.Name) -join ',' -eq 'Documents,Desktop,Pictures') 'status lists the three existing folders'
    Assert ((@($s.expected) -join ',') -eq 'Documents,Desktop,Pictures') 'and records which folders the run expected'
    $firstComplete = $s.last_complete
    Remove-Item (Join-Path $home2 'Desktop\file2.txt')
    Start-Sleep -Seconds 1
    Run @('-Folders', 'Documents,Desktop,Pictures')
    Assert (-not (Test-Path (Join-Path $remote 'current\Desktop\file2.txt'))) 'a file deleted locally leaves current\'
    $kept = Get-ChildItem -Recurse -File (Join-Path $remote 'deleted') -ErrorAction SilentlyContinue | Where-Object Name -eq 'file2.txt'
    Assert (@($kept).Count -eq 1 -and $kept[0].FullName -match '\\deleted\\\d{4}-\d{2}-\d{2}_\d{6}Z_\d+-1\\Desktop\\file2\.txt$') 'and is kept in deleted\<UTC time>\Desktop'
    # a file changed twice on the same day: both older versions stay on the remote
    'v2' | Set-Content (Join-Path $home2 'Pictures\file1.txt'); Start-Sleep -Seconds 2
    Run @('-Folders', 'Pictures')
    'v3' | Set-Content (Join-Path $home2 'Pictures\file1.txt'); Start-Sleep -Seconds 2
    Run @('-Folders', 'Pictures')
    $vers = @(Get-ChildItem -Recurse -File (Join-Path $remote 'deleted') | Where-Object { $_.FullName -match '\\Pictures\\file1\.txt$' } | ForEach-Object { (Get-Content -LiteralPath $_.FullName -Raw).Trim() })
    Assert (($vers -contains 'content Pictures 1') -and ($vers -contains 'v2')) "two overwrites on the same day keep both older versions ($($vers -join ', '))"
    Assert ((Get-Content (Join-Path $remote 'current\Pictures\file1.txt') -Raw).Trim() -eq 'v3') 'current has the newest version'
    $firstComplete = (Status).last_complete

    "== 3. A run killed after the first folder is NOT complete"
    Make-Big 'Desktop' 40
    $p = Start-Bg @('-Folders', 'Documents,Desktop,Pictures', '-BwLimit', '200k')
    $seenFirst = Wait-For { try { (Status).folders.PSObject.Properties.Name -contains 'Documents' -and (Status).pid -eq $p.Id } catch { $false } } 60
    Assert $seenFirst 'background run finished Documents and is busy with Desktop'
    Stop-Run $p
    $s = Status
    Assert ($s.complete -eq $false -and $null -eq $s.end) 'killed run: status says not complete, no end'
    Assert ($s.last_complete -eq $firstComplete) 'killed run keeps the previous last_complete'
    Assert (-not ($s.folders.PSObject.Properties.Name -contains 'Desktop')) 'Desktop is not recorded as finished'

    "== 4. A folder that hits the time limit makes the run incomplete (exit 1, not exit 0)"
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Run @('-Folders', 'Documents,Desktop,Pictures', '-PerFolderMinutes', '1', '-BwLimit', '100k', '-RcloneArgs', '--cutoff-mode=hard')
    Assert ($code -eq 1) 'run with a cut-off folder exits 1'
    $s = Status
    Assert ($s.folders.Desktop.exit -eq 10) 'Desktop records rclone exit 10 (time limit)'
    Assert ($s.complete -eq $false -and $s.last_complete -eq $firstComplete) 'last_complete stays at the last complete run'
    Assert ($s.folders.Pictures.exit -eq 0) 'the next folder still runs after a cut-off one'
    Assert ($last -match 'Not complete: Desktop') 'output names the folder that did not finish'
    "    (took $([int]$sw.Elapsed.TotalSeconds) s)"
    Remove-Item (Join-Path $home2 'Desktop\big.bin')

    "== 5. Mutex: a second run while one is going skips and leaves the status alone"
    Make-Big 'Documents' 40
    $p = Start-Bg @('-Folders', 'Documents,Desktop,Pictures', '-BwLimit', '200k')
    [void](Wait-For { try { (Status).pid -eq $p.Id } catch { $false } } 60)
    Run @('-Folders', 'Documents,Desktop,Pictures')
    Assert ($code -eq 0 -and $last -match 'Skipped: another run is still going') 'second run skips with exit 0'
    Assert ((Status).pid -eq $p.Id) 'status still belongs to the first run'
    Assert ((LogText) -match 'skip .*another run is still going') 'the skip is logged'
    Stop-Run $p
    Remove-Item (Join-Path $home2 'Documents\big.bin')
    Run @('-Folders', 'Documents,Desktop,Pictures')
    Assert ($code -eq 0 -and $last -match 'Complete') 'after the first run was killed, the next run gets the mutex and completes'
    $firstComplete = (Status).last_complete

    "== 6. No DNS: waits only as long as told, logs it, still runs"
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $ErrorActionPreference = 'Continue'
    $out = & powershell -NoProfile -File $script -Remote $remote -Root $home2 -StateDir $state -Rclone $Rclone -MutexName $mutexName -Folders Documents -WaitForHost 'no-such-host.invalid' -NetworkWaitSeconds 3 2>&1
    $ErrorActionPreference = 'Stop'
    $code = $LASTEXITCODE
    "PS> nightly-backup.ps1 -Folders Documents -WaitForHost no-such-host.invalid -NetworkWaitSeconds 3"
    $out | ForEach-Object { "    $_" }
    Assert ($sw.Elapsed.TotalSeconds -ge 3 -and $sw.Elapsed.TotalSeconds -lt 60) "waited about 3 s ($([int]$sw.Elapsed.TotalSeconds) s in all)"
    Assert ((LogText) -match 'network not ready after 3 s \(no-such-host\.invalid\), running anyway') 'logs that the network never came'
    Assert ($code -eq 0) 'the backup still runs (a local remote needs no DNS)'

    "== 7. Refusals"
    $before = Status
    Run @('-Folders', 'Pictures', '-RcloneArgs', '--dry-run')
    $s = Status
    Assert ($code -eq 1 -and $s.error -match 'not allowed in -RcloneArgs') '--dry-run hidden in -RcloneArgs is refused'
    Assert ($s.complete -eq $false -and $s.last_complete -eq $before.last_complete) 'a refused start overwrites the old complete:true with complete:false and keeps last_complete'
    Run @('-Folders', 'Pictures', '-RcloneArgs', '-cn')
    Assert ($code -eq 1 -and (Status).error -match 'not allowed in -RcloneArgs: -cn') 'a dry run hidden in combined short flags (-cn) is refused'
    Run @('-Folders', 'Pictures', '-RcloneArgs', '--backup-dir=elsewhere')
    Assert ($code -eq 1 -and (Status).error -match 'not allowed') '--backup-dir in -RcloneArgs is refused'
    Run @('-Folders', 'Pictures', '-RcloneArgs', '-n=true')
    Assert ($code -eq 1 -and (Status).error -match 'not allowed') 'a dry run written as -n=true is refused'
    Run @('-Folders', 'Pictures', '-RcloneArgs', '--ignore-existing')
    Assert ($code -eq 1 -and (Status).error -match 'not allowed') '--ignore-existing is refused'
    foreach ($v in 'RCLONE_DRY_RUN', 'RCLONE_EXCLUDE') {
        Set-Item "Env:\$v" 'true'
        Run @('-Folders', 'Pictures')
        Remove-Item "Env:\$v"
        Assert ($code -eq 1 -and (Status).error -match "rclone flags set in the environment: $v") "$v in the environment is refused"
    }
    $env:RCLONE_CONFIG_TESTREMOTE_TYPE = 'local'
    Run @('-Folders', 'Pictures')
    Remove-Item Env:\RCLONE_CONFIG_TESTREMOTE_TYPE
    Assert ($code -eq 0) 'a remote defined in RCLONE_CONFIG_* is allowed'
    $sf = Join-Path $state 'status.json'
    $hold = [IO.File]::Open($sf, 'Open', 'Read', 'Read')
    try { Run @('-Folders', 'Pictures') } finally { $hold.Close() }
    Assert ($code -eq 1 -and (Select-String -LiteralPath (Join-Path $state 'backup.log') -Pattern 'FATAL' -SimpleMatch -List)) 'a status file that cannot be written stops the run with exit 1 and a FATAL line'
    'changed so rclone must read it' | Set-Content (Join-Path $home2 'Pictures\file2.txt')
    $lockF = [IO.File]::Open((Join-Path $home2 'Pictures\file2.txt'), 'Open', 'ReadWrite', 'None')
    try { Run @('-Folders', 'Pictures') } finally { $lockF.Close() }
    $lt = Get-Content -LiteralPath (Join-Path $state 'backup.log') -Raw -Encoding UTF8
    Assert ($code -eq 1 -and $lt -match 'Attempt 1/1 failed' -and $lt -notmatch 'Attempt 2/') 'a locked file fails the folder after one attempt (no rclone retry into the same backup folder)'
    Run @('-Folders', 'C:')
    Assert ($code -eq 1 -and (Status).error -match 'bare drive letter') 'a bare drive letter is refused'
    Run @('-Folders', "Documents,$(Join-Path $root 'other\DOCUMENTS')")
    Assert ($code -eq 1 -and (Status).error -match 'same remote folder') 'two folders whose names differ only in case are refused'
    $env:NIGHTLY_BACKUP_PER_FOLDER_MIN = '99999999999'
    Run @('-Folders', 'Pictures')
    Assert ($code -eq 1 -and (Status).error -match 'whole number of minutes') 'an override that is not a sane number is refused, not ignored'
    $env:NIGHTLY_BACKUP_PER_FOLDER_MIN = '30'
    Run @('-Folders', 'Pictures')
    Remove-Item Env:\NIGHTLY_BACKUP_PER_FOLDER_MIN
    Assert ($code -eq 0 -and (LogText) -match 'per-folder limit 30 min \(by hand\)') 'a by-hand per-folder limit is logged'
    Run @('-Folders', ([IO.Path]::GetPathRoot($root) + '.'))
    Assert ($code -eq 1 -and (Status).error -match 'a drive root') 'a drive root as a folder is refused'
    $comma = New-Item -ItemType Directory -Force (Join-Path $home2 'Tax, 2026'); 'x' | Set-Content (Join-Path $comma 'a.txt')
    Run @('-Folders', 'Tax, 2026')
    Assert ($code -eq 0 -and (Test-Path -LiteralPath (Join-Path $remote 'current\Tax, 2026\a.txt'))) 'a folder with a comma in its name is backed up, not split'
    Remove-Item -Recurse -Force (Join-Path $remote 'current\Tax, 2026')
    Run @('-Folders', 'Pictures,Tax, 2026,Desktop', '-AllowMissing')
    $s = Status
    Assert ($code -eq 0 -and (@($s.folders.PSObject.Properties.Name) -join '|') -eq 'Pictures|Tax, 2026|Desktop') 'a comma folder in a list with others is found, not split into missing pieces'
    Assert (Test-Path -LiteralPath (Join-Path $remote 'current\Tax, 2026\a.txt')) 'and backed up'

    "== 8. A folder that exists at the start and disappears before its turn still counts"
    Make-Big 'Documents' 20
    $p = Start-Bg @('-Folders', 'Documents,Desktop,Pictures', '-BwLimit', '200k', '-AllowMissing')
    [void](Wait-For { try { (Status).pid -eq $p.Id } catch { $false } } 60)
    Start-Sleep -Seconds 3
    Rename-Item (Join-Path $home2 'Pictures') 'Pictures-moved'
    $p.WaitForExit()
    $s = Status
    Assert ($s.complete -eq $false -and $s.folders.Documents.exit -eq 0) 'Pictures vanished mid-run: the run is not complete'
    Rename-Item (Join-Path $home2 'Pictures-moved') 'Pictures'
    Remove-Item (Join-Path $home2 'Documents\big.bin')

    "== 9. An rclone orphaned by a killed run keeps the next run out"
    $f = [IO.File]::Create((Join-Path $home2 'Documents\orphan.bin')); $f.SetLength(30MB); $f.Close()
    $p = Start-Bg @('-Folders', 'Documents,Desktop,Pictures', '-BwLimit', '200k')
    $script:child = $null
    $found = Wait-For { $script:child = Get-CimInstance Win32_Process -Filter "ParentProcessId = $($p.Id) AND Name = 'rclone.exe'"; [bool]$script:child } 60
    Assert $found 'background run started its rclone'
    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; $p.WaitForExit()   # the parent only: its rclone keeps running
    Run @('-Folders', 'Documents,Desktop,Pictures')
    Assert ($code -eq 0 -and $last -match 'Skipped: an rclone from an earlier run is still syncing') 'next run skips while the orphaned rclone syncs'
    if ($script:child) { Stop-Process -Id $script:child.ProcessId -Force -ErrorAction SilentlyContinue; Start-Sleep -Seconds 1 }
    Remove-Item (Join-Path $home2 'Documents\orphan.bin')
    Run @('-Folders', 'Documents,Desktop,Pictures')
    Assert ($code -eq 0) 'once the orphan is gone, the next run completes'

    "== 10. A log over 50 MB that cannot be moved does not stop the run"
    $lg = Join-Path $state 'backup.log'
    $fs = [IO.File]::Open($lg, 'Open', 'ReadWrite', 'ReadWrite'); $fs.SetLength(51MB)
    try { Run @('-Folders', 'Pictures') } finally { $fs.Close() }
    Assert ($code -eq 0 -and (Status).complete -eq $true) 'the run still completes'
    Assert ([bool](Select-String -LiteralPath $lg -Pattern 'log rotation failed' -SimpleMatch -List)) 'and the failed rotation is logged'
    Run @('-Folders', 'Documents,Desktop', '-PerFolderMinutes', '0')
    Assert ($code -ne 0 -and (LogText) -match 'PerFolderMinutes must be at least 1') 'PerFolderMinutes 0 is refused (rclone would read 0 as no limit)'
    Run @('-Folders', "Documents,$(Join-Path $root 'other\Documents')")
    Assert ($code -ne 0 -and (LogText) -match 'same remote folder: Documents') 'two folders with the same name are refused'
    $env:NIGHTLY_BACKUP_MAX_DELETE_PICTURES = '7'
    Run @('-Folders', 'Pictures')
    Remove-Item Env:\NIGHTLY_BACKUP_MAX_DELETE_PICTURES
    Assert ((LogText) -match 'Pictures max-delete 7 \(by hand\)') 'a by-hand max-delete override is logged'
    Get-ChildItem (Join-Path $home2 'Documents') -File | Remove-Item
    Run @('-Folders', 'Documents', '-MaxDelete', '1')
    Assert ($code -eq 1 -and (Status).folders.Documents.exit -ne 0) 'deleting more files than -MaxDelete stops the folder and the run is not complete'
    $cur = @(Get-ChildItem (Join-Path $remote 'current\Documents') -File).Count
    $moved = @(Get-ChildItem -Recurse -File (Join-Path $remote 'deleted') | Where-Object { $_.FullName -match '\\Documents\\file\d\.txt$' }).Count
    Assert ($cur -ge 2) "at most one file left current\Documents ($cur of 3 still there)"
    Assert ($cur + $moved -eq 3) 'and none is lost: the rest sits in deleted\<date>'
} finally {
    foreach ($bg in @($p)) { if ($bg -and -not $bg.HasExited) { Stop-Run $bg } }
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}
""
"$passes passed, $fails failed"
if ($fails) { exit 1 }

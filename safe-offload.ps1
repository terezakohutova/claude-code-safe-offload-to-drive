# Moves old folders to cloud storage with rclone and deletes them locally only after the copy is verified.
#
# Run the steps one at a time; each one checks the step before it:
#   list    freezes the list of subfolders of -Source where nothing changed since -OlderThan (writes only its state)
#   copy    rclone COPY --immutable (never sync, never overwrite) of the frozen folders, in the background unless -Wait
#   status  is the copy still running, last lines of its log
#   check   rclone check --one-way: every local file must be on the remote with the same size and hash
#   delete  deletes only folders from the frozen list, only if check passed, only if nothing in them
#           changed since the list was frozen, and only if a fresh check of that one folder passes again
#
# Example:
#   powershell -NoProfile -File safe-offload.ps1 -Step list -Source D:\old-projects -Remote gdrive:archive/old-projects
#   powershell -NoProfile -File safe-offload.ps1 -Step list -Source D:\old-projects -Remote gdrive:archive/old-projects -Only alpha,beta
param(
    [Parameter(Mandatory)][ValidateSet('list', 'copy', 'status', 'check', 'delete')][string]$Step,
    [Parameter(Mandatory)][string]$Source,
    [Parameter(Mandatory)][string]$Remote,
    [datetime]$OlderThan = (Get-Date).AddDays(-30),
    [string[]]$Only,
    [string]$StateDir = (Join-Path $HOME '.safe-offload'),
    [string]$Rclone = 'rclone',
    [string]$Config = '',
    [switch]$Wait
)
$ErrorActionPreference = 'Stop'
# powershell -File passes "a,b,c" as one string
if ($Only) { $Only = @($Only -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
$Source = (Resolve-Path -LiteralPath $Source).Path.TrimEnd('\', '/')
New-Item -ItemType Directory -Force $StateDir | Out-Null
$List    = Join-Path $StateDir 'folders.txt'
$Filter  = Join-Path $StateDir 'filter.txt'
$CheckOk = Join-Path $StateDir 'check-ok.txt'
$PidFile = Join-Path $StateDir 'copy.pid'
$Meta    = Join-Path $StateDir 'source.txt'
$ConfArgs = if ($Config) { @('--config', $Config) } else { @() }

function Stop-With([string]$msg) { [Console]::Error.WriteLine($msg); exit 1 }
function Get-Newest($dir) {
    # the newest change anywhere inside, including the folder itself (a deleted file changes it)
    $times = @((Get-Item -LiteralPath $dir -Force).LastWriteTime)
    $times += Get-ChildItem -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.LastWriteTime }
    ($times | Sort-Object -Descending | Select-Object -First 1)
}
function Get-FreeGB { [math]::Round(([IO.DriveInfo]::new([IO.Path]::GetPathRoot($Source))).AvailableFreeSpace / 1GB, 2) }
function Assert-SameRun {
    if (-not (Test-Path $List)) { Stop-With 'No frozen list. Run -Step list first.' }
    $m = Get-Content -Encoding UTF8 $Meta
    if ($m[0] -ne $Source -or $m[1] -ne $Remote) { Stop-With "The frozen list belongs to $($m[0]) -> $($m[1]), not to this -Source/-Remote. Use another -StateDir or run -Step list again." }
}
function Test-CopyRunning { (Test-Path $PidFile) -and (Get-Process -Id (Get-Content $PidFile) -ErrorAction SilentlyContinue) }

switch ($Step) {
    'list' {
        $all = @(Get-ChildItem -LiteralPath $Source -Directory -Force)
        # a leftover <name>.offload-pending (an interrupted or skipped delete) is never offloaded under that name
        $pending = @($all | Where-Object { $_.Name -like '*.offload-pending' })
        if ($pending) { "Not listed, left over from an earlier delete (check and rename back by hand): $($pending.Name -join ', ')" }
        $dirs = @($all | Where-Object { $_.Name -notlike '*.offload-pending' -and (-not $Only -or $_.Name -in $Only) -and (Get-Newest $_.FullName) -lt $OlderThan })
        if ($Only) { $missing = $Only | Where-Object { $_ -notin $dirs.Name }; if ($missing) { "Left out (missing or changed after $($OlderThan.ToString('d'))): $($missing -join ', ')" } }
        $utf8 = New-Object Text.UTF8Encoding($false)   # no BOM: a BOM breaks the first rclone filter rule
        [IO.File]::WriteAllLines($List, [string[]]@($dirs | ForEach-Object { $_.Name }), $utf8)
        [IO.File]::WriteAllLines($Meta, [string[]]@($Source, $Remote), $utf8)
        # rclone glob: escape special characters, otherwise a folder would silently be neither copied nor checked
        $lines = @($dirs | ForEach-Object { '+ /' + ($_.Name -replace '([\\\[\]\{\}\*\?])', '\$1') + '/**' }) + '- **'
        [IO.File]::WriteAllLines($Filter, [string[]]$lines, $utf8)
        Remove-Item $CheckOk -ErrorAction SilentlyContinue
        $bytes = 0
        foreach ($d in $dirs) { $bytes += (Get-ChildItem -LiteralPath $d.FullName -Recurse -File -Force | Measure-Object Length -Sum).Sum }
        "Frozen: {0} folders, {1:N2} MB, nothing changed since {2:d}. List: {3}" -f $dirs.Count, ($bytes / 1MB), $OlderThan, $List
        $dirs | ForEach-Object { "  $($_.Name)" }
    }
    'copy' {
        Assert-SameRun
        if (Test-CopyRunning) { Stop-With 'A copy is already running.' }
        Remove-Item $CheckOk -ErrorAction SilentlyContinue
        $log = Join-Path $StateDir 'copy.log'
        # --immutable: a file that already exists on the remote with other content is an error, never overwritten
        $a = @('copy', $Source, $Remote) + $ConfArgs + @('--filter-from', $Filter, '--immutable', '--create-empty-src-dirs',
               '--transfers', '4', '--checkers', '8', '--tpslimit', '6',
               '--log-file', $log, '--log-level', 'INFO', '--stats', '5m')
        if ($Wait) {
            & $Rclone @a
            if ($LASTEXITCODE -ne 0) { Stop-With "rclone copy failed (exit $LASTEXITCODE), see $log" }
            "Copy finished. Log: $log"
        } else {
            $quoted = $a | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }
            $p = Start-Process -FilePath $Rclone -ArgumentList $quoted -WindowStyle Hidden -PassThru
            $p.Id | Set-Content $PidFile
            "rclone copy runs in the background (PID $($p.Id)), log: $log. Next: -Step status, then -Step check."
        }
    }
    'status' {
        if (Test-CopyRunning) { "Copy still running (PID $(Get-Content $PidFile))" } else { 'No copy running.' }
        $log = Join-Path $StateDir 'copy.log'
        if (Test-Path $log) { Get-Content $log -Tail 12 }
    }
    'check' {
        Assert-SameRun
        if (Test-CopyRunning) { Stop-With 'The copy is still running, check after it ends.' }
        Remove-Item $CheckOk -ErrorAction SilentlyContinue
        $log = Join-Path $StateDir 'check.log'
        $ErrorActionPreference = 'Continue'   # Windows PowerShell 5.1 turns native stderr into errors under Stop
        & $Rclone check $Source $Remote @ConfArgs --filter-from $Filter --one-way --checkers 8 --tpslimit 6 --log-file $log --log-level INFO 2>$null
        $code = $LASTEXITCODE
        $ErrorActionPreference = 'Stop'
        if ($code -eq 0) { (Get-Date).ToString('o') | Set-Content $CheckOk; 'CHECK OK: every file is on the remote with the same size and hash.' }
        else { Stop-With "CHECK FAILED (exit $code), nothing will be deleted. Differences in $log" }
    }
    'delete' {
        Assert-SameRun
        if (-not (Test-Path $CheckOk)) { Stop-With 'Check did not pass or did not run, deleting nothing.' }
        $okTime = [datetime](Get-Content $CheckOk)
        $listTime = (Get-Item $List).LastWriteTime
        $before = Get-FreeGB; $deleted = 0; $skipped = @()
        foreach ($name in Get-Content -Encoding UTF8 $List) {
            if (-not $name) { continue }
            $d = Join-Path $Source $name
            if (-not (Test-Path -LiteralPath $d)) { $skipped += "$name (no longer in the source)"; continue }
            if ((Get-Newest $d) -gt $listTime) { $skipped += "$name (changed after the list was frozen)"; continue }
            # Move the folder out of the way first (an atomic rename on the same disk). Anything written to the
            # old path from now on lands in a new folder that this run never touches, and a file someone holds
            # open makes the rename fail, so that folder is skipped.
            $q = Join-Path $Source ($name + '.offload-pending')
            if (Test-Path -LiteralPath $q) { $skipped += "$name ($q already exists)"; continue }
            try { [IO.Directory]::Move($d, $q) } catch { $skipped += "$name (could not be moved aside, e.g. a file in it is open: $($_.Exception.InnerException.Message -replace '\s+$', ''))"; continue }
            # Fresh hash check of exactly what will be deleted. Hours can pass between check and delete: a file
            # overwritten with an old timestamp, or a folder renamed into this name, passes the timestamp test
            # above but fails here.
            $ErrorActionPreference = 'Continue'
            & $Rclone check $q "$Remote/$name" @ConfArgs --one-way --checkers 8 --tpslimit 6 -q 2>$null
            $code = $LASTEXITCODE
            $ErrorActionPreference = 'Stop'
            if ($code -ne 0) {
                if (Test-Path -LiteralPath $d) { $skipped += "$name (fresh check failed, exit $code; kept as $q because $name was recreated meanwhile)" }
                else { [IO.Directory]::Move($q, $d); $skipped += "$name (fresh check against the remote failed, exit $code)" }
                continue
            }
            Remove-Item -LiteralPath $q -Recurse -Force; $deleted++
        }
        "Deleted {0} folders, freed {1:N2} GB, free now {2:N2} GB. Check passed at {3}." -f $deleted, ((Get-FreeGB) - $before), (Get-FreeGB), $okTime
        if ($skipped) { "Skipped, kept locally: $($skipped -join '; ')" }
    }
}

# End-to-end tests on throwaway folders. The "remote" is a plain local folder, which rclone accepts as a
# destination with no config, so nothing leaves the machine.
#   powershell -NoProfile -File tests\run-tests.ps1                       (rclone on PATH)
#   powershell -NoProfile -File tests\run-tests.ps1 -Rclone C:\tools\rclone.exe
param([string]$Rclone = 'rclone')
$ErrorActionPreference = 'Stop'
if (-not (Get-Command $Rclone -ErrorAction SilentlyContinue)) { Write-Host "rclone not found ($Rclone). Install it or pass -Rclone <path>."; exit 1 }
$script =Join-Path (Split-Path $PSScriptRoot -Parent) 'safe-offload.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) ('safe-offload-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
# a diacritic in the source path and in one folder name: Windows PowerShell 5.1 reads state files as ANSI unless told otherwise
$cz = [string][char]0x10D + [char]0x159 + [char]0x17E
$src = Join-Path $root ('source-' + $cz); $dst = Join-Path $root 'remote'; $state = Join-Path $root 'state'
$fails = 0; $passes = 0

function Step([string]$s, [string[]]$extra = @()) {
    $ErrorActionPreference = 'Continue'   # the script reports refusals on stderr
    $out = & powershell -NoProfile -File $script -Step $s -Source $src -Remote $dst -StateDir $state -Rclone $Rclone -OlderThan (Get-Date).AddDays(-7) @extra 2>&1
    "PS> safe-offload.ps1 -Step $s $($extra -join ' ')"
    $out | ForEach-Object { "    $_" }
    $script:last = ($out | Out-String)
    $script:code = $LASTEXITCODE
}
function Assert([bool]$cond, [string]$what) {
    if ($cond) { $script:passes++; "  PASS  $what" } else { $script:fails++; "  FAIL  $what" }
}
function Reset-Run {
    Remove-Item -Recurse -Force $src, $dst, $state -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force $src, $dst | Out-Null
}
function Make-Folder([string]$name, [int]$daysOld, [int]$files) {
    $d = New-Item -ItemType Directory -Force (Join-Path $src $name)
    1..$files | ForEach-Object {
        $f = Join-Path $d "file$_.txt"; "content $name $_" | Set-Content -LiteralPath $f
        (Get-Item -LiteralPath $f).LastWriteTime = (Get-Date).AddDays(-$daysOld)
    }
    $d.LastWriteTime = (Get-Date).AddDays(-$daysOld)
}

try {
    New-Item -ItemType Directory -Force $src, $dst | Out-Null
    Make-Folder 'old-alpha' 40 3
    Make-Folder 'old-beta [2024]' 60 2       # brackets: must be escaped in the rclone filter
    Make-Folder 'old-gamma' 90 2
    Make-Folder ('old-' + $cz) 45 2
    Make-Folder 'fresh-delta' 1 2

    "== 1. Happy path"
    Step 'list'
    Assert ($last -match 'Frozen: 4 folders') 'list freezes the 4 old folders'
    Assert ($last -notmatch 'fresh-delta') 'a folder changed yesterday is not listed'
    Step 'delete'
    Assert ($last -match 'Check did not pass or did not run') 'delete refuses before check'
    Step 'copy' @('-Wait')
    Assert (Test-Path -LiteralPath (Join-Path $dst 'old-beta [2024]\file2.txt')) 'copy reaches a folder name with brackets'
    Assert (-not (Test-Path -LiteralPath (Join-Path $dst 'fresh-delta'))) 'copy leaves the unlisted folder alone'
    Step 'check'
    Assert ($last -match 'CHECK OK') 'check passes on an exact copy'

    # someone works in a frozen folder after the list
    Start-Sleep -Seconds 1
    'new work' | Set-Content (Join-Path $src 'old-gamma\file3.txt')
    Step 'delete'
    Assert (-not (Test-Path -LiteralPath (Join-Path $src 'old-alpha'))) 'verified folder is deleted'
    Assert (-not (Test-Path -LiteralPath (Join-Path $src 'old-beta [2024]'))) 'verified folder with brackets is deleted'
    Assert (-not (Test-Path -LiteralPath (Join-Path $src ('old-' + $cz)))) 'verified folder with diacritics is deleted'
    Assert (Test-Path -LiteralPath (Join-Path $src 'old-gamma\file3.txt')) 'folder changed after the list is kept'
    Assert (Test-Path -LiteralPath (Join-Path $src 'fresh-delta')) 'fresh folder is kept'
    Assert ($last -match 'old-gamma \(changed after the list was frozen\)') 'delete says why it kept old-gamma'

    "== 2. A bad copy blocks deletion"
    Remove-Item -Recurse -Force $src, $dst, $state
    New-Item -ItemType Directory -Force $src, $dst | Out-Null
    Make-Folder 'old-epsilon' 30 2
    Step 'list'
    Step 'copy' @('-Wait')
    'corrupted' | Set-Content (Join-Path $dst 'old-epsilon\file1.txt')
    Step 'check'
    Assert ($last -match 'CHECK FAILED') 'check fails when a remote file differs'
    Assert ($code -ne 0) 'a failed check exits non-zero'
    Step 'delete'
    Assert (Test-Path -LiteralPath (Join-Path $src 'old-epsilon\file1.txt')) 'nothing deleted after a failed check'

    "== 3. A remote file lost after check is caught by the fresh check at delete"
    Remove-Item -Force (Join-Path $dst 'old-epsilon\file1.txt')
    Copy-Item (Join-Path $src 'old-epsilon\file1.txt') (Join-Path $dst 'old-epsilon\file1.txt')
    Step 'check'
    Remove-Item -Force (Join-Path $dst 'old-epsilon\file2.txt')
    Step 'delete'
    Assert (Test-Path -LiteralPath (Join-Path $src 'old-epsilon')) 'folder kept when a remote file went missing after check'
    Assert ($last -match 'old-epsilon \(fresh check against the remote failed') 'delete says why'

    "== 5. A file overwritten after check, with an old timestamp, is caught"
    Reset-Run
    Make-Folder 'old-zeta' 40 2
    Step 'list'; Step 'copy' @('-Wait'); Step 'check'
    $f = Join-Path $src 'old-zeta\file1.txt'
    'new content nobody has a copy of' | Set-Content -LiteralPath $f
    (Get-Item -LiteralPath $f).LastWriteTime = (Get-Date).AddDays(-50)
    Step 'delete'
    Assert (Test-Path -LiteralPath $f) 'overwritten file with an old timestamp is kept'

    "== 6. A folder renamed into a checked name after check is caught"
    Reset-Run
    Make-Folder 'old-eta' 40 3
    Make-Folder 'old-theta' 40 2
    Step 'list' @('-Only', 'old-eta'); Step 'copy' @('-Wait'); Step 'check'
    Rename-Item -LiteralPath (Join-Path $src 'old-eta') 'old-eta-kept'
    Rename-Item -LiteralPath (Join-Path $src 'old-theta') 'old-eta'
    Step 'delete'
    Assert (Test-Path -LiteralPath (Join-Path $src 'old-eta\file2.txt')) 'a different folder under the checked name is kept'

    "== 7. Copy never overwrites a different file already on the remote"
    Reset-Run
    Make-Folder 'old-iota' 40 1
    New-Item -ItemType Directory -Force (Join-Path $dst 'old-iota') | Out-Null
    'remote-only version' | Set-Content -LiteralPath (Join-Path $dst 'old-iota\file1.txt')
    Step 'list'; Step 'copy' @('-Wait')
    Assert ($code -ne 0) 'copy fails instead of overwriting'
    Assert ((Get-Content -LiteralPath (Join-Path $dst 'old-iota\file1.txt')) -eq 'remote-only version') 'the remote file is unchanged'

    "== 8. A folder with a file held open is moved aside only when free, never deleted while in use"
    Reset-Run
    Make-Folder 'old-kappa' 40 1
    New-Item -ItemType Directory -Force (Join-Path $src 'old-kappa\empty-sub') | Out-Null
    (Get-Item -LiteralPath (Join-Path $src 'old-kappa\empty-sub')).LastWriteTime = (Get-Date).AddDays(-40)
    (Get-Item -LiteralPath (Join-Path $src 'old-kappa')).LastWriteTime = (Get-Date).AddDays(-40)
    Step 'list'; Step 'copy' @('-Wait'); Step 'check'
    Assert (Test-Path -LiteralPath (Join-Path $dst 'old-kappa\empty-sub')) 'copy keeps empty subfolders'
    $h = [IO.File]::Open((Join-Path $src 'old-kappa\file1.txt'), 'Open', 'Read', 'None')
    Step 'delete'
    $h.Close()
    Assert (Test-Path -LiteralPath (Join-Path $src 'old-kappa\file1.txt')) 'folder with an open file is kept'
    Assert ($last -match 'old-kappa \(could not be moved aside') 'delete says the folder could not be moved aside'
    Step 'delete'
    Assert (-not (Test-Path -LiteralPath (Join-Path $src 'old-kappa'))) 'deleted once the file is closed'
    Assert (-not (Test-Path -LiteralPath (Join-Path $src 'old-kappa.offload-pending'))) 'no quarantine folder left behind'

    "== 10. A leftover .offload-pending folder is never listed"
    Reset-Run
    Make-Folder 'old-lambda.offload-pending' 40 1
    Step 'list'
    Assert ($last -match 'Frozen: 0 folders') 'leftover pending folder is not frozen'
    Assert ($last -match 'left over from an earlier delete') 'list warns about it'

    "== 9. State from another source is refused"
    $ErrorActionPreference = 'Continue'
    $other = Join-Path $root 'other'; New-Item -ItemType Directory -Force $other | Out-Null
    $out = & powershell -NoProfile -File $script -Step delete -Source $other -Remote $dst -StateDir $state -Rclone $Rclone 2>&1 | Out-String
    Assert ($out -match 'frozen list belongs to') 'delete refuses a list frozen for another source'
}
finally {
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}
""
"$passes passed, $fails failed"
if ($fails) { exit 1 }

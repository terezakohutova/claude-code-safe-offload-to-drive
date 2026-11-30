# End-to-end tests on throwaway folders. The "remote" is a plain local folder, which rclone accepts as a
# destination with no config, so nothing leaves the machine.
#   powershell -NoProfile -File tests\run-tests.ps1                       (rclone on PATH)
#   powershell -NoProfile -File tests\run-tests.ps1 -Rclone C:\tools\rclone.exe
param([string]$Rclone = 'rclone')
$ErrorActionPreference = 'Stop'
$script = Join-Path (Split-Path $PSScriptRoot -Parent) 'safe-offload.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) ('safe-offload-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$src = Join-Path $root 'source'; $dst = Join-Path $root 'remote'; $state = Join-Path $root 'state'
$fails = 0; $passes = 0

function Step([string]$s, [string[]]$extra = @()) {
    $ErrorActionPreference = 'Continue'   # the script reports refusals on stderr
    $out = & powershell -NoProfile -File $script -Step $s -Source $src -Remote $dst -StateDir $state -Rclone $Rclone -OlderThan (Get-Date).AddDays(-7) @extra 2>&1
    "PS> safe-offload.ps1 -Step $s $($extra -join ' ')"
    $out | ForEach-Object { "    $_" }
    $script:last = ($out | Out-String)
}
function Assert([bool]$cond, [string]$what) {
    if ($cond) { $script:passes++; "  PASS  $what" } else { $script:fails++; "  FAIL  $what" }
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
    Make-Folder 'fresh-delta' 1 2

    "== 1. Happy path"
    Step 'list'
    Assert ($last -match 'Frozen: 3 folders') 'list freezes the 3 old folders'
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
    Step 'delete'
    Assert (Test-Path -LiteralPath (Join-Path $src 'old-epsilon\file1.txt')) 'nothing deleted after a failed check'

    "== 3. A remote file missing after check is caught by the second check"
    Remove-Item -Force (Join-Path $dst 'old-epsilon\file1.txt')
    Copy-Item (Join-Path $src 'old-epsilon\file1.txt') (Join-Path $dst 'old-epsilon\file1.txt')
    Step 'check'
    Remove-Item -Force (Join-Path $dst 'old-epsilon\file2.txt')
    Step 'delete'
    Assert (Test-Path -LiteralPath (Join-Path $src 'old-epsilon')) 'folder kept when the remote has fewer files than local'
    Assert ($last -match 'remote 1 files / local 2') 'delete reports the file count mismatch'

    "== 4. State from another source is refused"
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

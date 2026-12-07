# Tests for remove-windows-old.ps1 on fake folders in the temp directory.
# In a normal shell: only -WhatIf runs and refusals, nothing is deleted, and the real C:\Windows.old is only
# looked at with -WhatIf. In an elevated shell (CI runners are) one more test really deletes a FAKE Windows.old
# in the temp directory, with a junction inside pointing at a canary folder, and checks the canary is untouched.
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\run-windows-old-tests.ps1
$ErrorActionPreference = 'Stop'
$script = Join-Path (Split-Path $PSScriptRoot -Parent) 'remove-windows-old.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) ('windows-old-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$fails = 0; $passes = 0
$isAdmin = (New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

function Run([string[]]$argv, [string]$exe = 'powershell') {
    $ErrorActionPreference = 'Continue'
    $out = & $exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script @argv 2>&1
    "PS> remove-windows-old.ps1 $($argv -join ' ')"
    $out | ForEach-Object { "    $_" }
    $script:last = ($out | Out-String)
    $script:code = $LASTEXITCODE
}
function Assert([bool]$cond, [string]$what) {
    if ($cond) { $script:passes++; "  PASS  $what" } else { $script:fails++; "  FAIL  $what" }
}
function New-FakeWindows([string]$path) {   # a "running Windows": System32\ntoskrnl.exe
    New-Item -ItemType Directory -Force (Join-Path $path 'System32') | Out-Null
    'kernel' | Set-Content (Join-Path $path 'System32\ntoskrnl.exe')
}
function New-FakeOld([string]$path) {       # an "old Windows install": Windows\System32 and some files
    New-Item -ItemType Directory -Force (Join-Path $path 'Windows\System32'), (Join-Path $path 'Program Files\App') | Out-Null
    1..5 | ForEach-Object { "file $_" | Set-Content (Join-Path $path "Program Files\App\f$_.dll") }
    'old kernel' | Set-Content (Join-Path $path 'Windows\System32\ntoskrnl.exe')
}
function Count-Files([string]$path) { @(Get-ChildItem -LiteralPath $path -Recurse -File -Force -ErrorAction SilentlyContinue).Count }
function Free-DriveLetter { foreach ($l in 'QRSTUVWXYZ'.ToCharArray()) { if (-not (Test-Path "${l}:\")) { return "${l}:" } } }

try {
    $win = Join-Path $root 'FakeWindows'; New-FakeWindows $win
    $old = Join-Path $root 'Windows.old'; New-FakeOld $old
    $n = Count-Files $old

    "== 1. -WhatIf on a valid layout: every check passes, nothing changes"
    Run @('-Target', $old, '-RunningWindows', $win, '-WhatIf')
    Assert ($code -eq 0) 'exit 0'
    Assert ($last -match 'checks passed, nothing was changed') 'says nothing was changed'
    Assert ($last -match 'What if: .*Create a restore point') 'shows the restore point it would create'
    Assert ($last -match 'What if: .*Delete the folder') 'shows the delete it would do'
    Assert ((Count-Files $old) -eq $n) 'all files still there'
    Assert ((Count-Files $win) -eq 1) 'running Windows untouched'

    "== 2. Same target written differently (relative, ..\, other case, trailing backslash)"
    Push-Location $root
    Run @('-Target', '.\sub\..\WINDOWS.OLD\', '-RunningWindows', $win, '-WhatIf')
    Pop-Location
    Assert ($code -eq 0 -and $last -match 'Target:\s+.*\\WINDOWS\.OLD\r?\n') 'resolved to the same folder, checks pass'

    "== 3. Target missing"
    Run @('-Target', (Join-Path $root 'gone\Windows.old'), '-RunningWindows', $win, '-WhatIf')
    Assert ($code -eq 0 -and $last -match 'does not exist, nothing to remove') 'exit 0, nothing to do'

    "== 4. Target not named Windows.old"
    $other = Join-Path $root 'Projects'; New-FakeOld $other
    Run @('-Target', $other, '-RunningWindows', $win, '-WhatIf')
    Assert ($code -eq 2 -and $last -match 'must be a folder named Windows.old') 'refused'
    Assert ((Count-Files $other) -eq $n) 'folder intact'

    "== 5. A Windows.old that does not look like an old install"
    $plain = Join-Path $root 'plain\Windows.old'; New-Item -ItemType Directory -Force $plain | Out-Null
    'my notes' | Set-Content (Join-Path $plain 'notes.txt')
    Run @('-Target', $plain, '-RunningWindows', $win, '-WhatIf')
    Assert ($code -eq 2 -and $last -match 'does not look like an old Windows install') 'refused'
    Assert (Test-Path (Join-Path $plain 'notes.txt')) 'file intact'

    "== 6. Target is the running Windows"
    $runOld = Join-Path $root 'r6\Windows.old'; New-FakeWindows $runOld; New-FakeOld $runOld
    Run @('-Target', $runOld, '-RunningWindows', $runOld, '-WhatIf')
    Assert ($code -eq 2 -and $last -match 'is the running Windows') 'refused'

    "== 7. Target inside the running Windows"
    $w7 = Join-Path $root 'r7\Win'; New-FakeWindows $w7; $o7 = Join-Path $w7 'Windows.old'; New-FakeOld $o7
    Run @('-Target', $o7, '-RunningWindows', $w7, '-WhatIf')
    Assert ($code -eq 2 -and $last -match 'inside the running Windows') 'refused'

    "== 8. Running Windows inside the target"
    $o8 = Join-Path $root 'r8\Windows.old'; New-FakeOld $o8; $w8 = Join-Path $o8 'Windows'; New-FakeWindows $w8
    Run @('-Target', $o8, '-RunningWindows', $w8, '-WhatIf')
    Assert ($code -eq 2 -and $last -match 'running Windows is inside the target') 'refused'

    "== 9. Target is a junction (to a folder that looks like an old install)"
    $j = Join-Path $root 'r9\Windows.old'; New-Item -ItemType Directory -Force (Split-Path $j) | Out-Null
    New-Item -ItemType Junction -Path $j -Value $old | Out-Null
    Run @('-Target', $j, '-RunningWindows', $win, '-WhatIf')
    Assert ($code -eq 2 -and $last -match 'is a link') 'refused'
    Assert ((Count-Files $old) -eq $n) 'junction target intact'
    [IO.Directory]::Delete($j, $false)   # removes only the junction

    "== 10. Target inside the running Windows, reached through a junction higher up in the path"
    $pl = Join-Path $root 'r10link'; New-Item -ItemType Junction -Path $pl -Value $w7 | Out-Null
    Run @('-Target', (Join-Path $pl 'Windows.old'), '-RunningWindows', $w7, '-WhatIf')
    Assert ($code -eq 2 -and $last -match 'Resolved through links or a subst drive') 'refused'
    [IO.Directory]::Delete($pl, $false)

    "== 11. Target inside the running Windows, reached through a subst drive"
    $drive = Free-DriveLetter
    subst $drive $w7
    try {
        Run @('-Target', "$drive\Windows.old", '-RunningWindows', $w7, '-WhatIf')
        Assert ($code -eq 2 -and $last -match 'Resolved through links or a subst drive') 'refused'
    } finally { subst $drive /d }

    "== 12. The Windows folder inside the target is a junction (to the running Windows)"
    $o12 = Join-Path $root 'r12\Windows.old'; New-Item -ItemType Directory -Force $o12 | Out-Null
    New-Item -ItemType Junction -Path (Join-Path $o12 'Windows') -Value $win | Out-Null
    New-Item -ItemType Directory -Force (Join-Path $win 'System32') | Out-Null
    Run @('-Target', $o12, '-RunningWindows', $win, '-WhatIf')
    Assert ($code -eq 2 -and $last -match 'no real Windows folder inside') 'refused'
    [IO.Directory]::Delete((Join-Path $o12 'Windows'), $false)

    "== 13. Paths that are not plain local paths"
    foreach ($bad in @("$root\%USERNAME%\Windows.old", "$root\*\Windows.old", 'HKCU:\Windows.old', "\\localhost\C$\Windows.old", "\\?\$old")) {
        Run @('-Target', $bad, '-RunningWindows', $win, '-WhatIf')
        Assert ($code -eq 2 -and $last -match 'REFUSED') "refused: $bad"
    }

    "== 14. Real run without -Force"
    Run @('-Target', $old, '-RunningWindows', $win)
    Assert ($code -eq 2 -and $last -match 'Add -Force') 'refused, nothing asked'
    Assert ((Count-Files $old) -eq $n) 'all files still there'

    "== 15. Real run with -Force but without administrator rights"
    if ($isAdmin) { "  SKIP  this shell runs as administrator (test 18 covers the real delete instead)" }
    else {
        Run @('-Target', $old, '-RunningWindows', $win, '-Force')
        Assert ($code -eq 2 -and $last -match 'Run PowerShell as administrator') 'refused'
        Assert ((Count-Files $old) -eq $n) 'all files still there'
    }

    "== 16. 32-bit PowerShell"
    $ps32 = Join-Path ([Environment]::GetFolderPath('SystemX86')) 'WindowsPowerShell\v1.0\powershell.exe'
    if ([Environment]::Is64BitOperatingSystem -and (Test-Path $ps32)) {
        Run @('-Target', $old, '-RunningWindows', $win, '-WhatIf') $ps32
        Assert ($code -eq 2 -and $last -match '32-bit PowerShell') 'refused with a clear message'
    } else { "  SKIP  no 32-bit PowerShell here" }

    "== 17. A fake -RunningWindows cannot hide the real Windows folder"
    Run @('-Target', (Join-Path ([Environment]::GetFolderPath('Windows')) 'Windows.old'), '-RunningWindows', $win, '-WhatIf')
    Assert ($code -eq 2 -and $last -match 'overlaps the Windows folder of this machine') 'refused'

    "== 18. Real delete of a FAKE Windows.old (elevated shells only): protected folder, junction inside"
    if (-not $isAdmin) { "  SKIP  not elevated (CI runs this one)" }
    else {
        # An administrator normally starts with the backup, restore and take-ownership privileges disabled.
        # If this shell has them enabled, plain rd removes even a TrustedInstaller-only folder and the
        # folder-by-folder step never runs. Disable them here; the script's process inherits that state,
        # as on a normal PC, and enables them itself.
        Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class TestPriv {
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr p, uint a, out IntPtr t);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool LookupPrivilegeValueW(string s, string n, out long l);
    [StructLayout(LayoutKind.Sequential, Pack = 4)] struct TP { public uint Count; public long Luid; public uint Attr; }
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool AdjustTokenPrivileges(IntPtr t, bool d, ref TP n, uint l, ref TP prev, out uint rl);
    // Disables one privilege; returns true when it had been enabled.
    public static bool Disable(string name) {
        IntPtr t; if (!OpenProcessToken(GetCurrentProcess(), 0x28, out t)) return false;
        try {
            TP tp = new TP(); tp.Count = 1; tp.Attr = 0;
            if (!LookupPrivilegeValueW(null, name, out tp.Luid)) return false;
            TP prev = new TP(); uint rl;
            if (!AdjustTokenPrivileges(t, false, ref tp, (uint)Marshal.SizeOf(typeof(TP)), ref prev, out rl)) return false;
            return prev.Count == 1 && (prev.Attr & 2) != 0;
        } finally { CloseHandle(t); }
    }
}
'@
        foreach ($priv in 'SeBackupPrivilege', 'SeRestorePrivilege', 'SeTakeOwnershipPrivilege') {
            if ([TestPriv]::Disable($priv)) { "  note  $priv was enabled in this shell, disabled for tests 18 and 18c" }
        }
        # Access for TrustedInstaller only. Written as a whole DACL: icacls /inheritance:r /grant:r keeps any
        # explicit entries the folder already had (GitHub's runners give SYSTEM and Administrators explicit
        # full access on new folders in Temp), and then an administrator could still list it.
        function Lock-ForTrustedInstaller([string]$path) {
            $ti = (New-Object Security.Principal.NTAccount 'NT SERVICE\TrustedInstaller').Translate([Security.Principal.SecurityIdentifier]).Value
            $sd = New-Object Security.AccessControl.DirectorySecurity
            $sd.SetSecurityDescriptorSddlForm("D:P(A;OICI;FA;;;$ti)", [Security.AccessControl.AccessControlSections]::Access)
            [IO.Directory]::SetAccessControl($path, $sd)
        }
        $o18 = Join-Path $root 'r18\Windows.old'; New-FakeOld $o18
        $canary = Join-Path $root 'canary'; New-Item -ItemType Directory -Force $canary | Out-Null
        'do not touch' | Set-Content (Join-Path $canary 'canary.txt')
        $canaryAcl = { "$((Get-Acl $canary).Sddl)|$((Get-Acl (Join-Path $canary 'canary.txt')).Sddl)" }
        $sddlBefore = & $canaryAcl
        New-Item -ItemType Junction -Path (Join-Path $o18 'Program Files\link-to-canary') -Value $canary | Out-Null
        Set-ItemProperty (Join-Path $o18 'Program Files\App\f1.dll') -Name IsReadOnly -Value $true
        # a folder only TrustedInstaller may touch, like most of a real Windows.old; plain rd fails on it
        $prot = Join-Path $o18 'Windows\System32\protected'; New-Item -ItemType Directory -Force $prot | Out-Null
        'x' | Set-Content (Join-Path $prot 'locked.sys')
        # read-only too: clearing that needs rights on the file itself, which rights on the folder do not give
        Set-ItemProperty (Join-Path $prot 'locked.sys') -Name IsReadOnly -Value $true
        New-Item -ItemType Junction -Path (Join-Path $prot 'deep-link') -Value $canary | Out-Null
        # lock the folder itself, no /T: /T would walk through deep-link and change the canary
        icacls $prot /setowner "NT SERVICE\TrustedInstaller" /C /Q | Out-Null
        if ($LASTEXITCODE) { throw "setup: icacls /setowner failed" }
        Lock-ForTrustedInstaller $prot
        $listable = $true; try { [void][IO.Directory]::GetFileSystemEntries($prot) } catch { $listable = $false }
        Assert (-not $listable) 'setup: the protected folder cannot be listed by an administrator'
        if ($listable) {
            "    diag: owner and access of the protected folder: $((Get-Acl -LiteralPath $prot).Sddl)"
            whoami /priv | Select-String 'SeBackup|SeRestore|SeTakeOwnership' | ForEach-Object { "    diag: $($_.Line.Trim())" }
            "    diag: user $(whoami), file system $((Get-Volume -DriveLetter $root[0] -ErrorAction SilentlyContinue).FileSystem)"
        }
        Assert ((& $canaryAcl) -eq $sddlBefore) 'setup: canary owner and permissions untouched by the setup'
        Run @('-Target', $o18, '-RunningWindows', $win, '-Force', '-SkipRestorePoint')
        Assert ($code -eq 0 -and $last -match 'removed\.') 'exit 0, folder removed'
        Assert ($last -match 'Taking ownership folder by folder') 'plain rd was not enough, the folder-by-folder step ran'
        Assert ($last -match 'removed [1-9]\d* link') 'the junction inside the protected folder was removed as a link'
        Assert (-not (Test-Path -LiteralPath $o18)) 'nothing left of the fake Windows.old'
        Assert (Test-Path (Join-Path $canary 'canary.txt')) 'canary behind the junctions still there'
        Assert ((& $canaryAcl) -eq $sddlBefore) 'canary folder and file: owner and permissions unchanged'
        Assert ((Count-Files $win) -eq 1) 'running Windows untouched'
        Assert ($last -match 'cleared read-only on [1-9]') 'the read-only file in the protected folder was handled'

        "== 18c. The walk hits its time limit (elevated shells only): exit 5, then a second run finishes"
        $o18c = Join-Path $root 'r18c\Windows.old'; New-FakeOld $o18c
        $prot2 = Join-Path $o18c 'Windows\System32\protected'; New-Item -ItemType Directory -Force $prot2 | Out-Null
        'x' | Set-Content (Join-Path $prot2 'locked.sys')
        # Once the script has enabled its privileges, rd alone can finish a small tree, so an open file keeps
        # part of it in place, as a file in use would on a real PC. Opened before the folder is locked.
        $held = [IO.File]::Open((Join-Path $prot2 'locked.sys'), 'Open', 'Read', 'None')
        try {
            icacls $prot2 /setowner "NT SERVICE\TrustedInstaller" /C /Q | Out-Null
            Lock-ForTrustedInstaller $prot2
            Run @('-Target', $o18c, '-RunningWindows', $win, '-Force', '-SkipRestorePoint', '-StepTimeoutMinutes', '0')
            Assert ($code -eq 5 -and $last -match 'minute limit') 'exit 5 with its own message'
            Assert (Test-Path -LiteralPath $prot2) 'the protected part is still there'
        } finally { $held.Dispose() }
        Run @('-Target', $o18c, '-RunningWindows', $win, '-Force', '-SkipRestorePoint')
        Assert ($code -eq 0 -and -not (Test-Path -LiteralPath $o18c)) 'a second run removes the rest'
    }

    "== 18b. A relative target inside a folder whose name cmd would expand (%USERNAME%)"
    $pct = Join-Path $root '%USERNAME%'; New-FakeOld (Join-Path $pct 'Windows.old')
    Push-Location -LiteralPath $pct
    try { Run @('-Target', 'Windows.old', '-RunningWindows', $win, '-WhatIf') } finally { Pop-Location }
    Assert ($code -eq 2 -and $last -match 'as a full path, contains') 'refused on the full path'

    "== 19. Defaults on this machine, -WhatIf only (real C:\Windows.old is only looked at)"
    Run @('-WhatIf')
    Assert ($code -eq 0 -and $last -notmatch 'REFUSED') 'checks pass or there is nothing to remove'
}
finally {
    Get-ChildItem -LiteralPath $root -Recurse -Force -Attributes ReparsePoint -ErrorAction SilentlyContinue |
        ForEach-Object { try { [IO.Directory]::Delete($_.FullName, $false) } catch { } }
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}
""
"$passes passed, $fails failed"
if ($fails) { exit 1 }

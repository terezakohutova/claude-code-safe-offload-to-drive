<#
.SYNOPSIS
Removes the old Windows copy (C:\Windows.old) left behind by a Windows upgrade, only after checks that it is
not the running Windows, and without ever following a link out of the folder.

.DESCRIPTION
Windows.old often holds 10 to 30 GB. Windows removes it by itself after about 10 days, or through
Settings > System > Storage > Temporary files. Use this script when that option is missing or does not finish.
After it runs, you can no longer go back to the previous Windows version.

Refuses (exit 2, nothing deleted) when:
- the path is not a plain local path (UNC, \\?\, another provider, wildcards, % or ! which cmd would expand;
  checked on the full path, so a relative target inside such a folder is refused too),
- the target is not named Windows.old, or does not look like an old Windows install
  (no real Windows\System32 folder inside; a link there does not count),
- the target is the running Windows, sits inside it, or contains it - compared both as written and as resolved
  by Windows (through junctions in the path and subst drives), and always against this machine's real Windows folder,
- the target itself is a link (junction or symlink), or its attributes cannot be read,
- the running Windows kernel (System32\ntoskrnl.exe) cannot be found, or PowerShell runs as 32-bit,
- neither -WhatIf nor -Force is given, or PowerShell does not run as administrator (except with -WhatIf).

Then:
1. a restore point (reported honestly when Windows skips it; -SkipRestorePoint to leave it out). It protects the
   running system, it does not bring Windows.old back.
2. rd /s /q, which removes links inside the folder without following them,
3. only if something is left: walk what is left without following links. Every link found is removed as a link.
   Every folder gets owner Administrators and one rule, full control for Administrators, set on a handle opened
   on the folder itself (never through a link) and without passing anything on to what is inside. This runs in
   this process, folder by folder, a few milliseconds each. takeown /R and icacls /T are not used: they would
   walk through a link inside Windows.old into another part of the disk.
4. rd /s /q once more, then a check that the running Windows kernel is still there.

Exit codes: 0 removed (or nothing to remove, or -WhatIf), 1 unexpected error (for example Add-Type blocked by
policy), 2 refused, 3 running Windows kernel missing afterwards, 4 part of the folder is still there (locked files:
restart and run again), 5 the walk in step 3 hit -StepTimeoutMinutes (run again, it goes on where it stopped).

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File remove-windows-old.ps1 -WhatIf
.EXAMPLE
# in a 64-bit PowerShell window opened with "Run as administrator"
powershell -NoProfile -ExecutionPolicy Bypass -File remove-windows-old.ps1 -Force
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    # The old copy. Default: Windows.old at the root of the system drive.
    [string]$Target = (Join-Path ([Environment]::GetFolderPath('Windows').Substring(0, 3)) 'Windows.old'),
    # The running Windows folder. Only the tests pass another one; the real one is checked anyway.
    [string]$RunningWindows = [Environment]::GetFolderPath('Windows'),
    # Required for a real run, so that no prompt (which an empty line on stdin would answer) decides.
    [switch]$Force,
    [switch]$SkipRestorePoint,
    [string]$LogPath = (Join-Path ([IO.Path]::GetTempPath()) 'remove-windows-old.log'),
    # Overall limit for step 3 (the folder-by-folder walk).
    [int]$StepTimeoutMinutes = 60
)

$ErrorActionPreference = 'Stop'

function Stop-Refused([string]$Message) {
    Write-Host "REFUSED: $Message Nothing was deleted." -ForegroundColor Red
    exit 2
}

Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Text; using Microsoft.Win32.SafeHandles;
public static class WinOldPath {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
    [StructLayout(LayoutKind.Sequential)]
    struct FileInfo { public uint Attributes; [MarshalAs(UnmanagedType.ByValArray, SizeConst = 12)] public uint[] Rest; }
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle h, out FileInfo info);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool SetKernelObjectSecurity(SafeFileHandle h, uint info, byte[] sd);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool LookupPrivilegeValueW(string system, string name, out long luid);
    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct TokenPrivilege { public uint Count; public long Luid; public uint Attributes; }
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll, ref TokenPrivilege state, uint len, IntPtr prev, IntPtr retLen);

    // An administrator holds these privileges but they start disabled. True when enabled.
    public static bool EnablePrivilege(string name) {
        IntPtr token;
        if (!OpenProcessToken(GetCurrentProcess(), 0x28, out token)) return false;   // ADJUST_PRIVILEGES | QUERY
        try {
            TokenPrivilege tp = new TokenPrivilege();
            tp.Count = 1; tp.Attributes = 2;                                          // SE_PRIVILEGE_ENABLED
            if (!LookupPrivilegeValueW(null, name, out tp.Luid)) return false;
            if (!AdjustTokenPrivileges(token, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero)) return false;
            return Marshal.GetLastWin32Error() == 0;                                  // not ERROR_NOT_ALL_ASSIGNED
        } finally { CloseHandle(token); }
    }

    // Owner and DACL of one folder, set on a handle to the folder itself:
    // FILE_FLAG_OPEN_REPARSE_POINT, so a link is opened as the link and never followed (and then skipped);
    // FILE_FLAG_BACKUP_SEMANTICS with SeRestorePrivilege, so the current DACL does not matter;
    // SetKernelObjectSecurity, which changes this one object and passes nothing on to its children.
    // 0 done, 1 cannot open, 2 not a plain folder (a link, or a file), 3 the change failed.
    static string Long(string path) { return path.StartsWith(@"\\?\") ? path : @"\\?\" + path; }

    [StructLayout(LayoutKind.Sequential)]
    struct BasicInfo { public long Created, Accessed, Written, Changed; public uint Attributes; }
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFileInformationByHandle(SafeFileHandle h, int cls, ref BasicInfo info, uint size);

    // Clears the read-only attribute of one file, so rd can delete it through the parent's rights.
    // Skipped (2) for a link, and for a file with more than one hard link: attributes belong to the file, so the
    // change would also show under its other names, which may be outside the target.
    // 0 done, 1 cannot open, 2 skipped, 3 the change failed.
    public static int ClearReadOnly(string path) {
        using (SafeFileHandle h = CreateFileW(Long(path), 0x180, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero)) {
            if (h.IsInvalid) return 1;
            FileInfo fi;
            if (!GetFileInformationByHandle(h, out fi)) return 1;
            if ((fi.Attributes & 0x400) != 0 || (fi.Attributes & 0x10) != 0 || fi.Rest[9] != 1) return 2;
            BasicInfo bi = new BasicInfo();                                           // times 0: unchanged
            bi.Attributes = fi.Attributes & ~1u;
            if (bi.Attributes == 0) bi.Attributes = 0x80;                             // FILE_ATTRIBUTE_NORMAL
            return SetFileInformationByHandle(h, 0, ref bi, (uint)Marshal.SizeOf(typeof(BasicInfo))) ? 0 : 3;
        }
    }

    public static int TakeFolder(string path, byte[] sd) {
        using (SafeFileHandle h = CreateFileW(Long(path), 0xE0000, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero)) {
            if (h.IsInvalid) return 1;
            FileInfo fi;
            if (!GetFileInformationByHandle(h, out fi)) return 1;
            if ((fi.Attributes & 0x400) != 0 || (fi.Attributes & 0x10) == 0) return 2;
            return SetKernelObjectSecurity(h, 5, sd) ? 0 : 3;                         // OWNER | DACL
        }
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint GetFinalPathNameByHandleW(SafeFileHandle h, StringBuilder buf, uint size, uint flags);
    // The path as Windows resolves it (junctions in the path, subst drives), or null when it cannot be opened.
    public static string Final(string path) {
        using (SafeFileHandle h = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero)) {
            if (h.IsInvalid) return null;
            StringBuilder sb = new StringBuilder(32768);
            uint n = GetFinalPathNameByHandleW(h, sb, (uint)sb.Capacity, 0);
            if (n == 0 || n >= sb.Capacity) return null;
            string s = sb.ToString();
            if (s.StartsWith(@"\\?\UNC\")) return null;
            if (s.StartsWith(@"\\?\")) s = s.Substring(4);
            return s.TrimEnd('\\');
        }
    }
}
'@

function Get-PlainPath([string]$Path, [string]$What) {
    if ($Path -match '[*?%!]') { Stop-Refused "$What contains * ? % or ! ($Path)." }
    if ($Path -match '^(\\\\|//)') { Stop-Refused "$What must be a local path, not UNC or \\?\ ($Path)." }
    try { $p = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path) }
    catch { Stop-Refused "$What is not a file system path ($Path)." }
    if ($p -notmatch '^[A-Za-z]:\\') { Stop-Refused "$What is not a file system path ($Path)." }
    try { $full = [System.IO.Path]::GetFullPath($p).TrimEnd('\') }
    catch { Stop-Refused "$What is not a plain path ($Path)." }
    # again on the full path: a relative target inherits the current folder, which may hold % or !
    if ($full -match '[*?%!]') { Stop-Refused "$What, as a full path, contains * ? % or ! ($full)." }
    return $full
}

function Test-IsLink([string]$Path) {
    # attributes that cannot be read count as a link: the caller refuses
    try { return [bool]([System.IO.File]::GetAttributes($Path) -band [System.IO.FileAttributes]::ReparsePoint) }
    catch { return $true }
}

function Test-Overlap([string]$a, [string]$b) {
    if (-not $a -or -not $b) { return $false }
    return ($a -ieq $b) -or $a.StartsWith($b + '\', [StringComparison]::OrdinalIgnoreCase) -or $b.StartsWith($a + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-FreeGB([string]$Path) {
    return [math]::Round((New-Object System.IO.DriveInfo ([System.IO.Path]::GetPathRoot($Path))).AvailableFreeSpace / 1GB, 1)
}

function Invoke-Quiet([string]$Exe, [string]$Arguments, [int]$TimeoutSeconds) {
    # Start-Process: no stderr reaches PowerShell (with ErrorActionPreference Stop, one "Access is denied." line
    # from rd would otherwise end the script), and no cmd /c string around the path.
    $p = Start-Process -FilePath $Exe -ArgumentList $Arguments -WindowStyle Hidden -PassThru
    if (-not $p.WaitForExit($TimeoutSeconds * 1000)) { try { $p.Kill() } catch { } ; return $false }
    return $true
}

function Remove-Tree([string]$Path) {
    # rd removes junctions and symlinks inside the tree as links, it does not delete what they point to.
    # cmd sees the path only inside quotes; % and ! were refused above, so nothing in it is expanded.
    $cmd = Join-Path ([Environment]::GetFolderPath('System')) 'cmd.exe'
    [void](Invoke-Quiet $cmd "/d /c rd /s /q `"$Path`"" 3600)
}

function Grant-Remaining([string]$Root, [datetime]$Deadline) {
    # Folder by folder, never following a link: a link is removed as a link (its target is not touched),
    # a folder gets owner Administrators and full control for Administrators on that folder only.
    # Attributes come from the parent's listing, so a link is recognised without opening (and following) it.
    # Returns $false when the time limit stopped the walk.
    foreach ($priv in 'SeTakeOwnershipPrivilege', 'SeRestorePrivilege', 'SeBackupPrivilege') {
        if (-not [WinOldPath]::EnablePrivilege($priv)) { Write-Host "Could not enable $priv." -ForegroundColor Yellow }
    }
    # owner Administrators, protected DACL with one rule: Administrators full control, inherited by nothing
    $sd = New-Object System.Security.AccessControl.RawSecurityDescriptor 'O:BAD:P(A;;FA;;;BA)'
    $bytes = New-Object byte[] $sd.BinaryLength; $sd.GetBinaryForm($bytes, 0)
    $link = [System.IO.FileAttributes]::ReparsePoint
    $stack = New-Object System.Collections.Stack
    $stack.Push((New-Object System.IO.DirectoryInfo $Root))
    $folders = 0; $links = 0; $failed = 0; $readOnly = 0
    while ($stack.Count -gt 0) {
        if ((Get-Date) -ge $Deadline) {
            Write-Host "Walked $folders folder(s), removed $links link(s) as links, then hit the time limit." -ForegroundColor Yellow
            return $false
        }
        $dir = $stack.Pop()
        $r = [WinOldPath]::TakeFolder($dir.FullName, $bytes)
        if ($r -eq 2) { continue }   # became a link or a file since it was listed: leave it to rd
        if ($r -ne 0) { $failed++ }
        $folders++
        try { $entries = $dir.GetFileSystemInfos() } catch { continue }
        foreach ($e in $entries) {
            if ($e.Attributes -band $link) {
                # Directory.Delete(path, false) and File.Delete remove the link itself, never its target
                try {
                    if ($e -is [System.IO.DirectoryInfo]) { [System.IO.Directory]::Delete($e.FullName, $false) } else { [System.IO.File]::Delete($e.FullName) }
                    $links++
                } catch { Write-Host "Could not remove the link $($e.FullName)" -ForegroundColor Yellow }
            } elseif ($e -is [System.IO.DirectoryInfo]) {
                $stack.Push($e)
            } elseif ($e.Attributes -band [System.IO.FileAttributes]::ReadOnly) {
                # rd needs the attribute cleared, and that needs rights on the file itself, not on the folder
                if ([WinOldPath]::ClearReadOnly($e.FullName) -eq 0) { $readOnly++ }
            }
        }
    }
    Write-Host "Walked $folders folder(s), removed $links link(s) as links, cleared read-only on $readOnly file(s)$(if ($failed) { ", $failed folder(s) could not be changed" })."
    return $true
}

$transcript = $false
if (-not $WhatIfPreference) {
    try { Start-Transcript -Path $LogPath -Append | Out-Null; $transcript = $true } catch { }
}
try {
    Write-Host "== Checks ==" -ForegroundColor Cyan
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        Stop-Refused "This is 32-bit PowerShell, which sees a redirected System32. Use the 64-bit one."
    }
    $real = [Environment]::GetFolderPath('Windows')   # from Windows itself, not from an environment variable
    if (-not $real -or -not $RunningWindows) { Stop-Refused "Cannot tell where the running Windows is." }
    $real = Get-PlainPath $real 'The Windows folder'
    $running = Get-PlainPath $RunningWindows '-RunningWindows'
    $old = Get-PlainPath $Target 'The target'
    Write-Host "Running Windows: $running (never touched)"
    Write-Host "Target:          $old"

    if (-not (Test-Path -LiteralPath (Join-Path $running 'System32\ntoskrnl.exe'))) { Stop-Refused "The running Windows kernel is not in $running\System32." }
    if (Test-IsLink $running) { Stop-Refused "$running is a link, or its attributes cannot be read." }
    if ((Split-Path $old -Leaf) -ne 'Windows.old') { Stop-Refused "The target must be a folder named Windows.old." }
    if ($old -ieq $running) { Stop-Refused "The target is the running Windows." }
    if ($old.StartsWith($running + '\', [StringComparison]::OrdinalIgnoreCase)) { Stop-Refused "The target is inside the running Windows." }
    if ($running.StartsWith($old + '\', [StringComparison]::OrdinalIgnoreCase)) { Stop-Refused "The running Windows is inside the target." }
    if (Test-Overlap $old $real) { Stop-Refused "The target overlaps the Windows folder of this machine ($real)." }
    if (-not (Test-Path -LiteralPath $old)) {
        Write-Host "$old does not exist, nothing to remove." -ForegroundColor Green
        exit 0
    }
    if (Test-IsLink $old) { Stop-Refused "$old is a link (or its attributes cannot be read), not the folder itself." }
    # The same comparisons on the paths Windows resolves (a junction higher up in the path, a subst drive)
    $oldFinal = [WinOldPath]::Final($old)
    $runFinal = [WinOldPath]::Final($running)
    $realFinal = [WinOldPath]::Final($real)
    if (-not $oldFinal -or -not $runFinal -or -not $realFinal) { Stop-Refused "Cannot resolve the real path of the target or of the Windows folder." }
    if ((Test-Overlap $oldFinal $runFinal) -or (Test-Overlap $oldFinal $realFinal)) {
        Stop-Refused "Resolved through links or a subst drive, the target ($oldFinal) overlaps the running Windows."
    }
    foreach ($part in @('Windows', 'Windows\System32')) {
        $p = Join-Path $old $part
        if (-not (Test-Path -LiteralPath $p -PathType Container) -or (Test-IsLink $p)) {
            Stop-Refused "$old does not look like an old Windows install (no real $part folder inside)."
        }
    }
    if (-not $WhatIfPreference -and -not $Force) { Stop-Refused "Add -Force to delete (or -WhatIf to see what would happen)." }
    if (-not $WhatIfPreference -and -not (Test-IsAdmin)) { Stop-Refused "Run PowerShell as administrator (or use -WhatIf to see what would happen)." }
    $freeBefore = Get-FreeGB $old
    Write-Host "Free space before: $freeBefore GB"

    if (-not $SkipRestorePoint -and $PSCmdlet.ShouldProcess('the system', 'Create a restore point')) {
        Write-Host "== Restore point ==" -ForegroundColor Cyan
        $warn = $null
        try {
            Checkpoint-Computer -Description 'Before removing Windows.old' -RestorePointType MODIFY_SETTINGS -WarningVariable warn -WarningAction SilentlyContinue
            if ($warn) { Write-Host "Restore point NOT created: $($warn[0])" -ForegroundColor Yellow }
            else { Write-Host "Restore point created." -ForegroundColor Green }
        } catch {
            # e.g. System Protection is off for the drive, or Windows Server
            Write-Host "Restore point NOT created: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    if (-not $PSCmdlet.ShouldProcess($old, 'Delete the folder')) {
        if ($WhatIfPreference) {
            Write-Host "WhatIf: the target and path checks passed, nothing was changed. A real run also needs -Force and administrator rights." -ForegroundColor Green
        }
        exit 0
    }

    Write-Host "== Removing $old (can take a few minutes) ==" -ForegroundColor Cyan
    Remove-Tree $old
    $finished = $true
    if (Test-Path -LiteralPath $old) {
        Write-Host "Some of it is protected. Taking ownership folder by folder (at most $StepTimeoutMinutes min)..."
        $finished = Grant-Remaining $old ((Get-Date).AddMinutes($StepTimeoutMinutes))
        Remove-Tree $old
    }

    if (-not (Test-Path -LiteralPath (Join-Path $running 'System32\ntoskrnl.exe'))) {
        Write-Host "WARNING: the running Windows kernel is not where it was!" -ForegroundColor Red
        exit 3
    }
    Write-Host "Check: the running Windows is intact." -ForegroundColor Green
    Write-Host "Free space after: $(Get-FreeGB $old) GB (was $freeBefore GB)"
    if (Test-Path -LiteralPath $old) {
        if (-not $finished) {
            Write-Host "Part of $old is still there: the walk hit the $StepTimeoutMinutes-minute limit. Run the script again, it goes on with what is left." -ForegroundColor Yellow
            exit 5
        }
        Write-Host "Part of $old is still there (locked files). Restart and run the script again." -ForegroundColor Yellow
        exit 4
    }
    Write-Host "$old removed." -ForegroundColor Green
    exit 0
}
finally {
    if ($transcript) { Stop-Transcript | Out-Null }
}

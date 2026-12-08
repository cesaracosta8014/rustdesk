param(
    [Parameter(Mandatory)] [ValidateSet('old', 'new')] [string] $Build,
    [Parameter(Mandatory)] [ValidateSet('setup', 'cred', 'revoke', 'record')] [string] $Phase
)
# PR #17407 Android e2e, Windows host side. The host runs the PR build (035441a47) behind the public
# rendezvous server; the Android controller in job "ctl $Build" runs the build under test.
#   setup   install, Amyuni driver files, permanent password, read the ID
#   cred    encrypt "ID`npassword" to the controller's public key (artifact ctl-pub-$Build)
#   revoke  wait for the controller's first "+" (a monitor is plugged in), wait, then the CM
#           turns keyboard/mouse off while the controller has the Virtual display dialog open again
#   record  sample the monitor count until the controller job ends, then collect logs
$ErrorActionPreference = 'Stop'
$out = "$env:RUNNER_TEMP\host-out"
$state = "$env:RUNNER_TEMP\host-state.json"
New-Item -ItemType Directory -Force $out, "$out\shots", "$out\logs" | Out-Null
function Step($n) { Write-Output "`n===== $n  $(Get-Date -Format o)" }
function Result($k, $v) { $line = "RESULT host-$Build $k = $v"; Write-Output $line; Add-Content "$out\results.txt" $line }
function Now { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Drawing, System.Windows.Forms
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class In {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int i);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    public static string Rect(IntPtr h) { RECT r; GetWindowRect(h, out r); return r.L + "," + r.T + "," + r.R + "," + r.B; }
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
    [DllImport("user32.dll")] public static extern bool ScreenToClient(IntPtr h, ref POINT p);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string cls, string title);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
    // A click delivered to the CM's own queue, as the person at the host would click it.
    public static string PostClick(IntPtr top, int sx, int sy) {
        IntPtr view = FindWindowEx(top, IntPtr.Zero, "FLUTTERVIEW", null);
        if (view == IntPtr.Zero) view = top;
        POINT p; p.X = sx; p.Y = sy; ScreenToClient(view, ref p);
        IntPtr l = (IntPtr)((p.Y << 16) | (p.X & 0xFFFF));
        PostMessage(view, 0x200, IntPtr.Zero, l); System.Threading.Thread.Sleep(80);
        PostMessage(view, 0x201, (IntPtr)1, l); System.Threading.Thread.Sleep(80);
        PostMessage(view, 0x202, IntPtr.Zero, l);
        return "view=" + view + " client=" + p.X + "," + p.Y;
    }
}
'@
[In]::SetProcessDPIAware() | Out-Null
# SM_CMONITORS: live, unlike Screen.AllScreens, which is cached without a message loop.
function Monitors { [In]::GetSystemMetrics(80) }

$script:shotN = (Get-ChildItem "$out\shots" -Filter *.png -ErrorAction SilentlyContinue | Measure-Object).Count
function Shot($name) {
    $script:shotN++
    try {
        $b = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.CopyFromScreen($b.Left, $b.Top, 0, 0, $bmp.Size)
        $bmp.Save(("$out\shots\{0:D2}-$name.png" -f $script:shotN), [System.Drawing.Imaging.ImageFormat]::Png)
        $g.Dispose(); $bmp.Dispose()
    } catch { Write-Output "screenshot $name failed: $_" }
}
$AE = [System.Windows.Automation.AutomationElement]
function Top-Windows { $AE::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition) }
function Cm-Pids { @(Get-CimInstance Win32_Process -Filter "Name='rustdesk.exe'" | Where-Object { $_.CommandLine -match '--cm' } | ForEach-Object { [int]$_.ProcessId }) }
function Find-Cm {
    $pids = Cm-Pids
    foreach ($w in (Top-Windows)) { try { if ($pids -contains $w.Current.ProcessId) { return $w } } catch {} }
    return $null
}
$sysRoot = 'C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk'
$exe = "$env:ProgramFiles\RustDesk\rustdesk.exe"
function Log-Count($pattern) {
    $n = 0
    foreach ($d in "$sysRoot\log", "$env:APPDATA\RustDesk\log", 'C:\Windows\System32\config\systemprofile\AppData\Roaming\RustDesk\log') {
        if (Test-Path $d) {
            $n += @(Get-ChildItem $d -Recurse -File -Force -ErrorAction SilentlyContinue |
                Select-String -Pattern $pattern -ErrorAction SilentlyContinue).Count
        }
    }
    return $n
}
function Invoke-Rd($argList) {
    $o = "$env:RUNNER_TEMP\cli-out.txt"
    Start-Process -FilePath $exe -ArgumentList $argList -Wait -NoNewWindow -RedirectStandardOutput $o | Out-Null
    return (Get-Content $o -Raw -ErrorAction SilentlyContinue)
}

switch ($Phase) {
'setup' {
    Step "configure before install"
    $pw = 'Rd' + [guid]::NewGuid().ToString('N').Substring(0, 16)
    Write-Output "::add-mask::$pw"
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $opts = @"
[options]
verification-method = 'use-permanent-password'
approve-mode = 'password'
custom-rendezvous-server = '$($env:RD_SERVER):31116'
relay-server = '$($env:RD_SERVER):31117'
key = '$($env:RD_KEY)'
"@
    foreach ($cfg in "$sysRoot\config", "$env:APPDATA\RustDesk\config") {
        New-Item -ItemType Directory -Force $cfg | Out-Null
        [IO.File]::WriteAllText("$cfg\RustDesk.toml", "password = '$pw'`n", $utf8)
        [IO.File]::WriteAllText("$cfg\RustDesk2.toml", $opts, $utf8)
    }
    Step "install"
    $p = Start-Process -FilePath (Resolve-Path build\rustdesk.exe) -ArgumentList '--silent-install' -PassThru
    if (-not $p.WaitForExit(240000)) { Write-Output 'silent install still running after 240 s' }
    # The release workflow ships the Amyuni driver next to rustdesk.exe; the e2e build lacks it.
    Invoke-WebRequest -Uri https://github.com/rustdesk-org/rdev/releases/download/usbmmidd_v2/usbmmidd_v2.zip -OutFile usbmmidd_v2.zip
    if ((Get-FileHash usbmmidd_v2.zip -Algorithm SHA256).Hash -ne '629b51e9944762bae73948171c65d09a79595cf4c771a82ebc003fbba5b24f51') { throw 'usbmmidd_v2.zip: SHA-256 mismatch' }
    Expand-Archive usbmmidd_v2.zip -DestinationPath drv
    Remove-Item -Path drv\usbmmidd_v2\Win32 -Recurse
    Remove-Item -Path drv\usbmmidd_v2\deviceinstaller64.exe, drv\usbmmidd_v2\deviceinstaller.exe, drv\usbmmidd_v2\usbmmidd.bat
    Copy-Item drv\usbmmidd_v2 "$env:ProgramFiles\RustDesk\usbmmidd_v2" -Recurse -Force
    Get-ChildItem "$env:ProgramFiles\RustDesk\usbmmidd_v2" | ForEach-Object { $_.Name }
    Get-Service RustDesk -ErrorAction SilentlyContinue | Format-List Name, Status | Out-String | Write-Output
    $id = ''
    $deadline = (Get-Date).AddSeconds(180)
    while ((Get-Date) -lt $deadline) {
        $id = "$(Invoke-Rd '--get-id')".Trim()
        if ($id -match '^\d{6,}$') { break }
        Start-Sleep 3
    }
    if ($id -notmatch '^\d{6,}$') {
        $m = Select-String -LiteralPath "$sysRoot\config\RustDesk.toml" -Pattern "^id = '(\d+)'" -ErrorAction SilentlyContinue
        if ($m) { $id = $m.Matches[0].Groups[1].Value }
    }
    Result 'id_found' ($id -match '^\d{6,}$')
    # Let the service register the ID with the rendezvous server.
    Start-Sleep 20
    Result 'monitors_start' (Monitors)
    @{ id = $id; pw = $pw } | ConvertTo-Json | Set-Content $state
    Shot 'installed'
}
'cred' {
    $s = Get-Content $state -Raw | ConvertFrom-Json
    Write-Output "::add-mask::$($s.pw)"
    $pem = Get-Content ctl-pub\pub.pem -Raw
    # Windows PowerShell 5.1 has no PEM import; pwsh (.NET 8) does.
    $env:E2E_PEM = $pem
    $env:E2E_PLAIN = "$($s.id)`n$($s.pw)"
    New-Item -ItemType Directory -Force cred | Out-Null
    pwsh -NoProfile -Command {
        $rsa = [System.Security.Cryptography.RSA]::Create()
        $rsa.ImportFromPem($env:E2E_PEM)
        $c = $rsa.Encrypt([Text.Encoding]::UTF8.GetBytes($env:E2E_PLAIN), [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA256)
        [IO.File]::WriteAllText("$PWD\cred\cred.b64", [Convert]::ToBase64String($c))
    }
    Remove-Item Env:E2E_PLAIN
    Result 'cred_written' (Test-Path cred\cred.b64)
}
'revoke' {
    $CmKeyboard = @(61, 355)   # CM keyboard/mouse permission button once the CM sits at (0, 150)
    $base = Monitors
    $fail0 = Log-Count 'Failed to plug in virtual display'
    Step "wait for the controller's connection"
    $cm = $null
    $deadline = (Get-Date).AddMinutes(25)
    while ($null -eq $cm -and (Get-Date) -lt $deadline) { Start-Sleep 3; $cm = Find-Cm }
    if ($null -eq $cm) { Result 'connected' $false; Shot 'no-connection'; exit 0 }
    Result 'connected' $true
    Start-Sleep 5
    $cmH = [IntPtr]$cm.Current.NativeWindowHandle
    [In]::ShowWindow($cmH, 4) | Out-Null
    [In]::SetWindowPos($cmH, [IntPtr](-1), 0, 150, 0, 0, 0x11) | Out-Null
    Start-Sleep 2
    Write-Output "cm rect: $([In]::Rect($cmH))"
    Shot 'connected'
    Step "wait for the controller's first + (a monitor appears or the plug-in fails)"
    $deadline = (Get-Date).AddMinutes(20)
    $seen = $null
    while ((Get-Date) -lt $deadline) {
        if ((Monitors) -gt $base) { $seen = 'monitor'; break }
        if ((Log-Count 'Failed to plug in virtual display') -gt $fail0) { $seen = 'plug-in-failed'; break }
        Start-Sleep 2
    }
    Result 'first_plus_seen' $seen
    Result 'monitors_after_first_plus' (Monitors)
    Shot 'after-first-plus'
    if ($null -eq $seen) { exit 0 }
    # The controller reopens the dialog in about 20 s; it records when it is open.
    Start-Sleep 60
    Step "CM turns keyboard/mouse off"
    $cm = Find-Cm
    $cmH = [IntPtr]$cm.Current.NativeWindowHandle
    [In]::SetWindowPos($cmH, [IntPtr](-1), 0, 150, 0, 0, 0x11) | Out-Null
    Start-Sleep 1
    Result 'revoke' ([In]::PostClick($cmH, $CmKeyboard[0], $CmKeyboard[1]))
    Result 'revoke_time' (Now)
    Start-Sleep 3
    Shot 'after-revoke'
    New-Item -ItemType Directory -Force revoked | Out-Null
    Set-Content revoked\revoked.txt (Now)
}
'record' {
    Step "sample until job 'ctl $Build' ends"
    $ErrorActionPreference = 'Continue'
    $deadline = (Get-Date).AddMinutes(30)
    $lines = @()
    $last = ''
    while ((Get-Date) -lt $deadline) {
        $st = ''
        try {
            $jobs = (gh api "repos/$env:GITHUB_REPOSITORY/actions/runs/$env:GITHUB_RUN_ID/jobs?per_page=50" | Out-String | ConvertFrom-Json).jobs
            $st = ($jobs | Where-Object { $_.name -eq "ctl $Build" }).status
        } catch { Write-Output "jobs api: $_" }
        $m = Monitors
        $c = @(Cm-Pids).Count
        $now = "monitors=$m cm=$c"
        if ($now -ne $last) { $lines += "$(Get-Date -Format o) $now"; $last = $now; Write-Output "$(Get-Date -Format o) $now" }
        if ($st -eq 'completed') { break }
        Start-Sleep 3
    }
    $lines | Set-Content "$out\timeline.txt"
    Result 'monitors_end' (Monitors)
    Shot 'end'
    Step "collect"
    foreach ($pair in @(@("$sysRoot\log", 'service-log'), @("$env:APPDATA\RustDesk\log", 'user-log'), @('C:\Windows\System32\config\systemprofile\AppData\Roaming\RustDesk\log', 'system-log'))) {
        if (Test-Path -LiteralPath $pair[0]) { Copy-Item -LiteralPath $pair[0] -Destination "$out\logs\$($pair[1])" -Recurse -Force }
    }
    Get-ChildItem -LiteralPath "$out\logs" -Recurse -File -Force | ForEach-Object {
        Select-String -LiteralPath $_.FullName -Pattern 'virtual display|toggle_virtual|ToggleVirtualDisplay|plug|monitor|permission|Connection opened|closed' -ErrorAction SilentlyContinue |
            Select-Object -First 80 | ForEach-Object { "$($_.Filename):$($_.LineNumber): $($_.Line)" }
    }
    Get-Content "$out\results.txt"
}
}

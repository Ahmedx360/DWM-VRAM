# DWM-VRAM Lab
# Windows 10/11 PowerShell 5.1+; no elevation, services, startup hooks, network, or telemetry.
# The only persistent file is a backup of the current user's settings so Restore can undo the test.

$ErrorActionPreference = 'Stop'

if (-not $IsWindows -and $PSVersionTable.PSVersion.Major -ge 6) {
    throw 'DWM-VRAM Lab must run on Windows.'
}
if ($PSVersionTable.PSVersion.Major -lt 5) {
    throw 'Windows PowerShell 5.1 or PowerShell 7+ is required.'
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

if (-not ('DwmVram.Native' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace DwmVram {
    [StructLayout(LayoutKind.Sequential)]
    public struct AnimationInfo {
        public uint cbSize;
        public int iMinAnimate;
    }

    public static class Native {
        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool SystemParametersInfo(uint action, uint uiParam, IntPtr pvParam, uint flags);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool SystemParametersInfo(uint action, uint uiParam, ref AnimationInfo info, uint flags);

        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr SendMessageTimeout(
            IntPtr hWnd, uint msg, IntPtr wParam, string lParam,
            uint fuFlags, uint uTimeout, out IntPtr result);

        private const uint SPIF_UPDATEINIFILE = 0x01;
        private const uint SPIF_SENDCHANGE = 0x02;

        public static bool GetBool(uint action) {
            IntPtr p = Marshal.AllocHGlobal(sizeof(int));
            try {
                if (!SystemParametersInfo(action, 0, p, 0))
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "SystemParametersInfo GET failed.");
                return Marshal.ReadInt32(p) != 0;
            } finally {
                Marshal.FreeHGlobal(p);
            }
        }

        public static void SetBool(uint action, bool value) {
            IntPtr p = Marshal.AllocHGlobal(sizeof(int));
            try {
                Marshal.WriteInt32(p, value ? 1 : 0);
                if (!SystemParametersInfo(action, 0, p, SPIF_UPDATEINIFILE | SPIF_SENDCHANGE))
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "SystemParametersInfo SET failed.");
            } finally {
                Marshal.FreeHGlobal(p);
            }
        }

        public static bool GetMinimizeAnimation() {
            AnimationInfo info = new AnimationInfo();
            info.cbSize = (uint)Marshal.SizeOf(typeof(AnimationInfo));
            if (!SystemParametersInfo(0x0048, info.cbSize, ref info, 0))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not read animation settings.");
            return info.iMinAnimate != 0;
        }

        public static void SetMinimizeAnimation(bool value) {
            AnimationInfo info = new AnimationInfo();
            info.cbSize = (uint)Marshal.SizeOf(typeof(AnimationInfo));
            info.iMinAnimate = value ? 1 : 0;
            if (!SystemParametersInfo(0x0049, info.cbSize, ref info, SPIF_UPDATEINIFILE | SPIF_SENDCHANGE))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not change minimize animation.");
        }

        public static void BroadcastThemeChange() {
            IntPtr result;
            SendMessageTimeout(new IntPtr(0xffff), 0x001A, IntPtr.Zero,
                "ImmersiveColorSet", 0x0002, 1000, out result);
        }
    }
}
'@ -ErrorAction Stop | Out-Null
}

$script:BackupDirectory = Join-Path $env:LOCALAPPDATA 'DWM-VRAM'
$script:BackupPath = Join-Path $script:BackupDirectory 'settings-backup.json'
$script:Baseline = $null
$script:After = $null
$script:Capture = $null
$script:LastMetrics = $null

function Get-CurrentSettings {
    $regPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
    $keyExisted = Test-Path -LiteralPath $regPath
    $valueExists = $false
    $transparencyValue = $null

    if ($keyExisted) {
        try {
            $item = Get-ItemProperty -LiteralPath $regPath -ErrorAction Stop
            $property = $item.PSObject.Properties['EnableTransparency']
            if ($null -ne $property) {
                $valueExists = $true
                $transparencyValue = [int]$property.Value
            }
        } catch { }
    }

    [pscustomobject]@{
        version = 1
        capturedUtc = [DateTime]::UtcNow.ToString('o')
        transparencyKeyExisted = [bool]$keyExisted
        transparencyValueExists = [bool]$valueExists
        transparencyValue = $transparencyValue
        clientAreaAnimation = [bool]([DwmVram.Native]::GetBool(0x1042))
        menuAnimation = [bool]([DwmVram.Native]::GetBool(0x1002))
        minimizeAnimation = [bool]([DwmVram.Native]::GetMinimizeAnimation())
    }
}

$script:GpuJob = $null
$script:GpuSampler = {
    $ErrorActionPreference = 'Stop'
    $paths = @(
        '\GPU Adapter Memory(*)\Dedicated Usage',
        '\GPU Process Memory(*)\Dedicated Usage'
    )
    $samples = @(Get-Counter -Counter $paths -MaxSamples 1 -ErrorAction Stop | ForEach-Object { $_.CounterSamples })
    $adapterRows = @($samples | Where-Object { $_.Path -match '\\GPU Adapter Memory\(' })
    $processRows = @($samples | Where-Object { $_.Path -match '\\GPU Process Memory\(' })
    if ($adapterRows.Count -eq 0 -or $processRows.Count -eq 0) {
        throw 'Windows GPU performance counters returned no adapter/process samples.'
    }

    $dwmIds = @(Get-Process -Name 'dwm' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
    if ($dwmIds.Count -eq 0) { throw 'No dwm.exe process was found in this session.' }

    $dwmIdSet = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($id in $dwmIds) { [void]$dwmIdSet.Add([int]$id) }

    $dwmBytes = 0.0
    $matchedDwmRows = 0
    foreach ($row in $processRows) {
        if ($row.InstanceName -match 'pid_(\d+)') {
            $pidValue = [int]$Matches[1]
            if ($dwmIdSet.Contains($pidValue)) {
                $dwmBytes += [double]$row.CookedValue
                $matchedDwmRows++
            }
        }
    }
    if ($matchedDwmRows -eq 0) {
        throw 'GPU process counters were available, but no dwm.exe PID could be matched.'
    }

    $adapterBytes = 0.0
    foreach ($row in $adapterRows) { $adapterBytes += [double]$row.CookedValue }

    [pscustomobject]@{
        DwmMiB = [Math]::Round($dwmBytes / 1MB, 1)
        AdapterMiB = [Math]::Round($adapterBytes / 1MB, 1)
        DwmProcessCount = $dwmIdSet.Count
        Timestamp = (Get-Date).ToString('HH:mm:ss')
    }
}

function Format-MiB($value) {
    if ($null -eq $value) { return 'Unavailable' }
    return ('{0:N1} MiB' -f [double]$value)
}

function Set-Status([string]$message) {
    $script:StatusLabel.Text = $message
}

function Start-Capture([string]$target) {
    if ($null -ne $script:Capture) {
        Set-Status 'A measurement is already running.'
        return
    }
    $script:Capture = [pscustomobject]@{
        Target = $target
        Valid = 0
        Failed = 0
        DwmSum = 0.0
        AdapterSum = 0.0
    }
    $script:BaselineButton.Enabled = $false
    $script:AfterButton.Enabled = $false
    Set-Status "Measuring $target for 15 seconds. Keep the desktop idle..."
}

function Finish-Capture {
    $capture = $script:Capture
    $script:Capture = $null
    $script:BaselineButton.Enabled = $true
    $script:AfterButton.Enabled = ($null -ne $script:Baseline)

    if ($null -eq $capture -or $capture.Valid -lt 5) {
        Set-Status 'Measurement failed: too few valid GPU-counter samples. Check that Windows GPU counters are available.'
        return
    }

    $result = [pscustomobject]@{
        DwmMiB = [Math]::Round($capture.DwmSum / $capture.Valid, 1)
        AdapterMiB = [Math]::Round($capture.AdapterSum / $capture.Valid, 1)
        Samples = $capture.Valid
        Timestamp = Get-Date
    }

    if ($capture.Target -eq 'baseline') {
        $script:Baseline = $result
        $script:BaselineLabel.Text = "Baseline: DWM $($result.DwmMiB) MiB  |  All adapters $($result.AdapterMiB) MiB"
        $script:AfterLabel.Text = 'After: not captured'
        $script:DeltaLabel.Text = 'Change: —'
        $script:AfterButton.Enabled = $true
        Set-Status "Baseline captured using $($result.Samples) samples. Apply the test profile, let the desktop settle, then capture After."
    } else {
        $script:After = $result
        $script:AfterLabel.Text = "After: DWM $($result.DwmMiB) MiB  |  All adapters $($result.AdapterMiB) MiB"
        $dwmDelta = [Math]::Round($result.DwmMiB - $script:Baseline.DwmMiB, 1)
        $adapterDelta = [Math]::Round($result.AdapterMiB - $script:Baseline.AdapterMiB, 1)
        $script:DeltaLabel.Text = ('Change vs baseline: DWM {0:+0.0;-0.0;0.0} MiB  |  All adapters {1:+0.0;-0.0;0.0} MiB' -f $dwmDelta, $adapterDelta)
        Set-Status 'A/B measurement complete. A negative number means measured usage decreased; repeat the test to check consistency.'
    }
}

function Restore-OriginalSettings {
    if (-not (Test-Path -LiteralPath $script:BackupPath)) {
        Set-Status 'No saved backup exists; there is nothing to restore.'
        return
    }

    $saved = Get-Content -LiteralPath $script:BackupPath -Raw | ConvertFrom-Json
    if ($saved.version -ne 1) {
        throw 'The saved settings backup has an unsupported version. It was not changed.'
    }

    $regPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
    if ($saved.transparencyValueExists) {
        if (-not (Test-Path -LiteralPath $regPath)) {
            New-Item -Path $regPath -Force | Out-Null
        }
        New-ItemProperty -LiteralPath $regPath -Name 'EnableTransparency' -PropertyType DWord -Value ([int]$saved.transparencyValue) -Force | Out-Null
    } else {
        Remove-ItemProperty -LiteralPath $regPath -Name 'EnableTransparency' -ErrorAction SilentlyContinue
        if (-not $saved.transparencyKeyExisted -and (Test-Path -LiteralPath $regPath)) {
            $remaining = (Get-Item -LiteralPath $regPath).Property
            if ($remaining.Count -eq 0) {
                Remove-Item -LiteralPath $regPath -Force -ErrorAction SilentlyContinue
            }
        }
    }

    [DwmVram.Native]::SetBool(0x1043, [bool]$saved.clientAreaAnimation)
    [DwmVram.Native]::SetBool(0x1003, [bool]$saved.menuAnimation)
    [DwmVram.Native]::SetMinimizeAnimation([bool]$saved.minimizeAnimation)
    [DwmVram.Native]::BroadcastThemeChange()

    Remove-Item -LiteralPath $script:BackupPath -Force
    $script:ApplyButton.Enabled = $true
    $script:RestoreButton.Enabled = $false
    Set-Status 'Original user settings restored. The local backup was deleted.'
}

# ----- UI -----
$form = New-Object System.Windows.Forms.Form
$form.Text = 'DWM-VRAM Lab'
$form.StartPosition = 'CenterScreen'
$form.Size = New-Object System.Drawing.Size(820, 610)
$form.MinimumSize = New-Object System.Drawing.Size(820, 610)
$form.MaximizeBox = $false
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$form.BackColor = [System.Drawing.Color]::FromArgb(245, 247, 250)

$title = New-Object System.Windows.Forms.Label
$title.Text = 'DWM-VRAM Lab'
$title.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 21)
$title.Location = New-Object System.Drawing.Point(24, 18)
$title.Size = New-Object System.Drawing.Size(740, 38)
$form.Controls.Add($title)

$subtitle = New-Object System.Windows.Forms.Label
$subtitle.Text = 'Reversible idle-VRAM experiments for Windows 10/11 — no DWM replacement, driver patch, service, or telemetry.'
$subtitle.Location = New-Object System.Drawing.Point(27, 60)
$subtitle.Size = New-Object System.Drawing.Size(750, 25)
$subtitle.ForeColor = [System.Drawing.Color]::FromArgb(75, 85, 99)
$form.Controls.Add($subtitle)

$dwmBox = New-Object System.Windows.Forms.GroupBox
$dwmBox.Text = 'DWM.EXE — dedicated GPU memory'
$dwmBox.Location = New-Object System.Drawing.Point(24, 98)
$dwmBox.Size = New-Object System.Drawing.Size(365, 105)
$form.Controls.Add($dwmBox)

$script:DwmValue = New-Object System.Windows.Forms.Label
$script:DwmValue.Text = 'Reading...'
$script:DwmValue.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 23)
$script:DwmValue.Location = New-Object System.Drawing.Point(16, 29)
$script:DwmValue.Size = New-Object System.Drawing.Size(330, 42)
$dwmBox.Controls.Add($script:DwmValue)

$script:DwmDetail = New-Object System.Windows.Forms.Label
$script:DwmDetail.Text = 'All dwm.exe processes, summed'
$script:DwmDetail.Location = New-Object System.Drawing.Point(18, 73)
$script:DwmDetail.Size = New-Object System.Drawing.Size(330, 20)
$script:DwmDetail.ForeColor = [System.Drawing.Color]::DimGray
$dwmBox.Controls.Add($script:DwmDetail)

$adapterBox = New-Object System.Windows.Forms.GroupBox
$adapterBox.Text = 'All GPU adapters — dedicated memory in use'
$adapterBox.Location = New-Object System.Drawing.Point(405, 98)
$adapterBox.Size = New-Object System.Drawing.Size(370, 105)
$form.Controls.Add($adapterBox)

$script:AdapterValue = New-Object System.Windows.Forms.Label
$script:AdapterValue.Text = 'Reading...'
$script:AdapterValue.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 23)
$script:AdapterValue.Location = New-Object System.Drawing.Point(16, 29)
$script:AdapterValue.Size = New-Object System.Drawing.Size(340, 42)
$adapterBox.Controls.Add($script:AdapterValue)

$script:AdapterDetail = New-Object System.Windows.Forms.Label
$script:AdapterDetail.Text = 'Sum of GPU Adapter Memory counters'
$script:AdapterDetail.Location = New-Object System.Drawing.Point(18, 73)
$script:AdapterDetail.Size = New-Object System.Drawing.Size(340, 20)
$script:AdapterDetail.ForeColor = [System.Drawing.Color]::DimGray
$adapterBox.Controls.Add($script:AdapterDetail)

$profileBox = New-Object System.Windows.Forms.GroupBox
$profileBox.Text = 'Reversible test profile'
$profileBox.Location = New-Object System.Drawing.Point(24, 218)
$profileBox.Size = New-Object System.Drawing.Size(751, 112)
$form.Controls.Add($profileBox)

$script:TransparencyCheck = New-Object System.Windows.Forms.CheckBox
$script:TransparencyCheck.Text = 'Disable Windows transparency effects'
$script:TransparencyCheck.Checked = $true
$script:TransparencyCheck.Location = New-Object System.Drawing.Point(18, 28)
$script:TransparencyCheck.Size = New-Object System.Drawing.Size(330, 24)
$profileBox.Controls.Add($script:TransparencyCheck)

$script:AnimationCheck = New-Object System.Windows.Forms.CheckBox
$script:AnimationCheck.Text = 'Disable client-area, menu, and minimize animations'
$script:AnimationCheck.Checked = $true
$script:AnimationCheck.Location = New-Object System.Drawing.Point(18, 59)
$script:AnimationCheck.Size = New-Object System.Drawing.Size(460, 24)
$profileBox.Controls.Add($script:AnimationCheck)

$script:ApplyButton = New-Object System.Windows.Forms.Button
$script:ApplyButton.Text = 'Apply test profile'
$script:ApplyButton.Location = New-Object System.Drawing.Point(515, 27)
$script:ApplyButton.Size = New-Object System.Drawing.Size(210, 32)
$profileBox.Controls.Add($script:ApplyButton)

$script:RestoreButton = New-Object System.Windows.Forms.Button
$script:RestoreButton.Text = 'Restore original settings'
$script:RestoreButton.Location = New-Object System.Drawing.Point(515, 66)
$script:RestoreButton.Size = New-Object System.Drawing.Size(210, 32)
$script:RestoreButton.Enabled = $false
$profileBox.Controls.Add($script:RestoreButton)

$measureBox = New-Object System.Windows.Forms.GroupBox
$measureBox.Text = '15-second A/B measurement (one sample per second)'
$measureBox.Location = New-Object System.Drawing.Point(24, 344)
$measureBox.Size = New-Object System.Drawing.Size(751, 143)
$form.Controls.Add($measureBox)

$script:BaselineButton = New-Object System.Windows.Forms.Button
$script:BaselineButton.Text = 'Capture baseline'
$script:BaselineButton.Location = New-Object System.Drawing.Point(18, 25)
$script:BaselineButton.Size = New-Object System.Drawing.Size(170, 32)
$measureBox.Controls.Add($script:BaselineButton)

$script:AfterButton = New-Object System.Windows.Forms.Button
$script:AfterButton.Text = 'Capture after'
$script:AfterButton.Location = New-Object System.Drawing.Point(200, 25)
$script:AfterButton.Size = New-Object System.Drawing.Size(170, 32)
$script:AfterButton.Enabled = $false
$measureBox.Controls.Add($script:AfterButton)

$script:BaselineLabel = New-Object System.Windows.Forms.Label
$script:BaselineLabel.Text = 'Baseline: not captured'
$script:BaselineLabel.Location = New-Object System.Drawing.Point(18, 68)
$script:BaselineLabel.Size = New-Object System.Drawing.Size(700, 20)
$measureBox.Controls.Add($script:BaselineLabel)

$script:AfterLabel = New-Object System.Windows.Forms.Label
$script:AfterLabel.Text = 'After: not captured'
$script:AfterLabel.Location = New-Object System.Drawing.Point(18, 91)
$script:AfterLabel.Size = New-Object System.Drawing.Size(700, 20)
$measureBox.Controls.Add($script:AfterLabel)

$script:DeltaLabel = New-Object System.Windows.Forms.Label
$script:DeltaLabel.Text = 'Change: —'
$script:DeltaLabel.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 9)
$script:DeltaLabel.Location = New-Object System.Drawing.Point(18, 114)
$script:DeltaLabel.Size = New-Object System.Drawing.Size(700, 20)
$measureBox.Controls.Add($script:DeltaLabel)

$displayButton = New-Object System.Windows.Forms.Button
$displayButton.Text = 'Open Windows Display Settings'
$displayButton.Location = New-Object System.Drawing.Point(24, 500)
$displayButton.Size = New-Object System.Drawing.Size(220, 30)
$form.Controls.Add($displayButton)

$script:StatusLabel = New-Object System.Windows.Forms.Label
$script:StatusLabel.Text = 'Ready. Capture a baseline before applying the test profile.'
$script:StatusLabel.Location = New-Object System.Drawing.Point(24, 540)
$script:StatusLabel.Size = New-Object System.Drawing.Size(750, 28)
$script:StatusLabel.ForeColor = [System.Drawing.Color]::FromArgb(31, 78, 121)
$form.Controls.Add($script:StatusLabel)

$script:ApplyButton.Add_Click({
    try {
        if (Test-Path -LiteralPath $script:BackupPath) {
            throw 'A test profile backup already exists. Restore the original settings before applying again.'
        }
        $saved = Get-CurrentSettings
        New-Item -ItemType Directory -Path $script:BackupDirectory -Force | Out-Null
        $saved | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $script:BackupPath -Encoding UTF8

        if ($script:TransparencyCheck.Checked) {
            $regPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
            if (-not (Test-Path -LiteralPath $regPath)) { New-Item -Path $regPath -Force | Out-Null }
            New-ItemProperty -LiteralPath $regPath -Name 'EnableTransparency' -PropertyType DWord -Value 0 -Force | Out-Null
        }
        if ($script:AnimationCheck.Checked) {
            [DwmVram.Native]::SetBool(0x1043, $false)
            [DwmVram.Native]::SetBool(0x1003, $false)
            [DwmVram.Native]::SetMinimizeAnimation($false)
        }
        [DwmVram.Native]::BroadcastThemeChange()

        $script:ApplyButton.Enabled = $false
        $script:RestoreButton.Enabled = $true
        Set-Status 'Test profile applied. Wait about 60 seconds for the desktop to settle, then capture After.'
    } catch {
        Set-Status ("Apply failed: " + $_.Exception.Message)
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'DWM-VRAM Lab', 'OK', 'Error') | Out-Null
    }
})

$script:RestoreButton.Add_Click({
    try {
        Restore-OriginalSettings
    } catch {
        Set-Status ("Restore failed: " + $_.Exception.Message)
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'DWM-VRAM Lab', 'OK', 'Error') | Out-Null
    }
})

$script:BaselineButton.Add_Click({ Start-Capture 'baseline' })
$script:AfterButton.Add_Click({
    if ($null -eq $script:Baseline) {
        Set-Status 'Capture a baseline first.'
    } else {
        Start-Capture 'after'
    }
})
$displayButton.Add_Click({ Start-Process 'ms-settings:display' })

# GPU counter sampling is isolated in a background PowerShell job.
# The WinForms timer only checks job state and updates controls; it never calls Get-Counter.
$script:SamplerFailure = $null
$script:NextSamplerStartUtc = [DateTime]::MinValue
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 200
$timer.Add_Tick({
    if ($null -eq $script:GpuJob) {
        if ([DateTime]::UtcNow -lt $script:NextSamplerStartUtc) { return }
        try {
            $script:GpuJob = Start-Job -ScriptBlock $script:GpuSampler
        } catch {
            $script:SamplerFailure = $_.Exception.Message
            $script:NextSamplerStartUtc = [DateTime]::UtcNow.AddSeconds(5)
            $script:DwmValue.Text = 'Unavailable'
            $script:AdapterValue.Text = 'Unavailable'
            Set-Status ("Could not start background GPU sampler: " + $script:SamplerFailure)
        }
        return
    }

    $state = $script:GpuJob.State
    if ($state -eq 'Completed') {
        try {
            $result = @(Receive-Job -Job $script:GpuJob -ErrorAction Stop | Select-Object -Last 1)
            if ($result.Count -eq 0) { throw 'GPU sampler completed without returning a measurement.' }
            $metrics = $result[0]

            $script:LastMetrics = $metrics
            $script:DwmValue.Text = Format-MiB $metrics.DwmMiB
            $script:AdapterValue.Text = Format-MiB $metrics.AdapterMiB
            $script:DwmDetail.Text = "$($metrics.DwmProcessCount) dwm.exe process(es); live Windows counter"
            $script:AdapterDetail.Text = "Updated $($metrics.Timestamp)"

            if ($null -ne $script:Capture) {
                $script:Capture.Valid++
                $script:Capture.DwmSum += [double]$metrics.DwmMiB
                $script:Capture.AdapterSum += [double]$metrics.AdapterMiB
                if ($script:Capture.Valid -ge 15) { Finish-Capture }
            }
            $script:SamplerFailure = $null
            $script:NextSamplerStartUtc = [DateTime]::UtcNow.AddSeconds(1)
        } catch {
            $script:SamplerFailure = $_.Exception.Message
            $script:NextSamplerStartUtc = [DateTime]::UtcNow.AddSeconds(5)
            if ($null -ne $script:Capture) {
                $script:Capture.Failed++
                if ($script:Capture.Failed -ge 5) { Finish-Capture }
            } else {
                Set-Status ("GPU counter read failed: " + $script:SamplerFailure)
            }
        } finally {
            Remove-Job -Job $script:GpuJob -Force -ErrorAction SilentlyContinue
            $script:GpuJob = $null
        }
    } elseif ($state -eq 'Failed' -or $state -eq 'Stopped') {
        $script:NextSamplerStartUtc = [DateTime]::UtcNow.AddSeconds(5)
        try {
            $reason = $script:GpuJob.ChildJobs[0].JobStateInfo.Reason
            if ($null -ne $reason) { $script:SamplerFailure = $reason.Message }
            if ([string]::IsNullOrWhiteSpace($script:SamplerFailure)) {
                $script:SamplerFailure = "GPU sampler job ended with state $state."
            }
            if ($null -ne $script:Capture) {
                $script:Capture.Failed++
                if ($script:Capture.Failed -ge 5) { Finish-Capture }
            } else {
                Set-Status ("GPU counter read failed: " + $script:SamplerFailure)
            }
        } finally {
            Remove-Job -Job $script:GpuJob -Force -ErrorAction SilentlyContinue
            $script:GpuJob = $null
        }
    }
})

if (Test-Path -LiteralPath $script:BackupPath) {
    $script:ApplyButton.Enabled = $false
    $script:RestoreButton.Enabled = $true
    Set-Status 'A previous test profile backup was found. Restore it when finished.'
}
$timer.Start()
[void]$form.ShowDialog()
$timer.Stop()
if ($null -ne $script:GpuJob) {
    Stop-Job -Job $script:GpuJob -ErrorAction SilentlyContinue
    Remove-Job -Job $script:GpuJob -Force -ErrorAction SilentlyContinue
}
$timer.Dispose()
$form.Dispose()

# DWM-VRAM Lab

A reversible Windows 10/11 experiment tool for measuring *idle dedicated GPU memory attributed to dwm.exe* and comparing it before/after a small user-session visual-effects profile.

This is deliberately **not** a replacement dwm.exe, injected DLL, driver patch, service, scheduled task, or kernel modification.

## Current capabilities

- GPU performance-counter sampling runs in a background PowerShell job, so the WinForms interface remains responsive while Windows collects a sample. Failed counter queries retry with a delay rather than spinning continuously.

- Live dwm.exe dedicated-memory reading.
- Live total dedicated-memory usage across GPU adapters.
- 15-second baseline and after captures (one sample per second).
- Optional test switches:
  - Disable Windows transparency effects for the current user.
  - Disable client-area animations, menu animations, and minimize animations for the current user.
- Restore button returns the exact settings captured before the test.
- Runs without Administrator privileges on supported Windows 10/11 systems.
- No network access, telemetry, auto-start, background service, tracking, or usage log.

The only persistent state is a small local backup at:

    %LOCALAPPDATA%\DWM-VRAM\settings-backup.json

It contains the original values needed by **Restore original settings**. The backup is deleted after a successful restore. It is not a usage log.

## Run

1. Download/clone this repository.
2. Double-click Launch-DWM-VRAM.cmd.
3. Leave the desktop idle and capture a baseline.
4. Apply the test profile.
5. Wait around 60 seconds for the desktop to settle.
6. Capture After and compare the DWM and adapter deltas.
7. Click **Restore original settings** when finished.

No administrator elevation is requested. The launcher uses Windows PowerShell in STA mode for the small WinForms interface.

## How memory is measured

The tool reads Windows WDDM performance counters:

- \GPU Process Memory(*)\Dedicated Usage — per-process dedicated GPU-memory accounting; samples whose instance names contain the PID of dwm.exe are summed.
- \GPU Adapter Memory(*)\Dedicated Usage — total dedicated usage reported for each adapter; adapter samples are summed.

These are Windows accounting counters, not a direct measurement of every physical allocation. Shared resources can be charged to more than one process, so the DWM figure must not be added to the adapter total. The adapter total is the system-level comparison value.

The counters are provided by Windows on supported Windows 10/11 installations. If they are unavailable on a localized or customized Windows installation, the app reports that rather than fabricating a value.

## Important limits

This first profile is an experiment, **not a promised VRAM optimization**. Transparency and animation switches can reduce visual-effects work, but they may have little or no impact on idle dedicated VRAM. DWM keeps off-screen window surfaces for desktop composition; their footprint is strongly influenced by display resolution, monitor count, refresh configuration, pixel format, and active window surfaces.

The app does not automatically alter display resolution, refresh rate, HDR, monitor layout, GPU drivers, or application settings. Those can have a larger effect on composition memory, but they change display behavior and should be evaluated as separate tests.

For meaningful A/B results:
- Keep the same applications and windows open in both captures.
- Keep resolution, refresh rate, HDR, and monitor arrangement unchanged.
- Wait the same amount of time after each change.
- Repeat the test; small changes may be counter noise.
- Treat a negative delta as a measured decrease, not proof of a lasting improvement.

## Safety and rollback

The profile modifies only current-user transparency and animation preferences. It does not terminate/restart DWM, disable Windows Event Tracing, alter Windows auditing, change system services, or replace protected system files.

If the app is closed while the profile is active, the local backup remains. Reopen the app and click **Restore original settings**.

## Sources

- [Microsoft: Desktop Window Manager overview](https://learn.microsoft.com/en-us/windows/win32/dwm/dwm-overview)
- [Microsoft: SystemParametersInfo](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-systemparametersinfow)
- [Microsoft: Client area animation parameter](https://learn.microsoft.com/en-us/windows/win32/winauto/client-area-animation)
- [DirectX Developer Blog: GPUs in Task Manager](https://devblogs.microsoft.com/directx/gpus-in-the-task-manager/)

## License

MIT

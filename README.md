# WinResearch

A single-window setup tool for turning a fresh Windows 10/11 VM into a usable research and malware-analysis box. You tick what you want, hit run, and it debloats Windows, applies the usual performance and privacy tweaks, gives you a plain on/off switch for Defender, and drops a full analysis toolkit into a Tools folder on the Desktop.

It is one PowerShell file. No installer, no dependencies, nothing to clone.

![WinResearch](docs/screenshot.png)

## Who this is for

Isolated lab VMs you own and can throw away. The point is to weaken and strip a Windows install so it gets out of your way while you work: Defender can be turned off, updates are stopped, telemetry is pulled out. Do not run it on a machine you actually use.

## Running it

Open PowerShell as Administrator and paste:

```powershell
irm https://raw.githubusercontent.com/z3r0s6/WinResearch/main/WinResearch.ps1 | iex
```

If you run it without admin it will prompt for elevation itself. A window opens, you pick what you want, and the log fills in as it works.

## What it does

The left side is system tweaks, on by default:

- Removes the usual bloat apps (Xbox, Bing, Skype, Maps, Your Phone, and so on)
- Strips telemetry: Cortana, Camera and Get Help nags, DiagTrack and friends, plus the scheduled tasks behind them
- Performance, privacy, power-plan and boot-menu tweaks
- Clears Quick Access and recent history, turns on file extensions and hidden items
- Removes OneDrive
- Cleans up upgrade leftovers and the component store
- Stops Windows Update so a lab box stays put
- Dark theme for apps and system
- Removes Copilot
- Hides the "Activate Windows" watermark

The right side is apps, off by default, each its own checkbox. Everything lands in `Desktop\Tools`:

7-Zip, Python 3 (on PATH), Notepad++, Sublime Text, HxD, Detect It Easy, Exeinfo PE, PE-bear, FLOSS, CFF Explorer, x64dbg, and the Sysinternals Suite (which gets its own pinned folder).

There is also a Defender panel with straightforward Off, On and Status buttons and a shortcut to Tamper Protection. Nothing is hidden from you here. Windows Security still shows the real state the whole time. Turn Tamper Protection off first, then reboot for the policy to fully take.

## How it behaves

It self-elevates to Administrator, downloading a copy of itself to the temp folder when you launch it straight from the web. The long installs run on a background thread so the window never locks up while something downloads.

It is safe to run more than once. "Re-check status" rescans the machine and unticks anything already done, and app status is read from the files on disk rather than a saved flag, so a download that failed never shows up as installed. Downloads retry with backoff, and HxD falls back to the Internet Archive when the vendor's server is having a bad day.

Everything you see in the window is also written to `C:\ProgramData\WinResearch\WinResearch.log`.

## Notes

- Windows PowerShell 5.1 with WinForms. One file, no packages.
- 7-Zip and Python are proper installers, so they go to Program Files and onto PATH. Everything else is portable under `Desktop\Tools`.
- CFF Explorer installs into `Desktop\Tools\Explorer Suite`.
- Activation is deliberately left out. An unactivated lab VM is fine to work on. If you want it activated, use your own product key with `slmgr /ipk` and `slmgr /ato`.

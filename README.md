# WinResearch

A single-window setup tool for turning a fresh Windows 10/11 VM into a usable research and malware-analysis box. You tick what you want, hit run, and it debloats Windows, applies the usual performance and privacy tweaks, gives you a plain on/off switch for Defender, and drops a full analysis toolkit into a Tools folder on the Desktop.

It is a single exe. No installer, no dependencies, nothing to clone.

![WinResearch](docs/screenshot.png)

## Who this is for

Isolated lab VMs you own and can throw away. The point is to weaken and strip a Windows install so it gets out of your way while you work: Defender can be turned off, updates are stopped, telemetry is pulled out. Do not run it on a machine you actually use.

## Running it

Download `WinResearch.exe` from the [Releases](https://github.com/z3r0s6/WinResearch/releases) page, copy it to the VM and double-click it. It asks for admin once (UAC) and opens the window. It runs on the .NET Framework that already ships with Windows 10 and 11, so there's nothing to install.

You choose what to do:

- **Full setup** - every tweak and every app in one go.
- **Custom** - tick only the tweaks you want and press *Run tweaks*, tick only the apps you want and press *Install apps*.

## What it does

The left side is system tweaks, on by default:

- Removes the usual bloat apps (Xbox, Bing, Skype, Maps, Your Phone, Sticky Notes, Snip & Sketch, LinkedIn and other promo apps) and clears every Start menu pin
- Strips telemetry: Cortana, Camera and Get Help nags, DiagTrack and friends, plus the scheduled tasks behind them
- Performance, privacy, power-plan and boot-menu tweaks
- Clears Quick Access and recent history, turns on file extensions and hidden items
- Removes OneDrive
- Cleans up upgrade leftovers and the component store
- Stops Windows Update so a lab box stays put
- Dark theme for apps and system
- Removes Copilot, Recall and the Windows AI components
- Hides the "Activate Windows" watermark

The right side is apps, off by default, each its own checkbox. Everything lands in `Desktop\Tools`:

7-Zip, Python 3.12 (from python.org, on PATH - never the Microsoft Store stub), Notepad++, Sublime Text, HxD, Detect It Easy, Exeinfo PE, PE-bear, FLOSS, CFF Explorer, x64dbg, Visual Studio Community (C++ / cl.exe), and the Sysinternals Suite (which gets its own pinned folder).

## Windows Defender

WinResearch does not need Defender off. Every tweak and app installs fine with it on, and nothing turns it off for you. The Defender panel is optional. Use it when you are going to open real malware samples, because Defender deletes them before you can look at them.

**Defender OFF needs Tamper Protection off first.** Windows blocks the change while Tamper Protection is on. The steps:

1. Click **Open Tamper Protection** and set Tamper Protection to **Off** in Windows Security.
2. Click **Defender OFF**. This turns off real-time, cloud, behaviour and script scanning together.
3. **Restart the VM.** The policy only fully takes effect after a reboot.
4. Click **Status** to check. It should say real-time protection is OFF.

**Defender ON** puts everything back. Nothing is hidden: Windows Security keeps showing the real state the whole time.

Before running live samples, take a VM snapshot and keep the VM's network on host-only or disconnected.

## How it behaves

It self-elevates to Administrator, downloading a copy of itself to the temp folder when you launch it straight from the web. The long installs run on a background thread so the window never locks up while something downloads.

It is safe to run more than once. "Re-check status" rescans the machine and unticks anything already done, and app status is read from the files on disk rather than a saved flag, so a download that failed never shows up as installed. Downloads retry with backoff, and HxD falls back to the Internet Archive when the vendor's server is having a bad day.

Everything you see in the window is also written to `C:\ProgramData\WinResearch\WinResearch.log`.

## Notes

- Windows 10 and Windows 11 (incl. 24H2-26H2), 64-bit.
- Source code is in `src/`: `WinResearch.cs` is the window (C# WinForms), `engine.ps1` does the actual tweaks and installs, and `app.manifest` asks for admin. The engine is embedded inside the exe; each run starts it in a hidden PowerShell process and streams its log into the window.
- Build it yourself with `build.cmd`. It uses the C# compiler that ships with Windows, so no SDK or Visual Studio is needed. The result is the same `WinResearch.exe` as on the Releases page.
- 7-Zip and Python are proper installers, so they go to Program Files and onto PATH. Everything else is portable under `Desktop\Tools`.
- CFF Explorer installs into `Desktop\Tools\Explorer Suite`.
- Activation is deliberately left out. An unactivated lab VM is fine to work on. If you want it activated, use your own product key with `slmgr /ipk` and `slmgr /ato`.

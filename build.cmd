@echo off
rem Builds WinResearch.exe with the C# compiler that ships with Windows (.NET Framework 4.x).
rem The engine (WinResearch.ps1) is embedded inside the exe - one file to copy to the VM.
setlocal
cd /d "%~dp0"
set CSC=%WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe
if not exist "%CSC%" set CSC=%WINDIR%\Microsoft.NET\Framework\v4.0.30319\csc.exe
"%CSC%" /nologo /target:winexe /platform:x64 /optimize+ /out:WinResearch.exe ^
  /win32manifest:src\app.manifest ^
  /resource:WinResearch.ps1,WinResearch.ps1 ^
  /r:System.Windows.Forms.dll /r:System.Drawing.dll ^
  src\WinResearch.cs
if errorlevel 1 (echo BUILD FAILED & exit /b 1)
echo Built %~dp0WinResearch.exe

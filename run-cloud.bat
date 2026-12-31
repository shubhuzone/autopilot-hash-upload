@echo off
REM ============================================================
REM  Windows Autopilot registration - launcher v2
REM
REM  From OOBE: Shift+F10, then run this file from USB, or:
REM    cd /d %TEMP%
REM    curl -fLo r.bat https://raw.githubusercontent.com/shubhuzone/autopilot-hash-upload/main/run-cloud.bat ^&^& r.bat
REM
REM  If the .ps1 is in the same folder as this file (USB stick),
REM  that copy is used. Otherwise the latest one is downloaded.
REM  Extra options are passed on, e.g.:  r.bat -TenantId contoso.com -GroupTag HR
REM ============================================================
setlocal

set "SOURCE=https://raw.githubusercontent.com/shubhuzone/autopilot-hash-upload/main"
set "NAME=Upload-AutopilotHash-Interactive.ps1"
set "WORK=%ProgramData%\AutopilotUpload"
set "SCRIPT=%~dp0%NAME%"

REM Stops PowerShell 7 module paths from leaking into Windows PowerShell.
set "PSModulePath="

if not exist "%WORK%" mkdir "%WORK%"

if not exist "%SCRIPT%" (
    set "SCRIPT=%WORK%\%NAME%"
    if exist "%WORK%\%NAME%" del /q "%WORK%\%NAME%"
    echo Downloading script...
    curl.exe -fsSL --retry 3 --connect-timeout 20 -o "%WORK%\%NAME%" "%SOURCE%/%NAME%"
)

REM Catches failed downloads and Wi-Fi login pages saved as a script.
findstr /b /c:"# AUTOPILOT-HASH-UPLOAD" "%SCRIPT%" >nul 2>&1
if errorlevel 1 (
    echo.
    echo Download failed. Check the internet connection and try again.
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" %*
set "RC=%errorlevel%"

if exist "%WORK%\modules" rd /s /q "%WORK%\modules" >nul 2>&1

echo.
if "%RC%"=="0" echo RESULT: OK - registered and profile assigned.
if "%RC%"=="1" echo RESULT: FAILED - read the red message above.
if "%RC%"=="2" echo RESULT: REGISTERED, BUT NO PROFILE YET - do not continue OOBE.
if "%RC%"=="3" echo RESULT: CSV SAVED - nothing was uploaded.
echo Log: %WORK%\upload.log
if not "%RC%"=="0" pause
exit /b %RC%

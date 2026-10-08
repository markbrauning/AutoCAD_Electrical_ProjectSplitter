@echo off
setlocal

set "SCRIPT_DIR=%~dp0"
set "PS_SCRIPT=%SCRIPT_DIR%Split-AcadElectricalProject.ps1"

if not exist "%PS_SCRIPT%" (
    echo Could not find:
    echo "%PS_SCRIPT%"
    echo.
    echo Make sure this .bat file is in the same folder as:
    echo Split-AcadElectricalProject.ps1
    echo.
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%PS_SCRIPT%"

echo.
echo Done.
pause
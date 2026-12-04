@echo off
REM ============================================================
REM PlanaClient one-click launcher
REM   installs dependencies/models and runs all services.
REM The launcher itself is a stdlib-only TUI (Python 3.10+).
REM If no usable Python is found, uv is downloaded automatically.
REM Dependencies come from the Tsinghua PyPI mirror by default.
REM ============================================================
setlocal
cd /d "%~dp0"
chcp 65001 >nul
title PlanaClient Launcher

set "PYCMD="
where py >nul 2>nul && set "PYCMD=py"
if not defined PYCMD where python >nul 2>nul && set "PYCMD=python"
if not defined PYCMD goto :try_uv
REM The Microsoft Store "python" alias exists but cannot run scripts.
%PYCMD% -c "import sys;sys.exit(0 if sys.version_info>=(3,10) else 1)" >nul 2>nul
if errorlevel 1 goto :try_uv
goto :run_python

:try_uv
set "UVEXE="
where uv >nul 2>nul && set "UVEXE=uv"
if not defined UVEXE if exist "%LOCALAPPDATA%\uv\uv.exe" set "UVEXE=%LOCALAPPDATA%\uv\uv.exe"
if not defined UVEXE if exist "%USERPROFILE%\.local\bin\uv.exe" set "UVEXE=%USERPROFILE%\.local\bin\uv.exe"
if not defined UVEXE goto :bootstrap_uv
goto :run_uv

:bootstrap_uv
echo [PlanaClient] Python/uv not found, downloading uv (about 15MB)...
powershell -NoProfile -ExecutionPolicy Bypass -Command "$ProgressPreference='SilentlyContinue'; try { Invoke-WebRequest -Uri 'https://github.com/astral-sh/uv/releases/latest/download/uv-x86_64-pc-windows-msvc.zip' -OutFile ($env:TEMP + '\uv-launcher.zip') -UseBasicParsing; Expand-Archive -Force ($env:TEMP + '\uv-launcher.zip') ($env:LOCALAPPDATA + '\uv') } catch { exit 1 }"
if exist "%LOCALAPPDATA%\uv\uv.exe" set "UVEXE=%LOCALAPPDATA%\uv\uv.exe"
if not defined UVEXE (
    echo [PlanaClient] Failed to prepare uv automatically.
    echo Please install Python 3.10+ or uv manually, then run start.bat again:
    echo     Python: https://www.python.org/downloads/
    echo     uv:     https://docs.astral.sh/uv/
    pause
    exit /b 1
)

:run_uv
set "UV_PYTHON_INSTALL_DIR=%CD%\PlanaServer\state\cache\uv-python"
"%UVEXE%" run --no-project --python 3.12 PlanaServer\run_launcher.py %*
if errorlevel 1 pause
exit /b %errorlevel%

:run_python
%PYCMD% PlanaServer\run_launcher.py %*
if errorlevel 1 pause
exit /b %errorlevel%

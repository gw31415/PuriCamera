@echo off
setlocal
cd /d "%~dp0"
if not exist ".venv\Scripts\python.exe" (
  py -3.13 -m venv .venv || goto failed
)
if not exist ".venv\installed-39" (
  ".venv\Scripts\python.exe" -m pip install --only-binary=:all: -r requirements.txt || goto failed
  type nul > ".venv\installed-39"
)
set "python=.venv\Scripts\python.exe"
:menu
echo.
echo PuriCamera  -  Windows
echo 1. Pair iPhone
echo 2. Stream - Auto ^(USB preferred^)
echo 3. Stream - USB only
echo 4. Stream - LAN only
echo 5. Remove Windows pairing
echo 6. Quit
choice /c 123456 /n /m "Select: "
if errorlevel 6 exit /b
if errorlevel 5 goto forget
if errorlevel 4 goto lan
if errorlevel 3 goto usb
if errorlevel 2 goto auto
"%python%" puricamera.py pair
goto menu
:forget
choice /m "Forget this iPhone on this PC"
if errorlevel 2 goto menu
"%python%" puricamera.py forget
goto menu
:auto
"%python%" puricamera.py run
goto menu
:usb
"%python%" puricamera.py run --route usb
goto menu
:lan
"%python%" puricamera.py run --route lan
goto menu
:failed
echo Install 64-bit Python 3.13 with the Python Launcher, then retry.
pause
exit /b 1

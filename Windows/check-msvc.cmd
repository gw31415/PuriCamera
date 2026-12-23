@echo off
setlocal
cd /d "%~dp0"
if "%~1"=="" (
  echo Usage: check-msvc.cmd path-to-x64-windows-static-include
  exit /b 2
)
if not exist "%~1\openssl\ssl.h" exit /b 2
if not exist "%~1\pugixml.hpp" exit /b 2
if not exist "%~1\nlohmann\json.hpp" exit /b 2
where cl >nul 2>&1 || exit /b 2
if /i not "%VSCMD_ARG_TGT_ARCH%"=="x64" exit /b 2
cl /nologo /Zs /std:c++20 /permissive- /EHsc /utf-8 /W4 /MT ^
  /DPSM_COMPAT_VERSION=0x05010000L /DNOMINMAX /DWIN32_LEAN_AND_MEAN /DUNICODE /D_UNICODE ^
  /D_WIN32_WINNT=0x0A00 /DNTDDI_VERSION=0x0A00000B /I"%~1" ^
  native\app.cpp native\source.cpp
exit /b %errorlevel%

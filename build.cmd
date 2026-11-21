@echo off
REM Build Houseguest for QNX 8.0 x86_64 with the QNX SDP 8.0 (qcc).
REM Run it from a shell where qnxsdp-env.bat was run, or set QNX_SDP to the SDP folder.
setlocal
if "%QNX_TARGET%"=="" if not "%QNX_SDP%"=="" call "%QNX_SDP%\qnxsdp-env.bat" >nul
@echo off
if "%QNX_TARGET%"=="" (
    echo build.cmd: the QNX SDP 8.0 environment is not set. Run qnxsdp-env.bat from your SDP folder first,
    echo or set QNX_SDP to that folder, for example: set QNX_SDP=%%USERPROFILE%%\qnx800
    exit /b 1
)
cd /d %~dp0
if not exist out mkdir out
set CFLAGS=-Vgcc_ntox86_64 -O2 -Wall -Wextra -Wno-unused-parameter -std=gnu11 -Isrc
qcc %CFLAGS% -o out\hgprobe src\hgprobe.c src\vmmdev.c src\guestprop.c src\shfl.c -lpci || exit /b 1
qcc %CFLAGS% -o out\houseguestd src\houseguestd.c src\vmmdev.c src\guestprop.c src\shfl.c -lpci -lsocket || exit /b 1
qcc %CFLAGS% -o out\hgtest tests\hgtest.c || exit /b 1
qcc %CFLAGS% -o out\hgrace tests\hgrace.c || exit /b 1
echo build ok

@echo off
REM Build Houseguest for QNX 8.0 x86_64 (needs the QNX SDP 8.0 environment)
setlocal
if "%QNX_TARGET%"=="" call C:\Users\you\qnx800\qnxsdp-env.bat >nul
@echo off
cd /d %~dp0
if not exist out mkdir out
set CFLAGS=-Vgcc_ntox86_64 -O2 -Wall -Wextra -Wno-unused-parameter -std=gnu11 -Isrc
qcc %CFLAGS% -o out\hgprobe src\hgprobe.c src\vmmdev.c src\guestprop.c src\shfl.c -lpci || exit /b 1
qcc %CFLAGS% -o out\houseguestd src\houseguestd.c src\vmmdev.c src\guestprop.c src\shfl.c -lpci -lsocket || exit /b 1
qcc %CFLAGS% -o out\hgtest tests\hgtest.c || exit /b 1
qcc %CFLAGS% -o out\hgrace tests\hgrace.c || exit /b 1
echo build ok

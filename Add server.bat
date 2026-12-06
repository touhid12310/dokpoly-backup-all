@echo off
setlocal
title Add a Dokploy server to the Google Drive backup
rem Adds one Dokploy server to the nightly Google Drive backup (run it again on a server to update it).
rem Double-click, type the server's IP. It asks for the server's root password only if this PC cannot
rem log in there yet, copies the Google Drive connection from the main server (never shown on screen),
rem installs dokploy-backup on the server and offers to start the first backup.

rem The server that already backs up to your Google Drive: its connection is copied to new servers.
set "MAIN=root@104.237.13.201"

echo.
echo   Add a Dokploy server to the nightly Google Drive backup
echo   =======================================================
echo.
set "HOST="
set /p "HOST=Server IP (or SSH name): "
if "%HOST%"=="" exit /b 0
set "PORT="
set /p "PORT=SSH port (press Enter for 22): "
set "PORTOPT="
if not "%PORT%"=="" set "PORTOPT=-p %PORT%"
set "TARGET=root@%HOST%"
echo %HOST%| find "@" >nul && set "TARGET=%HOST%"

set "SSH=ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15"
set "KEY=%USERPROFILE%\.ssh\id_ed25519"
if not exist "%KEY%.pub" (
  echo Making an SSH key for this PC ...
  ssh-keygen -t ed25519 -N "" -f "%KEY%" -q || goto failed
)

call :allow %MAIN% "" || goto failed
call :allow %TARGET% "%PORTOPT%" || goto failed

echo.
echo [1/3] Copying dokploy-backup to %HOST% ...
tar -cf - -C "%~dp0." install.sh dokploy-backup.sh README.md | %SSH% %PORTOPT% %TARGET% "rm -rf /tmp/dokploy-backup-src && mkdir -p /tmp/dokploy-backup-src && tar --no-same-owner -xf - -C /tmp/dokploy-backup-src" || goto failed

echo [2/3] Copying your Google Drive connection from the main server (it is not shown) ...
%SSH% %MAIN% "dokploy-backup connection-code 2>/dev/null" | %SSH% %PORTOPT% %TARGET% "umask 077; cat > /root/.dokploy-backup-code" || goto failed

echo [3/3] Installing on %HOST% ...
%SSH% -t %PORTOPT% %TARGET% "DOKPLOY_BACKUP_CODE_FILE=/root/.dokploy-backup-code bash /tmp/dokploy-backup-src/install.sh; s=$?; rm -rf /tmp/dokploy-backup-src; exit $s" || goto failed
echo.
echo All done for %HOST%.
pause
exit /b 0

:allow
rem Lets this PC log in to %1 with its key. Asks the server's root password once if it cannot yet.
%SSH% -o BatchMode=yes %~2 %1 exit >nul 2>&1 && exit /b 0
echo.
echo %1 does not know this PC yet. Type its root password once (nothing shows while you type):
type "%KEY%.pub" | %SSH% %~2 %1 "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
exit /b %errorlevel%

:failed
echo.
echo Something went wrong: see the messages above. Running this again is safe.
pause
exit /b 1

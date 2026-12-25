@echo off
setlocal enabledelayedexpansion

:: Determine the package root from the host-specific variables before falling
:: back to the script location. Codex also injects a writable PLUGIN_DATA.
if defined CLAUDE_PLUGIN_ROOT (
  set "PACKAGE_ROOT=%CLAUDE_PLUGIN_ROOT%"
) else if defined CURSOR_PLUGIN_ROOT (
  set "PACKAGE_ROOT=%CURSOR_PLUGIN_ROOT%"
) else if defined PLUGIN_ROOT (
  set "PACKAGE_ROOT=%PLUGIN_ROOT%"
) else (
  set "PACKAGE_ROOT=%~dp0.."
)

if defined PLUGIN_DATA (
  set "BINARY_ROOT=%PLUGIN_DATA%"
) else (
  set "BINARY_ROOT=%PACKAGE_ROOT%"
)

:: Architecture detection
set "ARCH=amd64"
if "%PROCESSOR_ARCHITECTURE%"=="ARM64" set "ARCH=arm64"

:: Environment defaults
if not defined LUMEN_BACKEND set "LUMEN_BACKEND=ollama"
if not defined LUMEN_EMBED_MODEL set "LUMEN_EMBED_MODEL=ordis/jina-embeddings-v2-base-code"

:: Prefer a local development build or bundled binary. Downloads go to the
:: host-provided writable data directory when one exists.
set "BINARY="
if exist "%PACKAGE_ROOT%\bin\lumen.exe" set "BINARY=%PACKAGE_ROOT%\bin\lumen.exe"
if not defined BINARY if exist "%PACKAGE_ROOT%\bin\lumen-windows-%ARCH%.exe" set "BINARY=%PACKAGE_ROOT%\bin\lumen-windows-%ARCH%.exe"

:: Releases ship Windows amd64 only. Prefer a native ARM64 build above,
:: then reuse or download the amd64 executable for Windows emulation.
if not defined BINARY if "%ARCH%"=="arm64" (
  set "ARCH=amd64"
  if exist "%PACKAGE_ROOT%\bin\lumen-windows-amd64.exe" set "BINARY=%PACKAGE_ROOT%\bin\lumen-windows-amd64.exe"
)

:: Resolve the release before consulting the persistent download cache.
if not defined BINARY (
  set "REPO=ory/lumen"

  :: The repository launcher reads release-please metadata. The isolated Codex
  :: package carries the same version in its native plugin manifest.
  set "RELEASE_MANIFEST=%PACKAGE_ROOT%\.release-please-manifest.json"
  set "PLUGIN_MANIFEST=%PACKAGE_ROOT%\.codex-plugin\plugin.json"
  if exist "!RELEASE_MANIFEST!" (
    set "MANIFEST=!RELEASE_MANIFEST!"
    set "VERSION_FIELD=\"[.]\""
  ) else if exist "!PLUGIN_MANIFEST!" (
    set "MANIFEST=!PLUGIN_MANIFEST!"
    set "VERSION_FIELD=\"version\""
  ) else (
    echo Error: no release or plugin manifest found in %PACKAGE_ROOT% >&2
    exit /b 1
  )
  for /f "tokens=*" %%i in ('findstr /r "!VERSION_FIELD!" "!MANIFEST!"') do (
    for /f "tokens=2 delims=:" %%j in ("%%i") do (
      set "VERSION=v%%~j"
      set "VERSION=!VERSION: =!"
      set "VERSION=!VERSION:,=!"
      set "VERSION=!VERSION:"=!"
    )
  )

  echo !VERSION!| findstr /r "^v[0-9][0-9A-Za-z.+-]*$" >nul 2>&1
  if errorlevel 1 (
    echo Error: could not read version from !MANIFEST! >&2
    exit /b 1
  )

  set "ASSET=lumen-!VERSION:~1!-windows-!ARCH!.exe"
  set "URL=https://github.com/!REPO!/releases/download/!VERSION!/!ASSET!"

  set "BINARY=%BINARY_ROOT%\bin\!ASSET!"
  if exist "!BINARY!" goto launch
  :: Remember the fallback only for this requested release and platform.
  set "FALLBACK_FILE=!BINARY!.fallback"
  if exist "!FALLBACK_FILE!" (
    set "CACHED_TAG="
    for /f "usebackq delims=" %%a in ("!FALLBACK_FILE!") do set "CACHED_TAG=%%a"
    echo !CACHED_TAG!| findstr /r "^v[0-9][0-9A-Za-z.+-]*$" >nul 2>&1
    if not errorlevel 1 (
      set "CACHED_BINARY=%BINARY_ROOT%\bin\lumen-!CACHED_TAG:~1!-windows-!ARCH!.exe"
      if exist "!CACHED_BINARY!" (
        :: Recheck the requested release at most once a day. Bound the
        :: attempt so the cached fallback can still run offline.
        for /f "usebackq delims=" %%a in (`powershell.exe -NoProfile -NonInteractive -Command "if ((Get-Item -LiteralPath $env:FALLBACK_FILE).LastWriteTimeUtc -gt [DateTime]::UtcNow.AddDays(-1)) { 'fresh' }"`) do if "%%a"=="fresh" (
          set "BINARY=!CACHED_BINARY!"
          goto launch
        )
        call :download "!URL!" "!BINARY!" 10 0
        if not errorlevel 1 goto launch
        call :remember_fallback "!CACHED_TAG!"
        set "BINARY=!CACHED_BINARY!"
        goto launch
      )
    )
  )

  echo Downloading lumen !VERSION! for windows/!ARCH!... >&2
  if not exist "%BINARY_ROOT%\bin" mkdir "%BINARY_ROOT%\bin"

  call :download "!URL!" "!BINARY!"
  if errorlevel 1 (
    :: Fallback: manifest version not released yet — resolve latest from GitHub API
    echo Version !VERSION! not found, resolving latest release... >&2

    set "AUTH_HEADER="
    if defined GITHUB_TOKEN set "AUTH_HEADER=-H "Authorization: token %GITHUB_TOKEN%""

    set "TMPJSON=%TEMP%\lumen-latest-!RANDOM!-!RANDOM!.json"
    call curl -sfL !AUTH_HEADER! --max-time 30 --retry 2 --retry-delay 2 ^
      "https://api.github.com/repos/!REPO!/releases/latest" -o "!TMPJSON!"

    set "LATEST_TAG="
    if exist "!TMPJSON!" (
      for /f "usebackq delims=" %%a in (`powershell.exe -NoProfile -NonInteractive -Command "$release = Get-Content -Raw -LiteralPath $env:TMPJSON | ConvertFrom-Json; $release.tag_name"`) do set "LATEST_TAG=%%a"
    )
    del "!TMPJSON!" 2>nul

    if "!LATEST_TAG!"=="" (
      echo Error: could not resolve latest release from GitHub API >&2
      goto release_error
    )
    echo !LATEST_TAG!| findstr /r "^v[0-9][0-9A-Za-z.+-]*$" >nul 2>&1
    if errorlevel 1 (
      echo Error: resolved tag "!LATEST_TAG!" does not look like a version >&2
      goto release_error
    )

    echo Falling back to !LATEST_TAG!... >&2
    set "VERSION=!LATEST_TAG!"
    set "ASSET=lumen-!VERSION:~1!-windows-!ARCH!.exe"
    set "URL=https://github.com/!REPO!/releases/download/!VERSION!/!ASSET!"

    set "BINARY=%BINARY_ROOT%\bin\!ASSET!"
    if not exist "!BINARY!" (
      call :download "!URL!" "!BINARY!"
      if errorlevel 1 (
        echo Error: fallback download also failed >&2
        goto release_error
      )
    )
    call :remember_fallback "!VERSION!"
  )
)

:launch
"%BINARY%" %*
exit /b %ERRORLEVEL%

:release_error
:: Exit outside the nested block so a direct cmd /c caller sees the failure.
exit /b 1

:download
set "DOWNLOAD_TMP=%~2.!RANDOM!.!RANDOM!.tmp"
set "DOWNLOAD_TIMEOUT=%~3"
set "DOWNLOAD_RETRIES=%~4"
if not defined DOWNLOAD_TIMEOUT set "DOWNLOAD_TIMEOUT=300"
if not defined DOWNLOAD_RETRIES set "DOWNLOAD_RETRIES=3"
call curl -sfL --max-time !DOWNLOAD_TIMEOUT! --retry !DOWNLOAD_RETRIES! --retry-delay 2 "%~1" -o "!DOWNLOAD_TMP!"
if errorlevel 1 goto download_failed
move /Y "!DOWNLOAD_TMP!" "%~2" >nul
if errorlevel 1 goto download_failed
echo Installed lumen to "%~2" >&2
exit /b 0

:download_failed
if exist "!DOWNLOAD_TMP!" del /q "!DOWNLOAD_TMP!"
exit /b 1

:remember_fallback
set "FALLBACK_TMP=!FALLBACK_FILE!.!RANDOM!.!RANDOM!.tmp"
(> "!FALLBACK_TMP!" echo %~1) 2>nul
if exist "!FALLBACK_TMP!" (
  move /Y "!FALLBACK_TMP!" "!FALLBACK_FILE!" >nul 2>&1
  if errorlevel 1 del /q "!FALLBACK_TMP!"
)
exit /b 0

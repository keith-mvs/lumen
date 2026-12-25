#!/usr/bin/env pwsh
# Offline run.cmd tests. A local curl.bat supplies release JSON and copies
# the mock MCP server. Each successful launch must answer initialize on stdio.

$ErrorActionPreference = 'Stop'

$PASS = 0
$FAIL = 0

function Pass($msg) { Write-Host "  PASS: $msg"; $script:PASS++ }
function Fail($msg) { Write-Host "  FAIL: $msg"; $script:FAIL++ }

function Test-Launch($name, $requests, $binary, $expectedError, [switch]$freshFallback) {
    [IO.File]::WriteAllText($curlLog, '')
    if ($freshFallback) {
        $before = [IO.File]::GetLastWriteTimeUtc($marker)
    }
    $proc = [System.Diagnostics.Process]::Start($psi)
    $output = [IO.MemoryStream]::new()
    try {
        # Read the entire frame without StreamReader stripping a leading BOM.
        $outTask = $proc.StandardOutput.BaseStream.CopyToAsync($output)
        $errTask = $proc.StandardError.ReadToEndAsync()
        # A fast exit can close the pipe before we write (see #125).
        try { $proc.StandardInput.WriteLine($initReq) } catch {}
        try { $proc.StandardInput.Close() } catch {}
        if (-not $proc.WaitForExit(60000)) {
            $proc.Kill()
            throw "$name timed out"
        }
        [void]$outTask.GetAwaiter().GetResult()
        $stdout = [Text.Encoding]::UTF8.GetString($output.ToArray())
        $stderr = $errTask.GetAwaiter().GetResult()
        $code = $proc.ExitCode
    } finally {
        $output.Dispose()
        $proc.Dispose()
    }

    $actual = [IO.File]::ReadAllLines($curlLog)
    if (($actual -join ',') -cne ($requests -join ',')) {
        Fail "$name - expected curl [$requests], got [$actual]"
    } elseif ($expectedError) {
        if ($code -ne 1 -or $stdout -or -not $stderr.Contains($expectedError) -or
            (Get-ChildItem -LiteralPath $binDir -Force)) {
            Fail "$name - expected rejection with an empty cache, got exit $code, stdout $stdout, stderr $stderr"
        } else {
            Pass $name
        }
    } elseif ($code -ne 0 -or -not (Test-Path -LiteralPath $binary) -or
              -not $stderr.Contains("mock executable: $binary") -or
              -not $stdout.Equals($expectedResponse, [StringComparison]::Ordinal)) {
        Fail "$name - expected $binary and MCP initialize, got exit $code, stdout $stdout, stderr $stderr"
    } elseif ($freshFallback -and [IO.File]::GetLastWriteTimeUtc($marker) -ne $before) {
        Fail "$name - cache hit changed the fallback marker timestamp"
    } else {
        Pass $name
    }
}

Write-Host "=== Windows launcher tests (run.cmd) ==="

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RepoRoot  = (Resolve-Path (Join-Path $ScriptDir '..')).Path

$TmpRoot     = (New-Item -ItemType Directory -Path (Join-Path $env:TEMP "lumen-stdio-$([guid]::NewGuid().ToString('N'))")).FullName
$PluginData  = (New-Item -ItemType Directory -Path (Join-Path $env:TEMP "lumen-data-$([guid]::NewGuid().ToString('N'))")).FullName
$FakeCurlDir = (New-Item -ItemType Directory -Path (Join-Path $env:TEMP "fakecurl-$([guid]::NewGuid().ToString('N'))")).FullName
$MockBinDir  = (New-Item -ItemType Directory -Path (Join-Path $env:TEMP "mockbin-$([guid]::NewGuid().ToString('N'))")).FullName

$origPath = $env:PATH
$buildOK  = $false

try {
    $binDir = Join-Path $PluginData 'bin'
    $requested = Join-Path $binDir 'lumen-0.0.1-windows-amd64.exe'
    $fallback = Join-Path $binDir 'lumen-0.0.0-windows-amd64.exe'
    $marker = "$requested.fallback"
    $download = 'https://github.com/ory/lumen/releases/download'
    $requestedUrl = "$download/v0.0.1/lumen-0.0.1-windows-amd64.exe"
    $fallbackUrl = "$download/v0.0.0/lumen-0.0.0-windows-amd64.exe"
    $latestUrl = 'https://api.github.com/repos/ory/lumen/releases/latest'
    $curlLog = Join-Path $FakeCurlDir 'requests.log'
    $release = Join-Path $FakeCurlDir 'release.json'

    # Build the mock MCP server — pure Go, no CGO.
    $mockBin = Join-Path $MockBinDir 'mock_lumen.exe'
    $env:CGO_ENABLED = '0'
    Push-Location $RepoRoot
    try {
        $buildOutput = & go build -o $mockBin ./scripts/testdata/mock_mcp_server 2>&1
        if ($LASTEXITCODE -eq 0) {
            $buildOK = $true
        } else {
            Fail "could not build mock MCP server (exit $LASTEXITCODE)"
            $buildOutput | ForEach-Object { Write-Host "          $_" }
        }
    } finally {
        Pop-Location
    }

    if ($buildOK) {
        # Minimal native Codex plugin root: plugin manifest only. The binary
        # must be downloaded into the separately writable PLUGIN_DATA path.
        $manifestDir = New-Item -ItemType Directory -Path (Join-Path $TmpRoot '.codex-plugin')
        $manifest = '{' + "`n" + '  "name": "lumen",' + "`n" + '  "version": "0.0.1"' + "`n" + '}' + "`n"
        [IO.File]::WriteAllText((Join-Path $manifestDir.FullName 'plugin.json'), $manifest, [Text.Encoding]::ASCII)

        # Log every request, including the retry budget, and reject unknown URLs.
        $curlStub = @'
@echo off
setlocal
:loop
if "%~1"=="" exit /b 2
if "%~1"=="-o" goto respond
if "%~1"=="--max-time" set "timeout=%~2"
if "%~1"=="--retry" set "retries=%~2"
set "url=%~1"
shift
goto loop
:respond
>>"%LUMEN_LOG%" echo %url% %timeout% %retries%
if "%url%"=="%LUMEN_LATEST%" (
  copy /Y "%LUMEN_RELEASE%" "%~2" >nul
  exit /b
)
if "%url%"=="%LUMEN_REQUESTED%" (
  if not defined LUMEN_PUBLISHED exit /b 22
) else (
  if not "%url%"=="%LUMEN_FALLBACK%" exit /b 22
  if not defined LUMEN_FALLBACK_PUBLISHED exit /b 22
)
copy /Y "%LUMEN_MOCK_BINARY%" "%~2" >nul
exit /b
'@
        [IO.File]::WriteAllText((Join-Path $FakeCurlDir 'curl.bat'), $curlStub, [Text.Encoding]::ASCII)

        # Launch run.cmd via System.Diagnostics.Process for reliable exit-code
        # propagation and explicit stdin/stdout/stderr wiring. Start-Process
        # with -RedirectStandardInput is unreliable here.
        $runCmd  = Join-Path $ScriptDir 'run.cmd'
        $initReq = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"launcher-e2e","version":"1.0"}}}'
        $expectedResponse = '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"mock-lumen","version":"0.0.0"}}}' + "`n"

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'cmd.exe'
        $psi.Arguments = "/d /s /c `"`"$runCmd`" stdio`""
        $psi.UseShellExecute = $false
        $psi.RedirectStandardInput  = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError  = $true
        $psi.CreateNoWindow = $true
        $psi.WorkingDirectory = $FakeCurlDir
        [void]$psi.Environment.Remove('GITHUB_TOKEN')
        $psi.Environment['TEMP'] = $TmpRoot
        $psi.Environment['LUMEN_LOG'] = $curlLog
        $psi.Environment['LUMEN_RELEASE'] = $release
        $psi.Environment['LUMEN_LATEST'] = $latestUrl
        $psi.Environment['LUMEN_REQUESTED'] = $requestedUrl
        $psi.Environment['LUMEN_FALLBACK'] = $fallbackUrl
        # Exercise an ARM64 host with only the published amd64 release available.
        $psi.Environment['PROCESSOR_ARCHITECTURE'] = 'ARM64'
        [void]$psi.Environment.Remove('CLAUDE_PLUGIN_ROOT')
        [void]$psi.Environment.Remove('CURSOR_PLUGIN_ROOT')
        $psi.Environment['PLUGIN_ROOT'] = $TmpRoot
        $psi.Environment['PLUGIN_DATA'] = $PluginData
        $psi.Environment['LUMEN_MOCK_BINARY']  = $mockBin
        $psi.Environment['PATH'] = "$FakeCurlDir;$origPath"

        $install = "$requestedUrl 300 3"
        $latest = "$latestUrl 30 2"
        $retry = "$requestedUrl 10 0"
        $psi.Environment['LUMEN_PUBLISHED'] = '1'
        Test-Launch 'first install brokers MCP initialize with simulated ARM64' @($install) $requested
        Remove-Item -LiteralPath $requested
        [void]$psi.Environment.Remove('LUMEN_PUBLISHED')

        $unresolved = 'Error: could not resolve latest release'
        [IO.File]::WriteAllText($release, '{"tag_name":"v0.0.0","assets":')
        Test-Launch 'reject malformed release JSON' @($install, $latest) -expectedError $unresolved
        [IO.File]::WriteAllText($release, '{"name":"v0.0.0"}')
        Test-Launch 'reject a missing tag_name' @($install, $latest) -expectedError $unresolved
        [IO.File]::WriteAllText($release, '{"tag_name":"v1/bad"}')
        Test-Launch 'reject an invalid release tag' @($install, $latest) -expectedError 'does not look like a version'

        [IO.File]::WriteAllText($release, '{"author":{"tag_name":"v9"},"tag_name":"v0.0.0"}')
        $fallbackRequests = @($install, $latest, "$fallbackUrl 300 3")
        [void]$psi.Environment.Remove('LUMEN_FALLBACK_PUBLISHED')
        Test-Launch 'propagate fallback download failure to cmd /c' $fallbackRequests -expectedError 'Error: fallback download also failed'
        $psi.Environment['LUMEN_FALLBACK_PUBLISHED'] = '1'
        Test-Launch 'resolve top-level tag_name and install fallback' $fallbackRequests $fallback
        if ([IO.File]::ReadAllText($marker).Trim() -cne 'v0.0.0') {
            Fail 'wrong fallback marker for the requested version'
        }
        # Age the marker directly, without sleeping or changing the system clock.
        [IO.File]::SetLastWriteTimeUtc($marker, [DateTime]::UtcNow.AddHours(-23))
        Test-Launch '23-hour-old fallback skips curl' @() $fallback -freshFallback

        # A shared cache can also contain a marker written by Git Bash.
        [IO.File]::WriteAllText($marker, "v0.0.0`n")
        $expired = [DateTime]::UtcNow.AddHours(-25)
        [IO.File]::SetLastWriteTimeUtc($marker, $expired)
        Test-Launch 'expired fallback retries once and still runs offline' @($retry) $fallback
        if ([IO.File]::GetLastWriteTimeUtc($marker) -le [DateTime]::UtcNow.AddDays(-1) -or
            [IO.File]::ReadAllText($marker).Trim() -cne 'v0.0.0') {
            Fail 'offline retry did not refresh the fallback marker'
        }
        Test-Launch 'refreshed fallback skips curl' @() $fallback -freshFallback

        [IO.File]::SetLastWriteTimeUtc($marker, $expired)
        $psi.Environment['LUMEN_PUBLISHED'] = '1'
        Test-Launch 'expired fallback yields to published release' @($retry) $requested
        Test-Launch 'requested release stays cached' @() $requested
    }
} finally {
    $env:PATH = $origPath
    Remove-Item -Recurse -Force $TmpRoot, $PluginData, $FakeCurlDir, $MockBinDir -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host '=== summary ==='
Write-Host "  passed: $PASS"
Write-Host "  failed: $FAIL"
if ($FAIL -gt 0) { exit 1 }
exit 0

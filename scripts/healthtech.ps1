<#
.SYNOPSIS
  Windows entry point. Runs any scripts/healthtech.py command after checking
  that Docker Desktop is running and Python 3.9+ is installed. All the real
  work happens in healthtech.py, so every platform runs the same, tested code.
.EXAMPLE
  .\scripts\healthtech.ps1 all                        # everything, end to end (4x and 12x)
  .\scripts\healthtech.ps1 refresh --factor 4         # the nightly refresh
  .\scripts\healthtech.ps1 health --factor 4          # health check, exit code 0 / 1 / 2
  .\scripts\healthtech.ps1 --help                     # every command
#>
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$CliArgs)
$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path -Parent $PSScriptRoot
if (-not $CliArgs) { $CliArgs = @('--help') }

# Docker Desktop must be installed and running.
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Error 'Docker was not found. Install Docker Desktop and start it.'; exit 3
}
docker info *> $null
if ($LASTEXITCODE -ne 0) {
    Write-Error 'Docker Desktop is installed but not running. Start it and try again.'; exit 3
}

# Find Python 3.9+: the Windows "py" launcher first, then python / python3 on PATH.
$python = $null
foreach ($candidate in @('py -3', 'python', 'python3')) {
    $exe, $first = $candidate.Split(' ', 2)
    if (Get-Command $exe -ErrorAction SilentlyContinue) {
        $prefix = @(); if ($first) { $prefix += $first }
        & $exe @prefix -c "import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)" 2>$null
        if ($LASTEXITCODE -eq 0) { $python = @{ Exe = $exe; Prefix = $prefix }; break }
    }
}
if (-not $python) {
    Write-Error 'Python 3.9+ was not found. Install it from https://www.python.org/downloads/ (tick "Add python.exe to PATH").'; exit 3
}

Push-Location $ProjectRoot
try {
    & $python.Exe @($python.Prefix) (Join-Path $PSScriptRoot 'healthtech.py') @CliArgs
} finally {
    Pop-Location
}
exit $LASTEXITCODE

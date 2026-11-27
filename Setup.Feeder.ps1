param(
    [Parameter(Mandatory=$true, Position=0)][string]$GameDir,
    [ValidateSet('auto','mochizuki','daniel','lmxxf')][string]$NrBackend='auto',
    [string]$NrDllPath,
    [string]$DependencyDirectory,
    [switch]$SkipDaniel080,
    [switch]$SkipDaniel090,
    [switch]$SkipAnrFg
)
# Thin wrapper: full ED2 install (latest AMD-NR + all NR models) and ReShade + DLSS 5 Feeder forced ON.
$forward = @{ GameDir = $GameDir; NrBackend = $NrBackend; ReShadeMode = 'always' }
if ($NrDllPath) { $forward['NrDllPath'] = $NrDllPath }
if ($DependencyDirectory) { $forward['DependencyDirectory'] = $DependencyDirectory }
if ($SkipDaniel080) { $forward['SkipDaniel080'] = $true }
if ($SkipDaniel090) { $forward['SkipDaniel090'] = $true }
if ($SkipAnrFg) { $forward['SkipAnrFg'] = $true }
& (Join-Path $PSScriptRoot 'Setup.Install.ps1') @forward

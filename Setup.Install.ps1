param(
    [Parameter(Mandatory=$true)][string]$GameDir,
    [ValidateSet('auto','dxgi.dll','winmm.dll','version.dll','winhttp.dll','wininet.dll','dbghelp.dll')]
    [string]$ProxyName='auto',
    [ValidateSet('auto','mochizuki','daniel','lmxxf')]
    [string]$NrBackend='auto',
    [Alias('DanielNrFile')][string]$NrDllPath,
    [string]$DependencyDirectory,
    # auto  = install ReShade + DLSS5-Feeder only when the game has no native DLSS/FSR/XeSS and no ReShade yet
    # always/never = force on/off
    [ValidateSet('auto','always','never')][string]$ReShadeMode='auto',
    [switch]$SkipDaniel080,
    [switch]$SkipDaniel090,
    [switch]$IncludeWrongGpu,
    [switch]$SkipAnrFg
)
$ErrorActionPreference='Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
. (Join-Path $PSScriptRoot 'Setup.Helpers.ps1')

function Find-VerifiedNrDll {
    param([string]$ExplicitPath, [string]$DepDir, [string]$GamePath, [string]$ScriptDir)
    # 310.9.16.0 is preferred (needed for Mochi CC_SMALL_FP8 and Daniel 0.9.0); 310.8.0.0 still accepted.
    $acceptedHashes = [ordered]@{
        '2BC19BC09A7B89DD44F73E2AC0108FCC586E2154BDD0830F242F4F040E28789F' = '310.9.16.0'
        'E16BCF15E16E13F527491CDF7845B2FE6521A738D8F7C9C721866A8496E1FC8E' = '310.8.0.0'
    }
    function Test-NrCandidate([string]$Path) {
        if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
        $h = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant()
        if ($acceptedHashes.Contains($h)) { return $h }
        return $null
    }

    if ($ExplicitPath) {
        if (-not (Test-NrCandidate $ExplicitPath)) {
            throw "O arquivo '$ExplicitPath' nao e um nvngx_dlssnr.dll suportado (310.9.16.0 ou 310.8.0.0 com SHA-256 verificado)."
        }
        return (Resolve-Path -LiteralPath $ExplicitPath).Path
    }

    $candidates = [System.Collections.Generic.List[string]]::new()
    if ($DepDir) {
        $candidates.Add((Join-Path $DepDir 'nvngx_dlssnr.dll'))
        foreach ($h in $acceptedHashes.Keys) { $candidates.Add((Join-Path $DepDir "$($h.ToLowerInvariant())\nvngx_dlssnr.dll")) }
    }
    foreach ($root in @($GamePath, $ScriptDir)) {
        foreach ($sub in @('AMDNR-NeuralHub-090\data','AMDNR-NeuralHub-080\data','','deps','cache')) {
            if ($root) {
                $b = if ($sub) { Join-Path $root $sub } else { $root }
                $candidates.Add((Join-Path $b 'nvngx_dlssnr.dll'))
                $candidates.Add((Join-Path $b 'nvngx_dlssnr.dll.bak'))
            }
        }
    }
    $best = $null; $bestRank = 99
    $rankOf = @{}; $i = 0; foreach ($k in $acceptedHashes.Keys) { $rankOf[$k] = $i++ }
    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($c in $candidates) { $found.Add($c) }
    $amdnrLocal = Join-Path $env:LOCALAPPDATA 'AMDNR'
    if (Test-Path -LiteralPath $amdnrLocal -PathType Container) {
        Get-ChildItem -LiteralPath $amdnrLocal -Filter 'nvngx_dlssnr.dll' -File -Recurse -ErrorAction SilentlyContinue | ForEach-Object { $found.Add($_.FullName) }
    }
    foreach ($c in $found) {
        $h = Test-NrCandidate $c
        if ($h -and $rankOf[$h] -lt $bestRank) { $best = $c; $bestRank = $rankOf[$h] }
        if ($bestRank -eq 0) { break }
    }
    return $best
}

function Test-AssetSha([string]$File, [string]$AssetName, [string]$SumsText) {
    if (-not $SumsText) { return }
    $line = ($SumsText -split "`r?`n") | Where-Object { $_ -match [regex]::Escape($AssetName) } | Select-Object -First 1
    if ($line -and ($line -match '^([0-9a-fA-F]{64})\s')) {
        $actual = (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $Matches[1].ToLowerInvariant()) { throw "SHA-256 mismatch for ${AssetName}: expected $($Matches[1]), got $actual" }
        Write-Host "  Verified SHA-256: $AssetName"
    }
}

$game=(Resolve-Path -LiteralPath $GameDir).Path
if (!(Test-Path -LiteralPath $game -PathType Container)) {throw 'Informe a pasta do executavel do jogo.'}
$running=Get-Process -ErrorAction SilentlyContinue | Where-Object {try {$_.Path -and ([IO.Path]::GetDirectoryName($_.Path) -eq $game)} catch {$false}}
if ($running) {throw 'Feche o jogo antes de instalar.'}

# 1. Latest AMD-NR (+ Mochi component + lmxxf [+ WrongGPU]) from GitHub, local ED2 cache as fallback
$tempDir = Join-Path $env:TEMP "ED2_Payload"
if (Test-Path $tempDir) { Remove-Item $tempDir -Recurse -Force }
New-Item -ItemType Directory -Path $tempDir | Out-Null

$downloadSuccess = $false
$danielAsset = $null
try {
    Write-Host "Fetching latest releases from GitHub..."
    $ghHeaders = @{ 'User-Agent' = 'ED2-Installer' }
    $rawReleases = Invoke-RestMethod -Uri "https://api.github.com/repos/3zwr1/AMD-NR---OptiScaler/releases?per_page=100" -Headers $ghHeaders
    $releases = @($rawReleases | Where-Object { -not $_.draft })
    $release = $releases | Where-Object { $_.assets | Where-Object { $_.name -match '^AMDNR-v.*\.zip$' } } | Select-Object -First 1
    if (-not $release) {
        $release = Invoke-RestMethod -Uri "https://api.github.com/repos/3zwr1/AMD-NR---OptiScaler/releases/latest" -Headers $ghHeaders
        $releases = @($release)
    }
    $amdnrAsset = $release.assets | Where-Object { $_.name -match '^AMDNR-v.*\.zip$' } | Select-Object -First 1
    $mochiAsset = $release.assets | Where-Object { $_.name -match '^AMDNR-Mochi-.*-component\.zip$' } | Select-Object -First 1
    $lmxxfAsset = $release.assets | Where-Object { $_.name -match '^AMDNR-lmxxf-.*\.zip$' } | Select-Object -First 1
    $runtimeAsset = $release.assets | Where-Object { $_.name -match '.*-Runtime\.zip$' } | Select-Object -First 1
    $sumsAsset = $release.assets | Where-Object { $_.name -eq 'SHA256SUMS.txt' } | Select-Object -First 1
    $danielRel = $releases | Where-Object { $_.assets | Where-Object { $_.name -match '^Daniel-0\.8\.0.*\.zip$' } } | Select-Object -First 1
    if ($danielRel) { $danielAsset = $danielRel.assets | Where-Object { $_.name -match '^Daniel-0\.8\.0.*\.zip$' } | Select-Object -First 1 }

    $tag = $release.tag_name -replace '^Alpha|^v',''
    $localMatched = if ($tag) {
        Get-ChildItem -Path $PSScriptRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ieq "AMDNR-v$tag" } | Select-Object -First 1
    }

    if ($localMatched) {
        Write-Host "Using up-to-date local payload from $($localMatched.Name)..."
        New-Item -ItemType Directory -Path "$tempDir\amdnr" -Force | Out-Null
        Copy-Item -Path "$($localMatched.FullName)\*" -Destination "$tempDir\amdnr" -Recurse -Force
        $downloadSuccess = $true
    } elseif ($amdnrAsset) {
        Write-Host "Selected AMD-NR release: $($release.tag_name) ($($amdnrAsset.name))"
        $sumsText = $null
        if ($sumsAsset) {
            $sr = Invoke-WebRequest -UseBasicParsing -Uri $sumsAsset.browser_download_url
            $sumsText = if ($sr.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($sr.Content) } else { [string]$sr.Content }
        }
        Invoke-WebRequest -UseBasicParsing -Uri $amdnrAsset.browser_download_url -OutFile "$tempDir\amdnr.zip"
        Test-AssetSha "$tempDir\amdnr.zip" $amdnrAsset.name $sumsText
        if ($mochiAsset) {
            Write-Host "Downloading $($mochiAsset.name)..."
            Invoke-WebRequest -UseBasicParsing -Uri $mochiAsset.browser_download_url -OutFile "$tempDir\mochi.zip"
            Test-AssetSha "$tempDir\mochi.zip" $mochiAsset.name $sumsText
        }
        if ($lmxxfAsset) {
            Write-Host "Downloading $($lmxxfAsset.name)..."
            Invoke-WebRequest -UseBasicParsing -Uri $lmxxfAsset.browser_download_url -OutFile "$tempDir\lmxxf.zip"
            Test-AssetSha "$tempDir\lmxxf.zip" $lmxxfAsset.name $sumsText
        }
        if ($runtimeAsset) {
            Write-Host "Downloading $($runtimeAsset.name)..."
            Invoke-WebRequest -UseBasicParsing -Uri $runtimeAsset.browser_download_url -OutFile "$tempDir\runtime.zip"
        }
        Write-Host "Extracting payloads..."
        Expand-Archive -Path "$tempDir\amdnr.zip" -DestinationPath "$tempDir\amdnr" -Force
        if (Test-Path "$tempDir\mochi.zip") { Expand-Archive -Path "$tempDir\mochi.zip" -DestinationPath "$tempDir\amdnr" -Force }
        if (Test-Path "$tempDir\lmxxf.zip") {
            Expand-Archive -Path "$tempDir\lmxxf.zip" -DestinationPath "$tempDir\lmxxf" -Force
            Get-ChildItem -LiteralPath "$tempDir\lmxxf" -File -Recurse | ForEach-Object {
                Copy-Item -LiteralPath $_.FullName -Destination (Join-Path "$tempDir\amdnr" $_.Name) -Force
            }
        }
        if (Test-Path "$tempDir\runtime.zip") { Expand-Archive -Path "$tempDir\runtime.zip" -DestinationPath "$tempDir\runtime" -Force }
        $downloadSuccess = $true
    }
} catch {
    Write-Warning "Could not fetch online release: $_"
}

if (-not $downloadSuccess) {
    $localCached = Get-LatestLocalAmdnrDirs $PSScriptRoot | Select-Object -First 1
    if ($localCached) {
        Write-Host "Using cached local payload from $($localCached.Name)..."
        if (Test-Path "$tempDir\amdnr") { Remove-Item "$tempDir\amdnr" -Recurse -Force }
        New-Item -ItemType Directory -Path "$tempDir\amdnr" -Force | Out-Null
        Copy-Item -Path "$($localCached.FullName)\*" -Destination "$tempDir\amdnr" -Recurse -Force
    } else {
        throw "Failed to download required binaries and no local cached payload was found."
    }
}

# Supplement files an online release no longer ships (Daniel 0.6.0 passes, lmxxf, Mochi weights) from older local caches.
$localDirs = Get-LatestLocalAmdnrDirs $PSScriptRoot
foreach ($name in @('dlssnr_amd_pass1.dll','dlssnr_amd_pass2.dll','dlssnr_amd_pass3.dll','dlssnr_on_amd_weights.bin','dlssnr_on_amd.ini','LmxxfNrRuntime.dll','LmxxfNrRuntime.pak')) {
    if (-not (Test-Path (Join-Path "$tempDir\amdnr" $name))) {
        $src = $localDirs | ForEach-Object { Join-Path $_.FullName $name } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
        if ($src) { Copy-Item -LiteralPath $src -Destination "$tempDir\amdnr" -Force }
    }
}
New-Item -ItemType Directory -Path "$tempDir\amdnr\dlssnr-amd" -Force | Out-Null
foreach ($name in @('CC_SILVER_AARDWOLD.bin','CC_SMALL_FP8.bin')) {
    if (-not (Test-Path (Join-Path "$tempDir\amdnr\dlssnr-amd" $name))) {
        $src = $localDirs | ForEach-Object { Join-Path $_.FullName "dlssnr-amd\$name" } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
        if ($src) { Copy-Item -LiteralPath $src -Destination "$tempDir\amdnr\dlssnr-amd" -Force }
    }
}

# 2. Environment detection (engine, existing proxies, ReShade need)
$isREEngine = (Get-ChildItem -LiteralPath $game -Filter 're_chunk_*.pak' -ErrorAction SilentlyContinue).Count -gt 0 -or (Test-Path -LiteralPath (Join-Path $game 're9.exe'))
$isNMS = (Test-Path -LiteralPath (Join-Path $game 'NMS.exe'))
$isUE = (Test-Path -LiteralPath (Join-Path $game 'Engine') -PathType Container) -or
        (@(Get-ChildItem -LiteralPath $game -Filter '*-Win64-Shipping.exe' -Recurse -Depth 3 -ErrorAction SilentlyContinue).Count -gt 0)
$candidates = @('dxgi.dll','winmm.dll','version.dll','winhttp.dll','wininet.dll','dbghelp.dll')
$existingProxies = foreach ($c in $candidates) {
    $candidatePath = Join-Path $game $c
    if (Test-Path -LiteralPath $candidatePath -PathType Leaf) {
        $vInfo = (Get-Item -LiteralPath $candidatePath).VersionInfo
        $isReShade = ($vInfo.FileDescription -match 'ReShade' -or $vInfo.ProductName -match 'ReShade' -or $vInfo.OriginalFilename -match 'ReShade')
        $isOpti = ($vInfo.FileDescription -match 'OptiScaler' -or $vInfo.ProductName -match 'OptiScaler' -or $vInfo.OriginalFilename -match 'OptiScaler')
        [pscustomobject]@{ Name = $c; Path = $candidatePath; IsReShade = $isReShade; IsOptiScaler = $isOpti }
    }
}
$optiProxies = @($existingProxies | Where-Object { -not $_.IsReShade })
$existingReShadeDxgi = [bool]($existingProxies | Where-Object { $_.IsReShade -and $_.Name -eq 'dxgi.dll' })

$hasNativeUpscaler = Test-GameHasNativeUpscaler $game
$needReShade = ($ReShadeMode -eq 'always') -or ($ReShadeMode -eq 'auto' -and -not $hasNativeUpscaler -and -not $existingReShadeDxgi)
if ($ReShadeMode -eq 'auto') {
    if ($hasNativeUpscaler) { Write-Host "Native upscaler (DLSS/FSR/XeSS) detected -> ReShade/DLSS5-Feeder not needed." }
    elseif ($existingReShadeDxgi) { Write-Host "ReShade already present in the game -> leaving it untouched." }
    else { Write-Host "No native upscaler detected -> ReShade + DLSS5-Feeder will be installed." }
}

if ($ProxyName -eq 'auto') {
    if ($optiProxies.Count -gt 1) { throw "Multiplos proxies encontrados: $($optiProxies.Name -join ', '). Remova-os primeiro ou especifique -ProxyName." }
    $proxyName = if ($optiProxies) { $optiProxies[0].Name }
                 elseif ($existingReShadeDxgi -or $needReShade) { 'winmm.dll' }
                 elseif ($isNMS -or $isREEngine) { 'version.dll' }
                 else { 'dxgi.dll' }
} else {
    $proxyName = $ProxyName
}
if ($needReShade -and $proxyName -eq 'dxgi.dll') {
    Write-Warning "ReShade needs dxgi.dll but the OptiScaler proxy was forced to dxgi.dll -> skipping ReShade."
    $needReShade = $false
}

$backup=Join-Path $game ('backup-amd-presr-'+(Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $backup | Out-Null
$records=[System.Collections.Generic.List[psobject]]::new()

function Install-File([string]$source,[string]$relative) {
    if (-not (Test-Path $source)) { return }
    $dest=[IO.Path]::GetFullPath((Join-Path $game $relative))
    if (!$dest.StartsWith($game.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase)) {throw 'Destino fora da pasta do jogo.'}
    $existed=Test-Path -LiteralPath $dest -PathType Leaf
    if ($existed) {
        $saved=Join-Path $backup $relative
        New-Item -ItemType Directory -Path (Split-Path -Parent $saved) -Force | Out-Null
        Copy-Item -LiteralPath $dest -Destination $saved
    }
    New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
    Copy-Item -LiteralPath $source -Destination $dest -Force
    $records.Add([pscustomobject]@{File=$relative;Existed=$existed;InstalledSHA256=(Get-FileHash -LiteralPath $dest).Hash})
}

function Install-Tree([string]$srcDir, [string]$destRel, [string]$excludeRegex = '') {
    if (-not (Test-Path -LiteralPath $srcDir -PathType Container)) { return }
    $norm = $srcDir.TrimEnd('\','/')
    Get-ChildItem -LiteralPath $srcDir -File -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
        $rel = $_.FullName.Substring($norm.Length + 1)
        if ($excludeRegex -and $rel -match $excludeRegex) { return }
        Install-File $_.FullName (Join-Path $destRel $rel)
    }
}

# 3. AMD-NR core payload (every top-level runtime file + every sub folder, so new releases need no script change)
Write-Host "Installing AMD-NR wrapper as $proxyName..."
$optiSrc = Get-ChildItem -LiteralPath "$tempDir\amdnr" -Filter 'OptiScaler.dll' -File -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $optiSrc) { throw "OptiScaler.dll / Optiscaler.dll not found in AMDNR payload." }
Install-File $optiSrc.FullName $proxyName
$topFiles = @(Get-ChildItem -LiteralPath "$tempDir\amdnr" -File | Where-Object {
    $_.Name -ine 'OptiScaler.dll' -and $_.Extension -match '^\.(dll|pak|bin|ini|txt)$' })
if (Test-Path "$tempDir\runtime") {
    $topFiles += @(Get-ChildItem -LiteralPath "$tempDir\runtime" -File | Where-Object { $_.Extension -match '^\.(dll|pak|bin|ini|txt)$' -and -not (Test-Path (Join-Path "$tempDir\amdnr" $_.Name)) })
}
foreach ($f in $topFiles) { Install-File $f.FullName $f.Name }
foreach ($d in (Get-ChildItem -LiteralPath "$tempDir\amdnr" -Directory | Where-Object { $_.Name -notin @('Docs') })) {
    Install-Tree $d.FullName $d.Name
}
$asiSrc = Join-Path $PSScriptRoot 'envy_dynamic_pacing.dll'
if (Test-Path -LiteralPath $asiSrc -PathType Leaf) { Install-File $asiSrc 'OptiScaler\plugins\EnvyDynamicPacing.asi' }

if ($IncludeWrongGpu) {
    $wg = Get-ChildItem -Path $PSScriptRoot -Directory -Filter 'AMDNR-WrongGPU-*' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
    if ($wg) {
        Write-Host "Installing $($wg.Name) (WrongGPU RR)..."
        Install-Tree $wg.FullName 'OptiScaler\WrongGPU' '^plugins\\'
        Install-Tree (Join-Path $wg.FullName 'plugins') 'OptiScaler\plugins'
    } else { Write-Warning "-IncludeWrongGpu: no AMDNR-WrongGPU-* folder in ED2 cache." }
}

$anrFgInstalled = $false
if (-not $SkipAnrFg) {
    try {
        Write-Host "Fetching latest Apex Neural Rendering (ANR FG) addon from GitHub..."
        $anrRelease = Invoke-RestMethod -Uri "https://api.github.com/repos/apex-compute/ANR/releases/latest" -Headers @{ 'User-Agent' = 'ED2-Installer' }
        $anrAsset = $anrRelease.assets | Where-Object { $_.name -match '^anr-fg-.*-addon\.zip$' } | Select-Object -First 1
        if ($anrAsset) {
            $anrZip = Join-Path $tempDir 'anr_addon.zip'
            Write-Host "Downloading $($anrAsset.name)..."
            Invoke-WebRequest -Uri $anrAsset.browser_download_url -OutFile $anrZip
            $shaAsset = $anrRelease.assets | Where-Object { $_.name -eq 'SHA256SUMS.txt' } | Select-Object -First 1
            if ($shaAsset) {
                $shaResp = Invoke-WebRequest -Uri $shaAsset.browser_download_url -UseBasicParsing
                $shaText = if ($shaResp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($shaResp.Content) } else { [string]$shaResp.Content }
                Test-AssetSha $anrZip $anrAsset.name $shaText
            }
            $anrExtract = Join-Path $tempDir 'anr_addon'
            Expand-Archive -Path $anrZip -DestinationPath $anrExtract -Force
            $anrSrc = Join-Path $anrExtract 'Apex Neural Rendering FG'
            if (Test-Path -LiteralPath $anrSrc -PathType Container) {
                $preserveNrFgIni = Test-Path -LiteralPath (Join-Path $game 'OptiScaler\custom\Apex Neural Rendering FG\dlssg\nr_fg.ini') -PathType Leaf
                Get-ChildItem -LiteralPath $anrSrc -File -Recurse | ForEach-Object {
                    $rel = $_.FullName.Substring($anrSrc.Length + 1)
                    if ($preserveNrFgIni -and ($rel -ieq 'dlssg\nr_fg.ini')) { return }
                    Install-File $_.FullName (Join-Path 'OptiScaler\custom\Apex Neural Rendering FG' $rel)
                }
                $anrFgInstalled = $true
                Write-Host "Installed ANR FG ($($anrRelease.tag_name))."
            }
        }
    } catch {
        Write-Warning "Could not install optional ANR FG addon: $_"
    }
}

# 4. NR models: Mochi 0.0.9 weights, Daniel 0.8.0 / 0.9.0 (NeuralHub)
$verifiedNrDll = Find-VerifiedNrDll -ExplicitPath $NrDllPath -DepDir $DependencyDirectory -GamePath $game -ScriptDir $PSScriptRoot

$mochiWeightNames = @('CC_SILVER_AARDWOLD.bin','CC_SMALL_FP8.bin')
$missingWeights = @($mochiWeightNames | Where-Object { -not (Test-Path -LiteralPath (Join-Path $game "dlssnr-amd\$_") -PathType Leaf) })
if ($missingWeights.Count -gt 0) {
    $extractor = Join-Path $game 'model-tools\dlssnr_extract_model.exe'
    if ($verifiedNrDll -and (Test-Path -LiteralPath $extractor -PathType Leaf)) {
        Write-Host "Extracting Mochizuki NR weights from $verifiedNrDll..."
        $mochiOut = Join-Path $tempDir 'mochi_weights'
        New-Item -ItemType Directory -Path $mochiOut -Force | Out-Null
        & $extractor $verifiedNrDll $mochiOut
        if ($LASTEXITCODE -ne 0) { Write-Warning "dlssnr_extract_model.exe returned exit code $LASTEXITCODE." }
        else { Install-Tree $mochiOut 'dlssnr-amd' }
    }
}
# Expose the optimized models from aco-cache next to the base weights (hardlink, no extra disk space)
foreach ($f in @('CC_SILVER_AARDWOLD_OPTIMIZED.bin','CC_SILVER_AARDWOLD_OPTIMIZED_INT4.bin')) {
    $cached = Join-Path $game "dlssnr-amd\aco-cache\$f"; $linked = Join-Path $game "dlssnr-amd\$f"
    if ((Test-Path -LiteralPath $cached -PathType Leaf) -and -not (Test-Path -LiteralPath $linked)) {
        try { New-Item -ItemType HardLink -Path $linked -Target $cached | Out-Null } catch { Copy-Item -LiteralPath $cached -Destination $linked }
    }
}
$mochiWeightsPresent = @($mochiWeightNames + @('dlssnr-small.bin','dlssnr.bin') | Where-Object { Test-Path -LiteralPath (Join-Path $game "dlssnr-amd\$_") -PathType Leaf })
$mochiReady = (Test-Path -LiteralPath (Join-Path $game 'MochizukiNrRuntime.dll') -PathType Leaf) -and ($mochiWeightsPresent.Count -gt 0)

function Test-NeuralHubReady([string]$ver) {
    (Test-Path -LiteralPath (Join-Path $game "AMDNR-NeuralHub-$ver\neuralhub_host.dll") -PathType Leaf) -and
    (Test-Path -LiteralPath (Join-Path $game "AMDNR-NeuralHub-$ver\data\nvngx_dlssnr.dll") -PathType Leaf)
}
function Install-NeuralHubFromLocal([string]$ver) {
    $localHubDir = Join-Path $PSScriptRoot "AMDNR-NeuralHub-$ver"
    if ((Test-Path -LiteralPath (Join-Path $localHubDir 'neuralhub_host.dll') -PathType Leaf) -and
        (Test-Path -LiteralPath (Join-Path $localHubDir 'data\nvngx_dlssnr.dll') -PathType Leaf)) {
        Write-Host "Installing Daniel $($ver.Insert(1,'.').Insert(3,'.')) (AMDNR-NeuralHub-$ver) from local ED2 cache..."
        Install-Tree $localHubDir "AMDNR-NeuralHub-$ver" '^data\\cache(\\|$)'
        return $true
    }
    return $false
}

$daniel080Ready = Test-NeuralHubReady '080'
$daniel090Ready = Test-NeuralHubReady '090'

if (-not $SkipDaniel080 -and -not $daniel080Ready) {
    if (Install-NeuralHubFromLocal '080') {
        $daniel080Ready = Test-NeuralHubReady '080'
    } elseif ($verifiedNrDll -and $danielAsset) {
        try {
            Write-Host "Downloading $($danielAsset.name) for Daniel 0.8.0 preparation..."
            $danielZip = Join-Path $tempDir 'daniel080.zip'
            Invoke-WebRequest -UseBasicParsing -Uri $danielAsset.browser_download_url -OutFile $danielZip
            $danielExtract = Join-Path $tempDir 'daniel080'
            Expand-Archive -Path $danielZip -DestinationPath $danielExtract -Force
            $prepOut = Join-Path $tempDir 'daniel080_out'
            New-Item -ItemType Directory -Path $prepOut -Force | Out-Null
            $prepArgs = @{ NrFile = $verifiedNrDll; OutputDirectory = $prepOut }
            if ($DependencyDirectory -and (Test-Path -LiteralPath $DependencyDirectory -PathType Container)) { $prepArgs['DependencyDirectory'] = $DependencyDirectory }
            & (Join-Path $danielExtract 'Prepare-Daniel080.ps1') @prepArgs
            Install-Tree (Join-Path $prepOut 'AMDNR-NeuralHub-080') 'AMDNR-NeuralHub-080'
            $daniel080Ready = Test-NeuralHubReady '080'
        } catch {
            if ($NrBackend -eq 'daniel') { throw }
            Write-Warning "Could not prepare optional Daniel 0.8.0 runtime: $_"
        }
    } elseif ($NrBackend -eq 'daniel' -and -not (Test-NeuralHubReady '090')) {
        Write-Warning "Daniel 0.8.0 requer nvngx_dlssnr.dll verificado (310.9.16.0 ou 310.8.0.0) via -NrDllPath ou -DependencyDirectory. Veja https://github.com/danielblnc/DLSS-NR-on-AMD/releases"
    }
}

if (-not $SkipDaniel090 -and -not $daniel090Ready) {
    if (Install-NeuralHubFromLocal '090') {
        $daniel090Ready = Test-NeuralHubReady '090'
    } else {
        try {
            Write-Host "Fetching latest Daniel NeuralHub release (danielblnc/DLSS-NR-on-AMD)..."
            $dRel = Invoke-RestMethod -Uri 'https://api.github.com/repos/danielblnc/DLSS-NR-on-AMD/releases/latest' -Headers @{ 'User-Agent' = 'ED2-Installer' }
            $dSetup = $dRel.assets | Where-Object { $_.name -match '^NeuralHub_v.*_setup\.exe$' } | Select-Object -First 1
            if (-not $dSetup) { throw 'No NeuralHub_v*_setup.exe asset in the latest release.' }
            if (-not $verifiedNrDll) { throw 'A verified nvngx_dlssnr.dll (310.9.16.0 / 310.8.0.0) is required for Daniel 0.9.0 data (-NrDllPath).' }
            $setupExe = Join-Path $tempDir $dSetup.name
            Invoke-WebRequest -UseBasicParsing -Uri $dSetup.browser_download_url -OutFile $setupExe
            $nhOut = Join-Path $tempDir 'nh090'
            $got = Extract-NeuralHubFromSetup $setupExe $nhOut
            New-Item -ItemType Directory -Path "$nhOut\data" -Force | Out-Null
            Copy-Item -LiteralPath $verifiedNrDll -Destination "$nhOut\data\nvngx_dlssnr.dll" -Force
            $dataSrc = @((Join-Path $game 'AMDNR-NeuralHub-080\data'), (Join-Path $PSScriptRoot 'AMDNR-NeuralHub-080\data')) | Where-Object { Test-Path $_ } | Select-Object -First 1
            if ($dataSrc) {
                Get-ChildItem -LiteralPath $dataSrc -File | Where-Object { $_.Name -ine 'nvngx_dlssnr.dll' } | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination "$nhOut\data" -Force }
            }
            Install-Tree $nhOut 'AMDNR-NeuralHub-090'
            $daniel090Ready = Test-NeuralHubReady '090'
            if ($daniel090Ready) { Write-Host "Daniel $($dRel.tag_name) (AMDNR-NeuralHub-090) extracted from the official setup (no installer executed)." }
        } catch {
            Write-Warning "Could not prepare Daniel 0.9.0: $_"
        }
    }
}
# Shared FSR helper DLLs used by 0.9.0 (also useful for 0.8.0)
foreach ($f in @('nh_fsr_upscaler_dx12.dll','nh_fsr_framegeneration_dx12.dll')) {
    $src = Join-Path $game "AMDNR-NeuralHub-090\$f"
    $dst = Join-Path $game "AMDNR-NeuralHub-080\$f"
    if ((Test-Path -LiteralPath $src -PathType Leaf) -and (Test-Path -LiteralPath (Split-Path $dst) -PathType Container) -and -not (Test-Path -LiteralPath $dst)) {
        Install-File $src "AMDNR-NeuralHub-080\$f"
    }
}

if ($NrBackend -eq 'mochizuki' -and -not $mochiReady) {
    Write-Warning "MochizukiNrRuntime.dll instalado, mas faltam pesos (dlssnr-amd\CC_SILVER_AARDWOLD.bin / CC_SMALL_FP8.bin). CC_SMALL_FP8 exige nvngx_dlssnr.dll 310.9.16.0 via -NrDllPath."
}

# 5. ReShade + DLSS5-Feeder (only when needed)
$reshadeStatus = 'skipped'
if ($needReShade) {
    $dl = Join-Path $env:LOCALAPPDATA 'DLSS5-Feeder\downloads'
    $fc = Join-Path $PSScriptRoot 'feeder-cache'
    $rsDll = @((Join-Path $fc 'ReShade64.dll')) +
        @(Get-ChildItem -LiteralPath $dl -Filter 'reshade-*' -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | ForEach-Object { Join-Path $_.FullName 'ReShade64.dll' }) |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    $feederZip = Get-NewestFeederZip @($fc, $dl)
    if (-not $rsDll -or -not $feederZip) {
        Write-Warning "ReShade/DLSS5-Feeder not installed: put ReShade64.dll + DLSS5-Feeder-*.zip in '$fc' (or $dl). Mochi/Daniel NR itself was installed."
        $reshadeStatus = 'skipped (cache missing)'
    } else {
        Write-Host "Installing ReShade ($rsDll) + $($feederZip.Name)..."
        $fx = Join-Path $tempDir 'feeder'
        Expand-Archive -LiteralPath $feederZip.FullName -DestinationPath $fx -Force
        Install-File $rsDll 'dxgi.dll'
        Install-File (Join-Path $fx 'dlss5-feed.addon64') 'dlss5-feed.addon64'
        Install-File (Join-Path $fx 'reshade-shaders\Shaders\DLSS5_Feed.fx') 'reshade-shaders\Shaders\DLSS5_Feed.fx'
        Install-File (Join-Path $fx 'Verify-DLSS5Feeder.ps1') 'Verify-DLSS5Feeder.ps1'
        foreach ($hdr in @('ReShade.fxh','ReShadeUI.fxh','DrawText.fxh')) {
            $hp = @((Join-Path $fc $hdr), (Join-Path $dl "reshade-framework\$hdr")) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
            if ($hp) { Install-File $hp "reshade-shaders\Shaders\$hdr" }
        }
        $cfgSrc = Join-Path $fc 'dlss5-feed.cfg'
        if (Test-Path -LiteralPath $cfgSrc -PathType Leaf) { Install-File $cfgSrc 'dlss5-feed.cfg' }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        if (-not (Test-Path -LiteralPath (Join-Path $game 'ReShade.ini'))) {
            $reShadeIni = @"
[ADDON]
AddonPath=.\
DisabledAddons=

[DEPTH]
DepthCopyBeforeClears=0
UseAspectRatioHeuristics=2

[GENERAL]
EffectSearchPaths=.\reshade-shaders\Shaders\**
TextureSearchPaths=.\reshade-shaders\Textures\**
IntermediateCachePath=$env:TEMP\ReShade
NoDebugInfo=1
NoEffectCache=0
NoReloadOnInit=0
PerformanceMode=0
PreprocessorDefinitions=RESHADE_DEPTH_LINEARIZATION_FAR_PLANE=1000.0,RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN=0,RESHADE_DEPTH_INPUT_IS_REVERSED=1,RESHADE_DEPTH_INPUT_IS_LOGARITHMIC=0
PresetPath=.\ReShadePreset.ini
PresetTransitionDuration=1000
SkipLoadingDisabledEffects=0

[INPUT]
ForceShortcutModifiers=1
InputProcessing=2
KeyEffects=222,0,0,0
KeyOverlay=36,0,0,0
KeyScreenshot=220,0,0,0

[OVERLAY]
AutoSavePreset=1
TutorialProgress=4
"@ -replace "`r?`n", "`r`n"
            [IO.File]::WriteAllText((Join-Path $game 'ReShade.ini'), $reShadeIni, $utf8NoBom)
            $records.Add([pscustomobject]@{File='ReShade.ini';Existed=$false;InstalledSHA256=(Get-FileHash -LiteralPath (Join-Path $game 'ReShade.ini')).Hash})
        }
        if (-not (Test-Path -LiteralPath (Join-Path $game 'ReShadePreset.ini'))) {
            $preset = @"
Techniques=DLSS5_Feed@DLSS5_Feed.fx
TechniqueSorting=DLSS5_Feed@DLSS5_Feed.fx,DLSS5_Feed_Restore@DLSS5_Feed.fx,Lumenite_Kernel@lumenite_Kernel.fx,Lumenite_QuantMotion@lumenite_QuantMotion.fx,DLSS5_Feed_Debug@DLSS5_Feed.fx

[DLSS5_Feed.fx]
DEBUG_VIEW=0
MV_SCALE=1.000000
MV_SIGN=1.000000,1.000000
PreprocessorDefinitions=DLSS5_MV_PROVIDER=5
"@ -replace "`r?`n", "`r`n"
            [IO.File]::WriteAllText((Join-Path $game 'ReShadePreset.ini'), $preset, $utf8NoBom)
            $records.Add([pscustomobject]@{File='ReShadePreset.ini';Existed=$false;InstalledSHA256=(Get-FileHash -LiteralPath (Join-Path $game 'ReShadePreset.ini')).Hash})
        }
        # The Feeder expects the NVIDIA runtimes in the game root (taken from the NeuralHub data folders)
        foreach ($n in @('nvngx_dlss.dll','nvngx_dlssnr.dll')) {
            $s = @((Join-Path $game "AMDNR-NeuralHub-090\data\$n"), (Join-Path $game "AMDNR-NeuralHub-080\data\$n"), $(if ($n -eq 'nvngx_dlssnr.dll') { $verifiedNrDll })) |
                Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -First 1
            if ($s) { Install-File $s $n } else { Write-Warning "Feeder: $n source not found." }
        }
        $reshadeStatus = "installed ($($feederZip.BaseName))"
    }
} else {
    Write-Host "ReShade/DLSS5-Feeder skipped (mode=$ReShadeMode)."
}

$records | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath (Join-Path $backup 'manifest.json')

# 6. GPU detection + OptiScaler.ini tuning
$rdnaGen = 3
try {
    $gpu = Get-CimInstance -ClassName Win32_VideoController | Where-Object {$_.Name -match 'AMD|Radeon'} | Select-Object -First 1
    if ($gpu) {
        Write-Host "Detected GPU: $($gpu.Name)"
        if ($gpu.Name -match '7\d{3}|Radeon.?.?7M') { $rdnaGen = 3 }
        elseif ($gpu.Name -match 'Radeon.*9\d{2}') { $rdnaGen = 4 }
        elseif ($gpu.Name -match '6\d{3}|Radeon.?.?6M') { $rdnaGen = 2 }
    }
} catch {}
[IO.File]::WriteAllText((Join-Path $game 'optiscaler.env'), "ENY_GPU_GEN=$rdnaGen`r`n", (New-Object System.Text.UTF8Encoding($false)))

function Set-IniValue($content, $section, $key, $val) {
    $nl = if ($content.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = $content -split "`r?`n"
    $out = [System.Collections.Generic.List[string]]::new()
    $escapedKey = [regex]::Escape($key)
    $inSection = $false; $sectionSeen = $false; $keyHandled = $false
    foreach ($line in $lines) {
        if ($line -match '^\s*\[([^\]]+)\]') {
            if ($inSection -and -not $keyHandled) {
                $insertIdx = $out.Count
                while ($insertIdx -gt 0 -and [string]::IsNullOrWhiteSpace($out[$insertIdx - 1])) { $insertIdx-- }
                $out.Insert($insertIdx, "$key=$val")
                $keyHandled = $true
            }
            $inSection = ($Matches[1].Trim() -ieq $section)
            if ($inSection) { $sectionSeen = $true }
            $out.Add($line)
            continue
        }
        if ($inSection -and $line -match "^\s*$escapedKey\s*=") {
            if (-not $keyHandled) { $out.Add("$key=$val"); $keyHandled = $true }
            continue
        }
        $out.Add($line)
    }
    if ($inSection -and -not $keyHandled) {
        $insertIdx = $out.Count
        while ($insertIdx -gt 0 -and [string]::IsNullOrWhiteSpace($out[$insertIdx - 1])) { $insertIdx-- }
        $out.Insert($insertIdx, "$key=$val")
    } elseif (-not $sectionSeen) {
        if ($out.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($out[$out.Count - 1])) { $out.Add('') }
        $out.Add("[$section]"); $out.Add("$key=$val")
    }
    return ($out -join $nl)
}

$iniDest = Join-Path $game 'OptiScaler.ini'
$iniContent = [IO.File]::ReadAllText($iniDest)

$iniContent = Set-IniValue $iniContent 'FrameGen' 'SkipResizeBuffers' 'false'
$iniContent = Set-IniValue $iniContent 'FrameGen' 'PreserveSwapChain' 'false'
$iniContent = Set-IniValue $iniContent 'FrameGen' 'ModifyBufferState' 'true'
$iniContent = Set-IniValue $iniContent 'FrameGen' 'ModifySCIndex'     'true'
$iniContent = Set-IniValue $iniContent 'FrameGen' 'SkipReset'         'true'
$iniContent = Set-IniValue $iniContent 'Inputs'   'SkipReset'         'true'
if ($anrFgInstalled) {
    $iniContent = Set-IniValue $iniContent 'FrameGen' 'FGInput'            'nvngxfg'
    $iniContent = Set-IniValue $iniContent 'FrameGen' 'FGNvngxReplacement' 'Apex Neural Rendering FG'
}
if ($isUE) {
    $iniContent = Set-IniValue $iniContent 'Hotfix' 'ColorResourceBarrier'        '4'
    $iniContent = Set-IniValue $iniContent 'Hotfix' 'MotionVectorResourceBarrier' '8'
}
if ($isREEngine) {
    $iniContent = Set-IniValue $iniContent 'DlssNr' 'ScanExposure' 'false'
    $iniContent = Set-IniValue $iniContent 'DlssNr' 'Enabled'           'true'
    $iniContent = Set-IniValue $iniContent 'DlssNr' 'RunBeforeSR'       'false'
    $iniContent = Set-IniValue $iniContent 'AmdLook' 'Enabled'          'true'
    $iniContent = Set-IniValue $iniContent 'Hotfix' 'DisableOverlays' 'true'
    $iniContent = Set-IniValue $iniContent 'Menu' 'OverlayMenu' 'true'
    $iniContent = Set-IniValue $iniContent 'Menu' 'ShortcutKey' '0x24'
    $iniContent = Set-IniValue $iniContent 'Menu' 'MenuKey'     '0x24'
}
if ($isNMS) {
    $iniContent = Set-IniValue $iniContent 'Spoofing' 'Vulkan'                  'true'
    $iniContent = Set-IniValue $iniContent 'Spoofing' 'VulkanExtensionSpoofing' 'false'
    $iniContent = Set-IniValue $iniContent 'Spoofing' 'SpoofedVendorId'         '0x10de'
    $iniContent = Set-IniValue $iniContent 'Spoofing' 'SpoofedDeviceId'         '0x2204'
    $iniContent = Set-IniValue $iniContent 'Spoofing' 'SpoofedGPUName'          'NVIDIA GeForce RTX 3090'
    $iniContent = Set-IniValue $iniContent 'Upscalers' 'VulkanUpscaler'         'ffx'
}
$isGTA = (Test-Path -LiteralPath (Join-Path $game 'GTA5.exe')) -or (Test-Path -LiteralPath (Join-Path $game 'GTA5_Enhanced.exe')) -or (Test-Path -LiteralPath (Join-Path $game 'PlayGTAV.exe'))
if ($isGTA) {
    $iniContent = Set-IniValue $iniContent 'Menu' 'OverlayMenu' 'true'
    $iniContent = Set-IniValue $iniContent 'Menu' 'ShortcutKey' '0x2D'
    $iniContent = Set-IniValue $iniContent 'Menu' 'MenuKey'     '0x2D'
}
$iniContent = Set-IniValue $iniContent 'Framerate' 'FramerateLimit' '0.0'

$daniel060Ready = Test-Path -LiteralPath (Join-Path $game 'dlssnr_amd_pass1.dll') -PathType Leaf
$danielReady = $daniel090Ready -or $daniel080Ready
$effectiveBackend = if ($NrBackend -ne 'auto') { $NrBackend }
                    elseif ($mochiReady) { 'mochizuki' }
                    elseif ($danielReady -or $daniel060Ready) { 'daniel' }
                    else { 'lmxxf' }

$iniContent = Set-IniValue $iniContent 'Plugins' 'LoadAsiPlugins' 'true'
$iniContent = Set-IniValue $iniContent 'Plugins' 'Path' '.\OptiScaler\plugins'
$iniContent = Set-IniValue $iniContent 'DlssNr' 'NrBackend' $effectiveBackend
if ($danielReady -and $effectiveBackend -eq 'daniel') {
    $hubVer = if ($daniel090Ready) { '090' } else { '080' }
    $iniContent = Set-IniValue $iniContent 'DLSS' 'ForceDlssSr' 'true'
    $iniContent = Set-IniValue $iniContent 'DLSS' 'NeuralHubEnabled' 'true'
    $iniContent = Set-IniValue $iniContent 'DLSS' 'NeuralHubNrSelected' 'true'
    $iniContent = Set-IniValue $iniContent 'DLSS' 'NeuralHubNrEnabled' 'true'
    $iniContent = Set-IniValue $iniContent 'Libraries' 'NvngxPath' (Join-Path $game "AMDNR-NeuralHub-$hubVer\neuralhub_host.dll")
    $iniContent = Set-IniValue $iniContent 'Libraries' 'NvngxFeaturePath' (Join-Path $game "AMDNR-NeuralHub-$hubVer\data")
    $iniContent = Set-IniValue $iniContent 'Libraries' 'NvngxDlssPath' (Join-Path $game "AMDNR-NeuralHub-$hubVer\data")
} else {
    # NeuralHub stays installed and selectable in the OptiScaler menu, but inactive while Mochi/lmxxf is the backend
    $iniContent = Set-IniValue $iniContent 'DLSS' 'ForceDlssSr' 'auto'
    $iniContent = Set-IniValue $iniContent 'DLSS' 'NeuralHubEnabled' 'false'
    $iniContent = Set-IniValue $iniContent 'DLSS' 'NeuralHubNrEnabled' 'false'
    if (-not $danielReady) { $iniContent = Set-IniValue $iniContent 'Upscalers' 'Dx12Upscaler' 'fsr_rr' }
}

if ($needReShade -and $reshadeStatus -like 'installed*') {
    # Verified DLSS5-Feeder + ReShade profile (Mochi on D3D11/D3D12 with feeder motion vectors)
    foreach ($u in @(
        @('Upscalers','Dx12Upscaler','ffx'), @('DlssNr','Enabled','true'), @('DlssNr','MochiMotionWithoutDepth','true'),
        @('DlssNr','MochiD3D12Passthrough','true'), @('DlssNr','MochiPlacement','before'), @('DlssNr','ScanExposure','false'),
        @('DlssNr','RunBeforeSR','false'), @('DlssNr','AmdUseGameExposure','0'), @('Spoofing','Dxgi','true'),
        @('Spoofing','SpoofedGPUName','NVIDIA GeForce RTX 3090'), @('Spoofing','SpoofedVendorId','0x10de'), @('Spoofing','SpoofedDeviceId','0x2204'),
        @('Spoofing','StreamlineSpoofing','false'), @('Inputs','EnableDlssInputs','auto'), @('Inputs','EnableXeSSInputs','false'),
        @('Inputs','EnableFsr2Inputs','false'), @('Inputs','EnableFsr3Inputs','false'), @('Inputs','EnableFfxInputs','false'),
        @('Hooks','HookOriginalNvngxOnly','auto'), @('Hooks','EarlyHooking','true'), @('Menu','OverlayMenu','true'),
        @('Menu','ShortcutKey','0x2D'), @('Hotfix','PreferFirstDedicatedGpu','true'))) {
        $iniContent = Set-IniValue $iniContent $u[0] $u[1] $u[2]
    }
}

$iniContent = Set-IniValue $iniContent 'DlssNr' 'AmdInterleave' '0'
if (-not ($needReShade -and $reshadeStatus -like 'installed*')) {
    $iniContent = Set-IniValue $iniContent 'Spoofing' 'Dxgi' $(if ($isREEngine) { 'auto' } else { 'true' })
}
[IO.File]::WriteAllText($iniDest, $iniContent, (New-Object System.Text.UTF8Encoding($false)))

Write-Host "OptiScaler.ini tuned for RDNA $rdnaGen (NrBackend=$effectiveBackend)."
Write-Host ("Summary: Proxy={0} | ReShade/Feeder={1} | Mochi={2} [{3}] | Lmxxf={4} | Daniel060={5} | Daniel080={6} | Daniel090={7} | ANR-FG={8}" -f `
    $proxyName, $reshadeStatus, $mochiReady, ($mochiWeightsPresent -join ','),
    (Test-Path -LiteralPath (Join-Path $game 'LmxxfNrRuntime.dll')), $daniel060Ready, $daniel080Ready, $daniel090Ready, $anrFgInstalled)
Write-Host "Instalado em: $game"
Write-Host "Backup em: $backup"

# Re-write the manifest with the final record list (includes ini edits)
$iniRec = $records | Where-Object { $_.File -eq 'OptiScaler.ini' } | Select-Object -First 1
if ($iniRec) { $iniRec.InstalledSHA256 = (Get-FileHash -LiteralPath $iniDest).Hash }
$records.Add([pscustomobject]@{File='optiscaler.env';Existed=$false;InstalledSHA256=(Get-FileHash -LiteralPath (Join-Path $game 'optiscaler.env')).Hash})
$records | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath (Join-Path $backup 'manifest.json')

if (Test-Path $tempDir) { Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
Write-Host 'AMD-NR runtime configured successfully from remote sources.'

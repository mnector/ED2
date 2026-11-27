# Shared helpers for ED2 setup scripts (dot-sourced by Setup.Install.ps1)

function Get-AmdnrVersionSortKey([string]$Name) {
    $verPart = ($Name -replace '^AMDNR-v', '') -replace '[^0-9]+', '.'
    $nums = @($verPart.Split('.', [StringSplitOptions]::RemoveEmptyEntries) | ForEach-Object { [int]$_ })
    while ($nums.Count -lt 6) { $nums += 0 }
    return ('{0:D4}.{1:D4}.{2:D4}.{3:D4}.{4:D4}.{5:D4}' -f $nums[0], $nums[1], $nums[2], $nums[3], $nums[4], $nums[5])
}

function Get-LatestLocalAmdnrDirs([string]$Root) {
    @(Get-ChildItem -Path $Root -Filter 'AMDNR-v*' -Directory -ErrorAction SilentlyContinue |
        Sort-Object { Get-AmdnrVersionSortKey $_.Name } -Descending)
}

# True when the game ships its own DLSS / FSR / XeSS runtime (ReShade + DLSS5-Feeder are then unnecessary).
function Test-GameHasNativeUpscaler([string]$GamePath) {
    $names = @('nvngx_dlss.dll','nvngx_dlssd.dll','sl.interposer.dll','sl.dlss.dll','amd_fidelityfx_dx12.dll','amd_fidelityfx_vk.dll',
               'amd_fidelityfx_upscaler_dx12.dll','ffx_fsr2_api_dx12_x64.dll','ffx_fsr2_x64.dll','ffx_fsr3upscaler_x64.dll','libxess.dll')
    $skip = '\\(backup-[^\\]*|AMDNR-NeuralHub-[^\\]*|OptiScaler|dlssnr-amd|reshade-shaders|FSR4Fast|model-tools|Licenses|AMDNR-ModelB)(\\|$)'
    $feederHere = Test-Path -LiteralPath (Join-Path $GamePath 'dlss5-feed.addon64') -PathType Leaf
    $found = Get-ChildItem -LiteralPath $GamePath -Recurse -Depth 4 -File -ErrorAction SilentlyContinue |
        Where-Object { $names -contains $_.Name.ToLowerInvariant() -and $_.FullName.Substring($GamePath.Length) -notmatch $skip }
    foreach ($f in $found) {
        if ($feederHere -and $f.DirectoryName.TrimEnd('\') -ieq $GamePath.TrimEnd('\') -and $f.Name -ieq 'nvngx_dlss.dll') { continue }
        return $true
    }
    return $false
}

function Get-NewestFeederZip([string[]]$Dirs) {
    $zips = foreach ($d in $Dirs) {
        if ($d -and (Test-Path -LiteralPath $d -PathType Container)) {
            Get-ChildItem -LiteralPath $d -Filter 'DLSS5-Feeder-*.zip' -File -ErrorAction SilentlyContinue
        }
    }
    $zips | Sort-Object {
        if ($_.Name -match '(\d+\.\d+\.\d+)') { [version]$Matches[1] } else { [version]'0.0.0' }
    }, { if ($_.Name -match 'beta|rc|alpha') { 0 } else { 1 } } -Descending | Select-Object -First 1
}

if (-not ('Ed2Lzms' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
public static class Ed2Lzms {
    [DllImport("Cabinet.dll")] static extern bool CreateDecompressor(uint alg, IntPtr alloc, out IntPtr h);
    [DllImport("Cabinet.dll")] static extern bool Decompress(IntPtr h, byte[] src, UIntPtr srcSize, byte[] dst, UIntPtr dstSize, out UIntPtr dataSize);
    [DllImport("Cabinet.dll")] static extern bool CloseDecompressor(IntPtr h);
    public static byte[] Lzms(byte[] src) {
        IntPtr h;
        if (!CreateDecompressor(5, IntPtr.Zero, out h)) return null;
        UIntPtr n;
        Decompress(h, src, (UIntPtr)(ulong)src.Length, null, UIntPtr.Zero, out n);
        if (n == UIntPtr.Zero) { CloseDecompressor(h); return null; }
        byte[] d = new byte[(long)(ulong)n];
        UIntPtr a;
        bool ok = Decompress(h, src, (UIntPtr)(ulong)src.Length, d, n, out a);
        CloseDecompressor(h);
        return ok ? d : null;
    }
    // Finds (pointer,length) slices in .rdata that hold LZMS-compressed PE files (Rust include_bytes payloads).
    public static List<byte[]> ScanExe(string exe) {
        byte[] data = File.ReadAllBytes(exe);
        var res = new List<byte[]>();
        int pe = BitConverter.ToInt32(data, 0x3C);
        int nsec = BitConverter.ToUInt16(data, pe + 6);
        int opt = BitConverter.ToUInt16(data, pe + 20);
        ulong imageBase = BitConverter.ToUInt64(data, pe + 24 + 24);
        int so = pe + 24 + opt;
        uint[] va = new uint[nsec], vsz = new uint[nsec], rptr = new uint[nsec], rsz = new uint[nsec];
        int rd = -1;
        for (int i = 0; i < nsec; i++) {
            int s = so + i * 40;
            vsz[i] = BitConverter.ToUInt32(data, s + 8); va[i] = BitConverter.ToUInt32(data, s + 12);
            rsz[i] = BitConverter.ToUInt32(data, s + 16); rptr[i] = BitConverter.ToUInt32(data, s + 20);
            if (System.Text.Encoding.ASCII.GetString(data, s, 6) == ".rdata") rd = i;
        }
        if (rd < 0) return res;
        long end = (long)rptr[rd] + rsz[rd] - 16;
        for (long o = rptr[rd]; o < end; o += 8) {
            ulong ptr = BitConverter.ToUInt64(data, (int)o);
            ulong len = BitConverter.ToUInt64(data, (int)o + 8);
            if (ptr < imageBase || len < 400000 || len > 200000000) continue;
            ulong rva = ptr - imageBase;
            if (rva < va[rd] || rva >= (ulong)va[rd] + rsz[rd]) continue;
            long off = (long)(rva - va[rd]) + rptr[rd];
            if (off + (long)len > data.Length) continue;
            if (data[off] != 0x0A || data[off + 1] != 0x51 || data[off + 2] != 0xE5 || data[off + 3] != 0xC0) continue;
            byte[] slice = new byte[(long)len];
            Array.Copy(data, off, slice, 0, (long)len);
            byte[] dec = Lzms(slice);
            if (dec != null && dec.Length > 2 && dec[0] == 0x4D && dec[1] == 0x5A) res.Add(dec);
        }
        return res;
    }
}
'@
}

# Extracts neuralhub_host.dll / nh_fsr_*.dll from the official danielblnc NeuralHub_v*_setup.exe WITHOUT running the installer.
function Extract-NeuralHubFromSetup([string]$SetupExe, [string]$OutDir) {
    $sevenZip = (Get-Command 7z.exe -ErrorAction SilentlyContinue).Source
    if (-not $sevenZip) { foreach ($p in 'C:\Program Files\7-Zip\7z.exe','C:\Program Files (x86)\7-Zip\7z.exe') { if (Test-Path $p) { $sevenZip = $p; break } } }
    if (-not $sevenZip) { throw '7-Zip (7z.exe) is required to unpack the NeuralHub setup without running it.' }
    $tmp = Join-Path $env:TEMP ('ed2_nh_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        & $sevenZip x -y "-o$tmp" $SetupExe | Out-Null
        $exe = Get-ChildItem -LiteralPath $tmp -Filter 'neuralhub.exe' -Recurse -File | Select-Object -First 1
        if (-not $exe) { throw 'neuralhub.exe not found inside the setup package.' }
        $latin1 = [Text.Encoding]::GetEncoding(28591)
        New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
        $got = @()
        foreach ($bytes in [Ed2Lzms]::ScanExe($exe.FullName)) {
            $text = $latin1.GetString($bytes)
            $name = if ($text.Contains('NeuralHub_HostStart')) { 'neuralhub_host.dll' }
                    elseif ($text -match '(?i)framegeneration') { 'nh_fsr_framegeneration_dx12.dll' }
                    elseif ($text -match '(?i)upscaler') { 'nh_fsr_upscaler_dx12.dll' }
                    else { $null }
            if ($name -and ($got -notcontains $name)) {
                [IO.File]::WriteAllBytes((Join-Path $OutDir $name), $bytes)
                $got += $name
            }
        }
        if ($got -notcontains 'neuralhub_host.dll') { throw 'neuralhub_host.dll payload not found in neuralhub.exe.' }
        return $got
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

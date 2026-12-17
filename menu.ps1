#requires -Version 5.1
<#
.SYNOPSIS
    Загрузчик и меню управления AeroCode Lab 1.5.1 Patcher.
    Загружается на GitHub вместе с app.enc и version.txt.
#>

$ErrorActionPreference = "Continue"

# ===================== НАСТРОЙКИ =====================
$GitHubUser   = "22215-cm"
$GitHubRepo   = "aerocode-patcher"
$Branch       = "main"
$LocalVersion = "1.2.0"
$WorkDir      = Join-Path $env:USERPROFILE "AeroCodeLab-Patcher"
# =====================================================

# Включаем TLS 1.2 (обязательно для PowerShell 5.1 при работе с GitHub / python.org)
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch { }

try {
    [Console]::InputEncoding  = New-Object System.Text.UTF8Encoding($false)
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
} catch { }

try {
    Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
} catch {
    Write-Host "[!] Не удалось загрузить сборки System.IO.Compression: $($_.Exception.Message)" -ForegroundColor Red
}

$BaseRawUrl = "https://raw.githubusercontent.com/$GitHubUser/$GitHubRepo/$Branch"

function ConvertFrom-SecureStringToPlainText {
    param([Security.SecureString]$SecureString)
    if ($null -eq $SecureString) {
        return ""
    }
    $bstr = [IntPtr]::Zero
    try {
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureString)
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        if ($bstr -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
    }
}

function Refresh-SessionPath {
    try {
        $machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
        $userPath    = [Environment]::GetEnvironmentVariable("Path", "User")
        $parts = @()
        if ($machinePath) { $parts += $machinePath.TrimEnd(';') }
        if ($userPath)    { $parts += $userPath.TrimEnd(';') }
        if ($parts.Count -gt 0) {
            $env:Path = ($parts -join ';')
        }
    } catch { }
}

function Test-IsAdmin {
    try {
        $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Download-File {
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Destination,
        [string]$AcceptHeader = ""
    )
    $wc = New-Object System.Net.WebClient
    try {
        $wc.Headers.Add("User-Agent", "AeroCodeLab-Patcher-Loader/1.2")
        if (-not [string]::IsNullOrWhiteSpace($AcceptHeader)) {
            $wc.Headers.Add("Accept", $AcceptHeader)
        }
        $wc.DownloadFile($Url, $Destination)
    } finally {
        try { $wc.Dispose() } catch { }
    }
}

function Get-EffectiveLocalVersion {
    $verFile = Join-Path $WorkDir "version.txt"
    if (Test-Path -LiteralPath $verFile -PathType Leaf) {
        try {
            $lines = @([System.IO.File]::ReadAllLines($verFile, [System.Text.Encoding]::UTF8) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($lines.Count -gt 0) {
                return $lines[0].Trim()
            }
        } catch { }
    }
    return $LocalVersion
}

function Compare-VersionStrings {
    param(
        [string]$RemoteVer,
        [string]$CurrentVer
    )
    if ([string]::IsNullOrWhiteSpace($RemoteVer) -or [string]::IsNullOrWhiteSpace($CurrentVer)) {
        return $false
    }
    try {
        $rv = [version]($RemoteVer.Trim() -replace '^v', '')
        $cv = [version]($CurrentVer.Trim() -replace '^v', '')
        return ($rv -gt $cv)
    } catch {
        return ($RemoteVer.Trim() -ne $CurrentVer.Trim())
    }
}

function Get-RemoteVersionInfo {
    param([int]$TimeoutMs = 3000)

    $currentVer = Get-EffectiveLocalVersion
    $result = [PSCustomObject]@{
        Checked        = $false
        LocalVersion   = $currentVer
        RemoteVersion  = $null
        UpdateAvailable = $false
        Changelog      = @()
    }

    $resp   = $null
    $stream = $null
    $reader = $null
    try {
        $url = "$BaseRawUrl/version.txt?t=$([DateTime]::UtcNow.Ticks)"
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Method           = "GET"
        $req.UserAgent        = "AeroCodeLab-Patcher-Loader/1.2"
        $req.Timeout          = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs

        $resp   = $req.GetResponse()
        $stream = $resp.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        $text   = $reader.ReadToEnd()

        if (-not [string]::IsNullOrWhiteSpace($text)) {
            $lines = @($text -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
            if ($lines.Count -gt 0) {
                $remoteVer = $lines[0].TrimStart([char]0xFEFF)
                $changes   = if ($lines.Count -gt 1) { @($lines[1..($lines.Count - 1)]) } else { @() }
                $result.Checked         = $true
                $result.RemoteVersion   = $remoteVer
                $result.Changelog       = $changes
                $result.UpdateAvailable = Compare-VersionStrings -RemoteVer $remoteVer -CurrentVer $currentVer
            }
        }
    } catch {
        # Тихий фоллбэк: не тормозим меню при отсутствии сети или version.txt
    } finally {
        if ($null -ne $reader) { try { $reader.Dispose() } catch { } }
        if ($null -ne $stream) { try { $stream.Dispose() } catch { } }
        if ($null -ne $resp)   { try { $resp.Close() }     catch { } }
    }

    return $result
}

function Find-AeroCodeLabQuick {
    $candidates = New-Object System.Collections.Generic.List[string]

    # 1. Быстрые стандартные пути на всех локальных фиксированных дисках (< 10 мс)
    $drives = @()
    try {
        $drives = @([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq [System.IO.DriveType]::Fixed -and $_.IsReady } | ForEach-Object { $_.RootDirectory.FullName })
    } catch { }
    if ($drives.Count -eq 0) { $drives = @("C:\") }

    foreach ($drv in $drives) {
        foreach ($rel in @(
            "AeroCode Lab",
            "AeroCodeLab",
            "Program Files\AeroCode Lab",
            "Program Files\AeroCodeLab",
            "Program Files (x86)\AeroCode Lab",
            "Program Files (x86)\AeroCodeLab"
        )) {
            $candidates.Add((Join-Path $drv $rel))
        }
    }

    # 2. Пользовательские пути
    if ($env:LOCALAPPDATA) {
        $candidates.Add((Join-Path $env:LOCALAPPDATA "Programs\AeroCode Lab"))
        $candidates.Add((Join-Path $env:LOCALAPPDATA "Programs\AeroCodeLab"))
        $candidates.Add((Join-Path $env:LOCALAPPDATA "AeroCode Lab"))
        $candidates.Add((Join-Path $env:LOCALAPPDATA "AeroCodeLab"))
    }
    if ($env:USERPROFILE) {
        $candidates.Add((Join-Path $env:USERPROFILE "Desktop\AeroCode Lab"))
        $candidates.Add((Join-Path $env:USERPROFILE "Desktop\AeroCodeLab"))
    }

    foreach ($cand in $candidates) {
        if ([string]::IsNullOrWhiteSpace($cand)) { continue }
        $dir = $cand.Trim().Trim('"')
        $exe = Join-Path $dir "AeroCodeLab.exe"
        if (Test-Path -LiteralPath $exe -PathType Leaf) {
            try {
                return (Resolve-Path -LiteralPath $dir -ErrorAction Stop).ProviderPath
            } catch {
                return $dir
            }
        }
    }

    # 3. Реестр Windows (Uninstall) — только если стандартные пути не нашли
    $regCandidates = New-Object System.Collections.Generic.List[string]
    $regRoots = @(
        "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall",
        "HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall",
        "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"
    )
    foreach ($root in $regRoots) {
        if (Test-Path -LiteralPath $root) {
            $subKeys = @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)
            foreach ($sk in $subKeys) {
                $props = Get-ItemProperty -LiteralPath $sk.PSPath -ErrorAction SilentlyContinue
                if ($null -eq $props) { continue }
                $dn = if ($props.PSObject.Properties["DisplayName"])     { [string]$props.DisplayName }     else { "" }
                $il = if ($props.PSObject.Properties["InstallLocation"]) { [string]$props.InstallLocation } else { "" }
                $di = if ($props.PSObject.Properties["DisplayIcon"])     { [string]$props.DisplayIcon }     else { "" }
                if (("$($sk.PSChildName) $dn $il $di") -match '(?i)aerocode') {
                    if ($il) { $regCandidates.Add($il.Trim().Trim('"')) }
                    if ($di) {
                        $iconClean = ($di.Trim().Trim('"') -replace ',\s*-?\d+$', '').Trim().Trim('"')
                        if ($iconClean) {
                            $regCandidates.Add($iconClean)
                            try { $regCandidates.Add((Split-Path -Parent $iconClean)) } catch { }
                        }
                    }
                }
            }
        }
    }

    foreach ($cand in $regCandidates) {
        if ([string]::IsNullOrWhiteSpace($cand)) { continue }
        $dir = $cand.Trim().Trim('"')
        if ((Test-Path -LiteralPath $dir -PathType Leaf) -and ([System.IO.Path]::GetFileName($dir) -ieq "AeroCodeLab.exe")) {
            $dir = Split-Path -Parent $dir
        }
        $exe = Join-Path $dir "AeroCodeLab.exe"
        if (Test-Path -LiteralPath $exe -PathType Leaf) {
            try {
                return (Resolve-Path -LiteralPath $dir -ErrorAction Stop).ProviderPath
            } catch {
                return $dir
            }
        }
    }

    return $null
}

function Format-NativeArg {
    param([string]$Arg)
    if ($null -eq $Arg) { return '""' }
    if ($Arg -eq "" -or $Arg -match '[\s"]') {
        return '"' + ($Arg -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
    }
    return $Arg
}

function Invoke-ProcessCapture {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutMs = 5000
    )
    $proc = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName               = $FilePath
        $psi.Arguments              = (@($Arguments) | ForEach-Object { Format-NativeArg $_ }) -join ' '
        $psi.UseShellExecute        = $false
        $psi.CreateNoWindow         = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError  = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        if (-not $proc.Start()) {
            return $null
        }

        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()

        if (-not $proc.WaitForExit($TimeoutMs)) {
            try { $proc.Kill() } catch { }
            return $null
        }

        $stdout = ""
        $stderr = ""
        try { $stdout = $stdoutTask.GetAwaiter().GetResult() } catch { }
        try { $stderr = $stderrTask.GetAwaiter().GetResult() } catch { }

        return [PSCustomObject]@{
            ExitCode = $proc.ExitCode
            StdOut   = $stdout
            StdErr   = $stderr
        }
    } catch {
        return $null
    } finally {
        if ($null -ne $proc) {
            try { $proc.Dispose() } catch { }
        }
    }
}

function Resolve-ExecutablePath {
    param([string]$Exe)
    if ([string]::IsNullOrWhiteSpace($Exe)) {
        return $null
    }
    $trimmed = $Exe.Trim().Trim('"')
    if (Test-Path -LiteralPath $trimmed -PathType Leaf) {
        try {
            return (Resolve-Path -LiteralPath $trimmed -ErrorAction Stop).ProviderPath
        } catch {
            return $trimmed
        }
    }
    try {
        $cmdInfo = Get-Command -Name $trimmed -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $cmdInfo -and $cmdInfo.Source) {
            return $cmdInfo.Source
        }
    } catch { }
    return $null
}

function Test-PythonCandidate {
    param(
        [Parameter(Mandatory)][string]$Exe,
        [string[]]$PrefixArgs = @()
    )

    $resolvedExe = Resolve-ExecutablePath -Exe $Exe
    if ([string]::IsNullOrWhiteSpace($resolvedExe)) {
        return $null
    }

    # Без двойных кавычек внутри кода, чтобы исключить искажение аргументов в PowerShell 5.1
    $probeCode = "import sys, struct; print(str(sys.version_info[0])+'.'+str(sys.version_info[1])+'.'+str(sys.version_info[2])+'|'+str(struct.calcsize('P')*8)+'|'+sys.executable)"
    $allArgs = @()
    if (@($PrefixArgs).Count -gt 0) {
        $allArgs += @($PrefixArgs)
    }
    $allArgs += @("-c", $probeCode)

    $res = Invoke-ProcessCapture -FilePath $resolvedExe -Arguments $allArgs -TimeoutMs 5000
    if ($null -eq $res -or $res.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($res.StdOut)) {
        return $null
    }

    $lines = @($res.StdOut -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($lines.Count -eq 0) {
        return $null
    }

    $line = $lines[0].Trim()
    if ($line -match '^(\d+\.\d+\.\d+)\|(\d+)\|(.+)$') {
        $ver      = $Matches[1]
        $bits     = [int]$Matches[2]
        $realPath = $Matches[3].Trim()

        $launchExe  = $resolvedExe
        $launchArgs = @($PrefixArgs)
        if ($realPath -and (Test-Path -LiteralPath $realPath -PathType Leaf) -and ($realPath -notmatch '(?i)\\Program Files\\WindowsApps\\')) {
            $launchExe  = $realPath
            $launchArgs = @()
        }

        return [PSCustomObject]@{
            Exe        = $resolvedExe
            PrefixArgs = @($PrefixArgs)
            LaunchExe  = $launchExe
            LaunchArgs = @($launchArgs)
            Version    = $ver
            Bits       = $bits
            RealPath   = $realPath
            Is314x64   = ($ver -like "3.14.*" -and $bits -eq 64)
        }
    }

    return $null
}

function Find-Python314 {
    $candidates = New-Object System.Collections.Generic.List[object]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    $addCandidate = {
        param([string]$ExePath, [string[]]$ArgList)
        if ([string]::IsNullOrWhiteSpace($ExePath)) { return }
        $cleanExe = $ExePath.Trim().Trim('"')
        $key = $cleanExe + "|" + ((@($ArgList)) -join " ")
        if ($seen.Add($key)) {
            $candidates.Add([PSCustomObject]@{ Exe = $cleanExe; Args = @($ArgList) })
        }
    }

    # 1. py launcher (-3.14) и список всех интерпретаторов из py -0p
    & $addCandidate "py" @("-3.14")

    $pyLauncher = Resolve-ExecutablePath -Exe "py"
    if ($pyLauncher) {
        $pyList = Invoke-ProcessCapture -FilePath $pyLauncher -Arguments @("-0p") -TimeoutMs 5000
        if ($null -ne $pyList -and $pyList.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($pyList.StdOut)) {
            $pyLines = @($pyList.StdOut -split "`r?`n")
            foreach ($pl in $pyLines) {
                if ($pl -match '3\.14' -and $pl -match '([A-Za-z]:\\[^\r\n]+?python(?:\d+(?:\.\d+)?)?\.exe)\s*$') {
                    & $addCandidate $Matches[1].Trim() @()
                }
            }
            foreach ($pl in $pyLines) {
                if ($pl -match '([A-Za-z]:\\[^\r\n]+?python(?:\d+(?:\.\d+)?)?\.exe)\s*$') {
                    & $addCandidate $Matches[1].Trim() @()
                }
            }
        }
    }

    # 2. Реестр Windows (PythonCore 3.14 и остальные версии)
    $regRoots = @(
        "HKCU:\Software\Python\PythonCore",
        "HKLM:\Software\Python\PythonCore",
        "HKLM:\Software\WOW6432Node\Python\PythonCore"
    )
    $reg314   = @()
    $regOther = @()
    foreach ($root in $regRoots) {
        if (Test-Path -LiteralPath $root) {
            $subKeys = @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)
            foreach ($sk in $subKeys) {
                $ip = Join-Path $sk.PSPath "InstallPath"
                if (Test-Path -LiteralPath $ip) {
                    $props = Get-ItemProperty -LiteralPath $ip -ErrorAction SilentlyContinue
                    if ($null -ne $props) {
                        $exeCandidates = @()
                        if ($props.PSObject.Properties["ExecutablePath"] -and $props.ExecutablePath) {
                            $exeCandidates += $props.ExecutablePath
                        }
                        if ($props.PSObject.Properties["(default)"] -and $props.'(default)') {
                            $exeCandidates += (Join-Path $props.'(default)' "python.exe")
                        }
                        foreach ($ec in $exeCandidates) {
                            if ($sk.PSChildName -like "3.14*") {
                                $reg314 += $ec
                            } else {
                                $regOther += $ec
                            }
                        }
                    }
                }
            }
        }
    }
    foreach ($p in $reg314)   { & $addCandidate $p @() }

    # 3. Стандартные директории установки Python 3.14
    & $addCandidate (Join-Path $env:LOCALAPPDATA "Programs\Python\Python314\python.exe") @()
    & $addCandidate (Join-Path $env:ProgramFiles "Python314\python.exe") @()
    & $addCandidate "C:\Python314\python.exe" @()

    foreach ($baseDir in @((Join-Path $env:LOCALAPPDATA "Programs\Python"), $env:ProgramFiles, "C:\")) {
        if ($baseDir -and (Test-Path -LiteralPath $baseDir -PathType Container)) {
            $dirs = @(Get-ChildItem -LiteralPath $baseDir -Filter "Python314*" -Directory -ErrorAction SilentlyContinue)
            foreach ($d in $dirs) {
                & $addCandidate (Join-Path $d.FullName "python.exe") @()
            }
        }
    }

    # 4. PATH через where.exe (включая WindowsApps — отсеиваем не по имени, а реальным запуском)
    $whereExe = Resolve-ExecutablePath -Exe "where.exe"
    if ($whereExe) {
        foreach ($cmdName in @("python3.14", "python", "python3")) {
            $wRes = Invoke-ProcessCapture -FilePath $whereExe -Arguments @($cmdName) -TimeoutMs 5000
            if ($null -ne $wRes -and $wRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($wRes.StdOut)) {
                foreach ($wl in @($wRes.StdOut -split "`r?`n")) {
                    if (-not [string]::IsNullOrWhiteSpace($wl)) {
                        & $addCandidate $wl.Trim() @()
                    }
                }
            }
        }
    }

    # 5. Прямые имена команд, WindowsApps и прочие версии из реестра
    & $addCandidate "python3.14" @()
    & $addCandidate "python" @()
    & $addCandidate "python3" @()
    & $addCandidate (Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps\python3.14.exe") @()
    & $addCandidate (Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps\python.exe") @()
    & $addCandidate (Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps\python3.exe") @()
    foreach ($p in $regOther) { & $addCandidate $p @() }

    $otherPython = $null
    foreach ($c in $candidates) {
        $res = Test-PythonCandidate -Exe $c.Exe -PrefixArgs $c.Args
        if ($null -ne $res) {
            if ($res.Is314x64) {
                return [PSCustomObject]@{ Found = $true; Info = $res; Other = $null }
            }
            if ($null -eq $otherPython) {
                $otherPython = $res
            }
        }
    }

    return [PSCustomObject]@{ Found = $false; Info = $null; Other = $otherPython }
}

function Get-LatestPython314InstallerUrl {
    $fallbackUrl = "https://www.python.org/ftp/python/3.14.0/python-3.14.0-amd64.exe"
    $wc = New-Object System.Net.WebClient
    try {
        $wc.Headers.Add("User-Agent", "AeroCodeLab-Patcher-Loader/1.2")
        $html = $wc.DownloadString("https://www.python.org/ftp/python/")
        $regexMatches = [regex]::Matches($html, 'href="3\.14\.(\d+)/"')
        if ($regexMatches.Count -gt 0) {
            $patches = @()
            foreach ($m in $regexMatches) {
                $patches += [int]$m.Groups[1].Value
            }
            $sorted = @($patches | Sort-Object -Descending -Unique)
            foreach ($p in $sorted) {
                $ver = "3.14.$p"
                $url = "https://www.python.org/ftp/python/$ver/python-$ver-amd64.exe"
                try {
                    $req = [System.Net.HttpWebRequest]::Create($url)
                    $req.Method = "HEAD"
                    $req.Timeout = 8000
                    $resp = $req.GetResponse()
                    try { $resp.Close() } catch { }
                    return $url
                } catch {
                    continue
                }
            }
        }
    } catch { } finally {
        try { $wc.Dispose() } catch { }
    }
    return $fallbackUrl
}

function Install-Python314 {
    $installerPath = Join-Path ([IO.Path]::GetTempPath()) ("python314_setup_" + [Guid]::NewGuid().ToString("N") + ".exe")
    $downloaded = $false

    try {
        # 1. Сначала пробуем скачать python_setup.exe из этого же GitHub-репозитория
        $repoInstallerUrl = "$BaseRawUrl/python_setup.exe"
        Write-Host "[i] Пробую скачать python_setup.exe из репозитория..." -ForegroundColor Cyan
        try {
            Download-File -Url $repoInstallerUrl -Destination $installerPath
            if ((Test-Path -LiteralPath $installerPath) -and ((Get-Item -LiteralPath $installerPath).Length -gt 1048576)) {
                $downloaded = $true
                Write-Host "[+] Скачан python_setup.exe из репозитория." -ForegroundColor Green
            }
        } catch {
            Write-Host "[i] В репозитории нет python_setup.exe — скачиваю официальный установщик Python 3.14 (64-bit) с python.org..." -ForegroundColor Yellow
        }

        # 2. Если в репо нет — скачиваем официальный установщик Python 3.14 (64-bit) с python.org
        if (-not $downloaded) {
            $officialUrl = Get-LatestPython314InstallerUrl
            Write-Host "[i] Загрузка: $officialUrl" -ForegroundColor Cyan
            Download-File -Url $officialUrl -Destination $installerPath
            $downloaded = $true
        }

        Write-Host "[i] Тихая установка Python 3.14 (PrependPath=1 Include_pip=1)... Подождите 1–2 минуты." -ForegroundColor Cyan
        $proc = Start-Process -FilePath $installerPath `
            -ArgumentList "/quiet", "InstallAllUsers=0", "PrependPath=1", "Include_pip=1", "Include_launcher=1" `
            -Wait -PassThru -ErrorAction Stop

        if ($proc.ExitCode -ne 0) {
            Write-Host "[!] Установщик Python завершился с кодом $($proc.ExitCode)." -ForegroundColor Red
            return $false
        }

        Refresh-SessionPath
        $check = Find-Python314
        if ($check.Found) {
            Write-Host "[+] Python $($check.Info.Version) ($($check.Info.Bits)-bit) успешно установлен!" -ForegroundColor Green
            return $true
        } else {
            Write-Host "[!] Установка завершена, но Python 3.14 не найден в PATH. Попробуйте перезапустить PowerShell." -ForegroundColor Yellow
            return $false
        }
    } catch {
        Write-Host "[!] Ошибка при загрузке или установке Python 3.14: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    } finally {
        if (Test-Path -LiteralPath $installerPath) {
            Remove-Item -LiteralPath $installerPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Expand-EncryptedApp {
    param(
        [Parameter(Mandatory)][string]$EncPath,
        [Parameter(Mandatory)][string]$Password,
        [Parameter(Mandatory)][string]$DestinationDir
    )

    if (-not (Test-Path -LiteralPath $EncPath -PathType Leaf)) {
        Write-Host "[!] Файл архива не найден: $EncPath" -ForegroundColor Red
        return $false
    }

    $fileInfo = Get-Item -LiteralPath $EncPath -ErrorAction SilentlyContinue
    if ($null -eq $fileInfo -or $fileInfo.Length -le 32) {
        Write-Host "[!] Файл app.enc повреждён или слишком мал." -ForegroundColor Red
        return $false
    }

    $stamp   = [Guid]::NewGuid().ToString("N")
    $tempZip = Join-Path ([IO.Path]::GetTempPath()) "aerocode_app_$stamp.zip"

    $inFs          = $null
    $outFs         = $null
    $cryptoStr     = $null
    $aes           = $null
    $decryptor     = $null
    $kdf           = $null
    $zipCheck      = $null
    $archive       = $null
    $key           = $null
    $passwordBytes = $null

    try {
        Write-Host "[i] Расшифровка архива..." -ForegroundColor Cyan
        $inFs = New-Object System.IO.FileStream($EncPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)

        $salt = New-Object byte[] 16
        $iv   = New-Object byte[] 16
        $r1 = $inFs.Read($salt, 0, 16)
        $r2 = $inFs.Read($iv, 0, 16)
        if ($r1 -ne 16 -or $r2 -ne 16) {
            Write-Host "[!] Неверный формат файла app.enc." -ForegroundColor Red
            return $false
        }

        $passwordBytes = [System.Text.Encoding]::UTF8.GetBytes($Password)
        $kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($passwordBytes, $salt, 100000)
        $key = $kdf.GetBytes(32)

        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.KeySize   = 256
        $aes.BlockSize = 128
        $aes.Mode      = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding   = [System.Security.Cryptography.PaddingMode]::PKCS7
        $aes.Key       = $key
        $aes.IV        = $iv

        $decryptor = $aes.CreateDecryptor()
        $outFs     = New-Object System.IO.FileStream($tempZip, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $cryptoStr = New-Object System.Security.Cryptography.CryptoStream($inFs, $decryptor, [System.Security.Cryptography.CryptoStreamMode]::Read)

        try {
            $cryptoStr.CopyTo($outFs)
        } catch [System.Security.Cryptography.CryptographicException] {
            Write-Host "[!] Неверный пароль или повреждённый файл app.enc." -ForegroundColor Red
            return $false
        }

        try { $cryptoStr.Dispose() } catch { }
        $cryptoStr = $null
        try { $outFs.Dispose() } catch { }
        $outFs = $null
        try { $inFs.Dispose() } catch { }
        $inFs = $null

        # Дополнительная проверка сигнатуры ZIP (PK\x03\x04) на случай совпадения PKCS7-паддинга
        $sig = New-Object byte[] 4
        $zipCheck = New-Object System.IO.FileStream($tempZip, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $readSig = $zipCheck.Read($sig, 0, 4)
        try { $zipCheck.Dispose() } catch { }
        $zipCheck = $null

        if ($readSig -ne 4 -or $sig[0] -ne 0x50 -or $sig[1] -ne 0x4B -or $sig[2] -ne 0x03 -or $sig[3] -ne 0x04) {
            Write-Host "[!] Неверный пароль (расшифрованные данные не являются ZIP-архивом)." -ForegroundColor Red
            return $false
        }

        if (-not (Test-Path -LiteralPath $DestinationDir)) {
            New-Item -ItemType Directory -Path $DestinationDir -Force -ErrorAction Stop | Out-Null
        }

        # Распаковываем с перезаписью существующих файлов
        $archive = [System.IO.Compression.ZipFile]::OpenRead($tempZip)
        foreach ($entry in $archive.Entries) {
            if ([string]::IsNullOrEmpty($entry.Name)) { continue }
            $destPath = Join-Path $DestinationDir $entry.FullName
            $destDir  = Split-Path -Parent $destPath
            if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
                New-Item -ItemType Directory -Path $destDir -Force -ErrorAction Stop | Out-Null
            }
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destPath, $true)
        }
        try { $archive.Dispose() } catch { }
        $archive = $null

        return $true
    } catch {
        Write-Host "[!] Ошибка при расшифровке или распаковке: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    } finally {
        if ($null -ne $key)           { try { [Array]::Clear($key, 0, $key.Length) } catch { } }
        if ($null -ne $passwordBytes) { try { [Array]::Clear($passwordBytes, 0, $passwordBytes.Length) } catch { } }

        # Критично: в .NET 4.x CryptoStream.Dispose() может повторно бросить CryptographicException
        if ($null -ne $archive)   { try { $archive.Dispose() }   catch { } }
        if ($null -ne $zipCheck)  { try { $zipCheck.Dispose() }  catch { } }
        if ($null -ne $cryptoStr) { try { $cryptoStr.Dispose() } catch { } }
        if ($null -ne $outFs)     { try { $outFs.Dispose() }     catch { } }
        if ($null -ne $inFs)      { try { $inFs.Dispose() }      catch { } }
        if ($null -ne $decryptor) { try { $decryptor.Dispose() } catch { } }
        if ($null -ne $aes)       { try { $aes.Dispose() }       catch { } }
        if ($null -ne $kdf)       { try { $kdf.Dispose() }       catch { } }

        if (Test-Path -LiteralPath $tempZip) {
            Remove-Item -LiteralPath $tempZip -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-PatcherFromEncrypted {
    param(
        [Parameter(Mandatory)][string]$EncPath,
        [Parameter(Mandatory)][string]$Password,
        [switch]$DryRun
    )

    $stamp   = [Guid]::NewGuid().ToString("N")
    $tempRun = Join-Path ([IO.Path]::GetTempPath()) "acl_run_$stamp"

    $wasClosed        = $false
    $appExePath       = $null
    $prevPyUtf8       = $env:PYTHONUTF8
    $prevPyIo         = $env:PYTHONIOENCODING
    $prevPyUnbuf      = $env:PYTHONUNBUFFERED
    $pushed           = $false
    $ranSuccessfully  = $false

    try {
        # 1. Расшифровка во временную папку %TEMP%\acl_run_<guid>
        $ok = Expand-EncryptedApp -EncPath $EncPath -Password $Password -DestinationDir $tempRun
        if (-not $ok) {
            return $false
        }

        $patchPy = Join-Path $tempRun "patch.py"
        if (-not (Test-Path -LiteralPath $patchPy -PathType Leaf)) {
            Write-Host "[!] В архиве не найден patch.py." -ForegroundColor Red
            return $false
        }

        # 2. Проверка Python 3.14 (64-bit) — при отсутствии автоматическая установка
        $pyCheck = Find-Python314
        if (-not $pyCheck.Found) {
            Write-Host "[!] Python 3.14 (64-bit) не найден — начинаю автоматическую установку..." -ForegroundColor Yellow
            $installed = Install-Python314
            if (-not $installed) {
                return $false
            }
            $pyCheck = Find-Python314
            if (-not $pyCheck.Found) {
                Write-Host "[!] Не удалось обнаружить Python 3.14 после установки." -ForegroundColor Red
                return $false
            }
        }

        # Проверка requirements.txt внутри временной папки (если присутствует)
        $reqFile = Join-Path $tempRun "requirements.txt"
        if (-not $DryRun -and (Test-Path -LiteralPath $reqFile -PathType Leaf)) {
            $reqLines = @(Get-Content -LiteralPath $reqFile -ErrorAction SilentlyContinue | Where-Object { $_ -and $_.Trim() -ne "" -and -not $_.Trim().StartsWith("#") })
            if ($reqLines.Count -gt 0) {
                Write-Host "[i] Устанавливаю зависимости из requirements.txt..." -ForegroundColor Cyan
                $pipArgs = @()
                if (@($pyCheck.Info.LaunchArgs).Count -gt 0) { $pipArgs += @($pyCheck.Info.LaunchArgs) }
                $pipArgs += @("-m", "pip", "install", "--quiet", "--disable-pip-version-check", "-r", $reqFile)
                & $pyCheck.Info.LaunchExe @pipArgs
            }
        }

        if ($DryRun) {
            $ranSuccessfully = $true
            return $true
        }

        # 3. Проверка запущенного процесса AeroCodeLab.exe
        $runningProcs = @(Get-Process -Name "AeroCodeLab" -ErrorAction SilentlyContinue)
        if ($runningProcs.Count -gt 0) {
            foreach ($rp in $runningProcs) {
                try {
                    if ($rp.Path -and (Test-Path -LiteralPath $rp.Path -PathType Leaf)) {
                        $appExePath = $rp.Path
                        break
                    }
                } catch { }
            }
            Write-Host "[!] Обнаружен запущенный процесс AeroCodeLab.exe." -ForegroundColor Yellow
            $closeAns = Read-Host "Закрыть AeroCodeLab.exe перед запуском? [Y/n]"
            if ($null -eq $closeAns -or $closeAns.Trim() -eq "" -or $closeAns.Trim() -match '^(?i)y(es)?|д(а)?$') {
                foreach ($rp in $runningProcs) {
                    try { Stop-Process -Id $rp.Id -Force -ErrorAction SilentlyContinue } catch { }
                }
                Start-Sleep -Milliseconds 600
                $wasClosed = $true
                Write-Host "[+] Процесс AeroCodeLab.exe закрыт." -ForegroundColor Green
            }
        }

        # 4. Запуск patch.py из временной папки напрямую в текущей консоли (без перехвата потоков)
        $pyExe  = $pyCheck.Info.LaunchExe
        $pyArgs = @($pyCheck.Info.LaunchArgs)

        try { & chcp.com 65001 2>$null | Out-Null } catch { }
        $env:PYTHONUTF8       = "1"
        $env:PYTHONIOENCODING = "utf-8"
        $env:PYTHONUNBUFFERED = "1"

        Push-Location -LiteralPath $tempRun
        $pushed = $true

        $displayCmd = if ($pyArgs.Count -gt 0) { "$pyExe $($pyArgs -join ' ') -u" } else { "$pyExe -u" }
        Write-Host "[i] Запуск патчера через $displayCmd..." -ForegroundColor Cyan
        Write-Host ""

        $runArgs = @()
        if ($pyArgs.Count -gt 0) { $runArgs += $pyArgs }
        $runArgs += "-u"
        $runArgs += $patchPy
        $argLine = (@($runArgs) | ForEach-Object { Format-NativeArg $_ }) -join ' '

        Start-Process -FilePath $pyExe -ArgumentList $argLine -WorkingDirectory $tempRun -NoNewWindow -Wait
        $ranSuccessfully = $true
    } catch {
        Write-Host "[!] Ошибка при запуске патчера: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    } finally {
        if ($pushed) {
            try { Pop-Location } catch { }
        }
        $env:PYTHONUTF8       = $prevPyUtf8
        $env:PYTHONIOENCODING = $prevPyIo
        $env:PYTHONUNBUFFERED = $prevPyUnbuf

        # Гарантированное удаление временной папки с расшифрованным исходным кодом
        if (Test-Path -LiteralPath $tempRun) {
            Remove-Item -LiteralPath $tempRun -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # 5. Предложение запустить AeroCodeLab.exe после завершения
    if ($ranSuccessfully -and -not $DryRun) {
        if (-not $appExePath) {
            $foundDir = Find-AeroCodeLabQuick
            if ($foundDir) {
                $candExe = Join-Path $foundDir "AeroCodeLab.exe"
                if (Test-Path -LiteralPath $candExe -PathType Leaf) {
                    $appExePath = $candExe
                }
            }
        }
        if ($appExePath -and (Test-Path -LiteralPath $appExePath -PathType Leaf)) {
            Write-Host ""
            $launchAns = Read-Host "Запустить AeroCodeLab.exe? [Y/n]"
            if ($null -eq $launchAns -or $launchAns.Trim() -eq "" -or $launchAns.Trim() -match '^(?i)y(es)?|д(а)?$') {
                try {
                    Start-Process -FilePath $appExePath -WorkingDirectory (Split-Path -Parent $appExePath) | Out-Null
                    Write-Host "[+] AeroCodeLab.exe запущен." -ForegroundColor Green
                } catch {
                    Write-Host "[!] Не удалось запустить AeroCodeLab.exe: $($_.Exception.Message)" -ForegroundColor Red
                }
            }
        }
    }

    return $ranSuccessfully
}

function Invoke-OneClickPatcher {
    Write-Host ""
    Write-Host "=== Запуск патчера (всё в 1 клик) ===" -ForegroundColor Cyan

    if ([string]::IsNullOrWhiteSpace($GitHubUser) -or [string]::IsNullOrWhiteSpace($GitHubRepo)) {
        Write-Host "[!] В скрипте menu.ps1 не настроены `$GitHubUser и `$GitHubRepo." -ForegroundColor Red
        return
    }

    $secPass  = Read-Host "Введите пароль" -AsSecureString
    $password = $null
    $stamp    = [Guid]::NewGuid().ToString("N")
    $tempEnc  = Join-Path ([IO.Path]::GetTempPath()) "acl_app_$stamp.enc"

    try {
        $password = ConvertFrom-SecureStringToPlainText -SecureString $secPass
        if ([string]::IsNullOrEmpty($password)) {
            Write-Host "[!] Пароль не может быть пустым." -ForegroundColor Red
            return
        }

        $apiUrl = "https://api.github.com/repos/$GitHubUser/$GitHubRepo/contents/app.enc?ref=$Branch"
        $encUrl = "$BaseRawUrl/app.enc?t=$([DateTime]::UtcNow.Ticks)"
        Write-Host "[i] Скачиваю app.enc с GitHub..." -ForegroundColor Cyan
        $downloaded = $false
        try {
            # Сначала через GitHub API (без 5-минутного кэша CDN raw.githubusercontent.com)
            Download-File -Url $apiUrl -Destination $tempEnc -AcceptHeader "application/vnd.github.raw"
            $downloaded = $true
        } catch {
            # Фоллбэк на raw.githubusercontent.com (если сработал лимит API)
            try {
                Download-File -Url $encUrl -Destination $tempEnc
                $downloaded = $true
            } catch {
                Write-Host "[!] Не удалось скачать app.enc: $($_.Exception.Message)" -ForegroundColor Red
                Write-Host "    Проверьте интернет, название репозитория и наличие app.enc в ветке $Branch." -ForegroundColor Gray
                return
            }
        }

        [void](Invoke-PatcherFromEncrypted -EncPath $tempEnc -Password $password)
    } finally {
        if (Test-Path -LiteralPath $tempEnc) {
            Remove-Item -LiteralPath $tempEnc -Force -ErrorAction SilentlyContinue
        }
        $password = $null
    }
}

function Check-SystemAndRequirements {
    Write-Host ""
    Write-Host "=== Проверка системы и установка Python 3.14 ===" -ForegroundColor Cyan

    # 1. Проверка Python 3.14 (64-bit)
    $pyCheck = Find-Python314
    if ($pyCheck.Found) {
        Write-Host "[+] Python 3.14 найден: $($pyCheck.Info.Version) ($($pyCheck.Info.Bits)-bit) -> $($pyCheck.Info.RealPath)" -ForegroundColor Green
    } else {
        if ($null -ne $pyCheck.Other) {
            Write-Host "[!] Найден Python $($pyCheck.Other.Version) ($($pyCheck.Other.Bits)-bit), но для patch.py нужен именно Python 3.14.x (64-bit)." -ForegroundColor Yellow
            Write-Host "    (Формат marshal-хука должен совпадать со встроенным Python 3.14 в AeroCodeLab.exe.)" -ForegroundColor Gray
        } else {
            Write-Host "[!] Python 3.14 (64-bit) не найден." -ForegroundColor Yellow
        }

        $installed = Install-Python314
        if (-not $installed) {
            return
        }
    }

    # 2. Проверка AeroCode Lab
    $appDir = Find-AeroCodeLabQuick
    if ($appDir) {
        Write-Host "[+] AeroCode Lab найден: $appDir" -ForegroundColor Green
    } else {
        Write-Host "[i] AeroCode Lab не найден в стандартных папках (патчер выполнит расширенный поиск при запуске)." -ForegroundColor Yellow
    }

    $running = @(Get-Process -Name "AeroCodeLab" -ErrorAction SilentlyContinue)
    if ($running.Count -gt 0) {
        Write-Host "[!] Процесс AeroCodeLab.exe сейчас запущен (будет предложено закрыть его при запуске патчера)." -ForegroundColor Yellow
    } else {
        Write-Host "[+] Процесс AeroCodeLab.exe не запущен." -ForegroundColor Green
    }

    if (Test-IsAdmin) {
        Write-Host "[+] Права администратора: есть." -ForegroundColor Green
    } else {
        Write-Host "[i] Права администратора: нет (если AeroCode Lab установлен в C:\Program Files, используйте ярлык с правами администратора)." -ForegroundColor Yellow
    }
}

function New-DesktopShortcut {
    param([string]$ShortcutPath = "")

    Write-Host ""
    Write-Host "=== Создание ярлыка на Рабочем столе ===" -ForegroundColor Cyan

    if ([string]::IsNullOrWhiteSpace($ShortcutPath)) {
        $desktopDir   = [Environment]::GetFolderPath("Desktop")
        $ShortcutPath = Join-Path $desktopDir "AeroCode Patcher.lnk"
    }

    $wsh = $null
    $sc  = $null
    try {
        $parentDir = Split-Path -Parent $ShortcutPath
        if ($parentDir -and -not (Test-Path -LiteralPath $parentDir)) {
            New-Item -ItemType Directory -Path $parentDir -Force -ErrorAction Stop | Out-Null
        }

        $psExe = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
        $menuUrl = "$BaseRawUrl/menu.ps1"

        $wsh = New-Object -ComObject WScript.Shell
        $sc  = $wsh.CreateShortcut($ShortcutPath)
        $sc.TargetPath       = $psExe
        $sc.Arguments        = "-ExecutionPolicy Bypass -Command `"irm $menuUrl | iex`""
        $sc.WorkingDirectory = $env:USERPROFILE
        $sc.Description      = "AeroCode Lab 1.5.1 Patcher"
        $sc.IconLocation     = "$psExe,0"
        $sc.Save()

        # Устанавливаем флаг RunAsAdministrator (бит 0x20 в байте по смещению 0x15 заголовка .lnk)
        $bytes = [System.IO.File]::ReadAllBytes($ShortcutPath)
        if ($bytes.Length -gt 0x15) {
            $bytes[0x15] = $bytes[0x15] -bor 0x20
            [System.IO.File]::WriteAllBytes($ShortcutPath, $bytes)
        }

        Write-Host "[+] Ярлык создан (с запуском от имени администратора): $ShortcutPath" -ForegroundColor Green
        return $true
    } catch {
        Write-Host "[!] Не удалось создать ярлык: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    } finally {
        if ($null -ne $sc)  { try { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($sc) }  catch { } }
        if ($null -ne $wsh) { try { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($wsh) } catch { } }
    }
}

function Restore-OriginalAeroCodeLab {
    param(
        [string]$AppDir = "",
        [switch]$NonInteractive
    )

    Write-Host ""
    Write-Host "=== Возврат оригинала AeroCode Lab (удаление патча) ===" -ForegroundColor Cyan

    if ([string]::IsNullOrWhiteSpace($AppDir)) {
        $AppDir = Find-AeroCodeLabQuick
    }

    if ([string]::IsNullOrWhiteSpace($AppDir)) {
        if ($NonInteractive) {
            Write-Host "[!] Папка AeroCode Lab не найдена." -ForegroundColor Red
            return $false
        }
        Write-Host "[!] Папка AeroCode Lab не найдена автоматически." -ForegroundColor Yellow
        $manual = Read-Host "Введите путь к папке AeroCode Lab (где лежит AeroCodeLab.exe)"
        if ($null -eq $manual -or [string]::IsNullOrWhiteSpace($manual)) {
            Write-Host "[i] Отменено." -ForegroundColor Gray
            return $false
        }
        $AppDir = $manual.Trim().Trim('"').Trim("'")
        if ((Test-Path -LiteralPath $AppDir -PathType Leaf) -and ([System.IO.Path]::GetFileName($AppDir) -ieq "AeroCodeLab.exe")) {
            $AppDir = Split-Path -Parent $AppDir
        }
    }

    $exePath = Join-Path $AppDir "AeroCodeLab.exe"
    if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) {
        Write-Host "[!] В папке $AppDir не найден AeroCodeLab.exe." -ForegroundColor Red
        return $false
    }

    Write-Host "[i] Папка AeroCode Lab: $AppDir" -ForegroundColor Gray

    # 1. Закрываем AeroCodeLab.exe, если процесс запущен
    $runningProcs = @(Get-Process -Name "AeroCodeLab" -ErrorAction SilentlyContinue)
    if ($runningProcs.Count -gt 0) {
        Write-Host "[!] Обнаружен запущенный процесс AeroCodeLab.exe." -ForegroundColor Yellow
        $shouldClose = $true
        if (-not $NonInteractive) {
            $closeAns = Read-Host "Закрыть AeroCodeLab.exe перед откатом? [Y/n]"
            if ($null -ne $closeAns -and $closeAns.Trim() -ne "" -and $closeAns.Trim() -notmatch '^(?i)y(es)?|д(а)?$') {
                $shouldClose = $false
            }
        }
        if ($shouldClose) {
            foreach ($rp in $runningProcs) {
                try { Stop-Process -Id $rp.Id -Force -ErrorAction SilentlyContinue } catch { }
            }
            Start-Sleep -Milliseconds 600
            Write-Host "[+] Процесс AeroCodeLab.exe закрыт." -ForegroundColor Green
        } else {
            Write-Host "[!] Откат невозможен, пока AeroCodeLab.exe запущен." -ForegroundColor Red
            return $false
        }
    }

    # 2. Восстановление оригинальных файлов из резервных копий (.orig / .bak)
    $targets = @(
        "AeroCodeLab.exe",
        "_internal\drone_sim\protection.cp314-win_amd64.pyd"
    )
    $restoredCount = 0
    $errorCount    = 0

    foreach ($rel in $targets) {
        $targetFile = Join-Path $AppDir $rel
        $bakOrig    = "$targetFile.orig"
        $bakAlt     = "$targetFile.bak"
        $bakSource  = $null

        if (Test-Path -LiteralPath $bakOrig -PathType Leaf) {
            $bakSource = $bakOrig
        } elseif (Test-Path -LiteralPath $bakAlt -PathType Leaf) {
            $bakSource = $bakAlt
        }

        if ($bakSource) {
            try {
                Copy-Item -LiteralPath $bakSource -Destination $targetFile -Force -ErrorAction Stop
                Write-Host "[+] Восстановлен оригинал: $rel (из $(Split-Path -Leaf $bakSource))" -ForegroundColor Green
                $restoredCount++
            } catch {
                Write-Host "[!] Не удалось восстановить $rel`: $($_.Exception.Message)" -ForegroundColor Red
                Write-Host "    Если программа в C:\Program Files — запустите меню от имени администратора." -ForegroundColor Yellow
                $errorCount++
            }
        } else {
            Write-Host "[i] Резервная копия не найдена для: $rel" -ForegroundColor Gray
        }
    }

    # 3. Удаление файлов патча (access_config.json)
    $patchArtifacts = @(
        (Join-Path $AppDir "access_config.json"),
        (Join-Path $AppDir "_internal\access_config.json"),
        (Join-Path $AppDir "_internal\drone_sim\access_config.json")
    )
    if (-not $NonInteractive -and $env:LOCALAPPDATA) {
        $patchArtifacts += (Join-Path $env:LOCALAPPDATA "AeroCodeLab\access_config.json")
    }

    $removedCount = 0
    foreach ($art in $patchArtifacts) {
        if (Test-Path -LiteralPath $art -PathType Leaf) {
            try {
                Remove-Item -LiteralPath $art -Force -ErrorAction Stop
                Write-Host "[+] Удалён файл патча: $art" -ForegroundColor Green
                $removedCount++
            } catch {
                Write-Host "[!] Не удалось удалить $art`: $($_.Exception.Message)" -ForegroundColor Red
                $errorCount++
            }
        }
    }

    Write-Host ""
    if ($errorCount -gt 0) {
        Write-Host "[!] Откат завершён с ошибками (восстановлено файлов: $restoredCount, удалено файлов патча: $removedCount)." -ForegroundColor Red
        return $false
    } elseif ($restoredCount -gt 0 -or $removedCount -gt 0) {
        Write-Host "[+] Оригинал успешно восстановлен! (восстановлено файлов: $restoredCount, удалено файлов патча: $removedCount)" -ForegroundColor Green
        return $true
    } else {
        Write-Host "[i] Резервные копии (.orig) и файлы патча не найдены — похоже, программа уже в оригинальном состоянии." -ForegroundColor Yellow
        return $true
    }
}

function Show-MenuHeader {
    param([object]$VersionInfo)

    $pyCheck = Find-Python314
    $appDir  = Find-AeroCodeLabQuick
    $isAdmin = Test-IsAdmin

    Write-Host ""
    Write-Host "==========================================================" -ForegroundColor DarkCyan
    Write-Host "            AeroCode Lab 1.5.1 Patcher Menu               " -ForegroundColor Cyan
    Write-Host "==========================================================" -ForegroundColor DarkCyan

    # Версия и обновления
    if ($null -ne $VersionInfo -and $VersionInfo.Checked) {
        if ($VersionInfo.UpdateAvailable) {
            Write-Host "  Версия:       v$($VersionInfo.LocalVersion) -> " -NoNewline -ForegroundColor Gray
            Write-Host "[Доступна новая: v$($VersionInfo.RemoteVersion)]" -ForegroundColor Yellow
            foreach ($cl in @($VersionInfo.Changelog)) {
                Write-Host "                $cl" -ForegroundColor DarkYellow
            }
        } else {
            Write-Host "  Версия:       " -NoNewline -ForegroundColor Gray
            Write-Host "v$($VersionInfo.RemoteVersion) [Актуальна]" -ForegroundColor Green
        }
    } else {
        $curVer = if ($null -ne $VersionInfo) { $VersionInfo.LocalVersion } else { $LocalVersion }
        Write-Host "  Версия:       v$curVer (GitHub недоступен)" -ForegroundColor Gray
    }

    # Python 3.14
    Write-Host "  Python 3.14:  " -NoNewline -ForegroundColor Gray
    if ($pyCheck.Found) {
        Write-Host "[OK] ($($pyCheck.Info.Version), $($pyCheck.Info.Bits)-bit)" -ForegroundColor Green
    } else {
        Write-Host "[Не установлен]" -ForegroundColor Yellow
    }

    # AeroCode Lab
    Write-Host "  AeroCode Lab: " -NoNewline -ForegroundColor Gray
    if ($appDir) {
        Write-Host "[Найдена: $appDir]" -ForegroundColor Green
    } else {
        Write-Host "[Не найдена]" -ForegroundColor Yellow
    }

    # Права администратора
    Write-Host "  Права админа: " -NoNewline -ForegroundColor Gray
    if ($isAdmin) {
        Write-Host "[Да]" -ForegroundColor Green
    } else {
        Write-Host "[Нет]" -ForegroundColor Yellow
    }

    Write-Host "----------------------------------------------------------" -ForegroundColor DarkCyan
    Write-Host "  1) Запустить патчер (всё в 1 клик — нужен пароль)"
    Write-Host "  2) Проверить систему и установить Python 3.14"
    Write-Host "  3) Создать ярлык на Рабочем столе"
    Write-Host "  4) Вернуть оригинал (удалить патч)"
    Write-Host "  0) Выход"
    Write-Host ""
}

# ===================== ГЛАВНОЕ МЕНЮ =====================
if (-not $env:AEROCODE_MENU_NO_LOOP) {
    $script:CachedVersionInfo = Get-RemoteVersionInfo -TimeoutMs 3000

    while ($true) {
        Show-MenuHeader -VersionInfo $script:CachedVersionInfo

        $rawChoice = Read-Host "Выберите пункт [0-4]"
        if ($null -eq $rawChoice) {
            break
        }
        $choice = $rawChoice.Trim()
        switch ($choice) {
            "1" { Invoke-OneClickPatcher }
            "2" { Check-SystemAndRequirements }
            "3" { [void](New-DesktopShortcut) }
            "4" { [void](Restore-OriginalAeroCodeLab) }
            "0" {
                Write-Host "Выход." -ForegroundColor Gray
                break
            }
            default {
                Write-Host "[!] Неверный выбор. Введите 0, 1, 2, 3 или 4." -ForegroundColor Yellow
            }
        }
        if ($choice -eq "0") { break }
    }
}

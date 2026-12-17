#requires -Version 5.1
<#
.SYNOPSIS
    Загрузчик и меню управления AeroCode Lab 1.5.1 Patcher.
    Загружается на GitHub вместе с app.enc.
#>

$ErrorActionPreference = "Continue"

# ===================== НАСТРОЙКИ =====================
$GitHubUser = "22215-cm"
$GitHubRepo = "aerocode-patcher"
$Branch     = "main"
$WorkDir    = Join-Path $env:USERPROFILE "AeroCodeLab-Patcher"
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
        [Parameter(Mandatory)][string]$Destination
    )
    $wc = New-Object System.Net.WebClient
    try {
        $wc.Headers.Add("User-Agent", "AeroCodeLab-Patcher-Loader/1.0")
        $wc.DownloadFile($Url, $Destination)
    } finally {
        try { $wc.Dispose() } catch { }
    }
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
        $wc.Headers.Add("User-Agent", "AeroCodeLab-Patcher-Loader/1.0")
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

function Check-SystemAndRequirements {
    Write-Host ""
    Write-Host "=== Проверка системы и требований ===" -ForegroundColor Cyan

    # 1. Проверка Python 3.14 (64-bit) — обязательное требование patch.py (marshal-формат хука)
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
        $pyCheck = Find-Python314
    }

    # 2. Проверка requirements.txt (если присутствует в $WorkDir)
    $reqFile = Join-Path $WorkDir "requirements.txt"
    if (Test-Path -LiteralPath $reqFile -PathType Leaf) {
        $reqLines = @(Get-Content -LiteralPath $reqFile -ErrorAction SilentlyContinue | Where-Object { $_ -and $_.Trim() -ne "" -and -not $_.Trim().StartsWith("#") })
        if ($reqLines.Count -gt 0 -and $pyCheck.Found) {
            Write-Host "[i] Найден requirements.txt — проверяю и доустанавливаю зависимости через pip..." -ForegroundColor Cyan
            $pipArgs = @()
            if (@($pyCheck.Info.LaunchArgs).Count -gt 0) { $pipArgs += @($pyCheck.Info.LaunchArgs) }
            $pipArgs += @("-m", "pip", "install", "--quiet", "--disable-pip-version-check", "-r", $reqFile)
            & $pyCheck.Info.LaunchExe @pipArgs
            if ($LASTEXITCODE -eq 0) {
                Write-Host "[+] Зависимости из requirements.txt готовы." -ForegroundColor Green
            } else {
                Write-Host "[!] pip завершился с ошибкой (код $LASTEXITCODE)." -ForegroundColor Red
            }
        } else {
            Write-Host "[+] Сторонние Python-библиотеки не требуются." -ForegroundColor Green
        }
    } else {
        Write-Host "[+] Сторонние Python-библиотеки не требуются (patch.py использует только стандартную библиотеку)." -ForegroundColor Green
    }

    # 3. Дополнительные требования из patch.py / README.md
    $running = @(Get-Process -Name "AeroCodeLab" -ErrorAction SilentlyContinue)
    if ($running.Count -gt 0) {
        Write-Host "[!] Обнаружен запущенный процесс AeroCodeLab.exe — закройте его перед запуском патчера." -ForegroundColor Yellow
    } else {
        Write-Host "[+] Процесс AeroCodeLab.exe не запущен." -ForegroundColor Green
    }

    if (Test-IsAdmin) {
        Write-Host "[+] Права администратора: есть." -ForegroundColor Green
    } else {
        Write-Host "[i] Права администратора: нет (если AeroCode Lab установлен в C:\Program Files, запустите PowerShell от имени администратора)." -ForegroundColor Yellow
    }

    $patchPy = Join-Path $WorkDir "patch.py"
    if (Test-Path -LiteralPath $patchPy -PathType Leaf) {
        Write-Host "[+] Файлы программы установлены в: $WorkDir" -ForegroundColor Green
    } else {
        Write-Host "[i] Файлы программы ещё не скачаны. Выберите пункт 1 в меню." -ForegroundColor Yellow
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

        Write-Host "[+] Программа успешно распакована в: $DestinationDir" -ForegroundColor Green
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

function Download-AndDecrypt {
    Write-Host ""
    Write-Host "=== Скачивание и расшифровка программы ===" -ForegroundColor Cyan

    if ([string]::IsNullOrWhiteSpace($GitHubUser) -or [string]::IsNullOrWhiteSpace($GitHubRepo)) {
        Write-Host "[!] В скрипте menu.ps1 не настроены `$GitHubUser и `$GitHubRepo." -ForegroundColor Red
        return
    }

    $secPass  = Read-Host "Введите пароль" -AsSecureString
    $password = $null
    $stamp    = [Guid]::NewGuid().ToString("N")
    $tempEnc  = Join-Path ([IO.Path]::GetTempPath()) "aerocode_app_$stamp.enc"

    try {
        $password = ConvertFrom-SecureStringToPlainText -SecureString $secPass
        if ([string]::IsNullOrEmpty($password)) {
            Write-Host "[!] Пароль не может быть пустым." -ForegroundColor Red
            return
        }

        $encUrl = "$BaseRawUrl/app.enc?t=$([DateTime]::UtcNow.Ticks)"
        Write-Host "[i] Скачиваю app.enc с GitHub..." -ForegroundColor Cyan
        try {
            Download-File -Url $encUrl -Destination $tempEnc
        } catch {
            Write-Host "[!] Не удалось скачать app.enc: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host "    Проверьте интернет, название репозитория и наличие app.enc в ветке $Branch." -ForegroundColor Gray
            return
        }

        $ok = Expand-EncryptedApp -EncPath $tempEnc -Password $password -DestinationDir $WorkDir
        if ($ok) {
            Check-SystemAndRequirements
        }
    } finally {
        if (Test-Path -LiteralPath $tempEnc) {
            Remove-Item -LiteralPath $tempEnc -Force -ErrorAction SilentlyContinue
        }
        $password = $null
    }
}

function Start-Patcher {
    Write-Host ""
    $patchPy = Join-Path $WorkDir "patch.py"
    if (-not (Test-Path -LiteralPath $patchPy -PathType Leaf)) {
        Write-Host "[!] Файл patch.py не найден в $WorkDir." -ForegroundColor Red
        Write-Host "    Сначала выполните пункт 1 (Скачать / обновить программу)." -ForegroundColor Yellow
        return
    }

    $running = @(Get-Process -Name "AeroCodeLab" -ErrorAction SilentlyContinue)
    if ($running.Count -gt 0) {
        Write-Host "[!] AeroCodeLab.exe сейчас запущен. Закройте его перед патчингом." -ForegroundColor Yellow
        $ans = Read-Host "Продолжить всё равно? (y/N)"
        if ($null -eq $ans -or $ans.Trim() -notmatch '^(?i)y(es)?$') {
            return
        }
    }

    $pyCheck = Find-Python314
    if (-not $pyCheck.Found) {
        Write-Host "[!] Не найден Python 3.14 (64-bit). Сначала выполните пункт 2 (Проверить систему и установить требования)." -ForegroundColor Red
        return
    }

    $pyExe  = $pyCheck.Info.LaunchExe
    $pyArgs = @($pyCheck.Info.LaunchArgs)

    $prevPyUtf8 = $env:PYTHONUTF8
    $prevPyIo   = $env:PYTHONIOENCODING
    $pushed     = $false

    try {
        try { & chcp.com 65001 2>$null | Out-Null } catch { }
        $env:PYTHONUTF8       = "1"
        $env:PYTHONIOENCODING = "utf-8"

        Push-Location -LiteralPath $WorkDir
        $pushed = $true

        $displayCmd = if ($pyArgs.Count -gt 0) { "$pyExe $($pyArgs -join ' ')" } else { $pyExe }
        Write-Host "[i] Запуск patch.py через $displayCmd..." -ForegroundColor Cyan
        Write-Host ""

        $runArgs = @()
        if ($pyArgs.Count -gt 0) { $runArgs += $pyArgs }
        $runArgs += $patchPy

        & $pyExe @runArgs
    } catch {
        Write-Host "[!] Ошибка при запуске patch.py: $($_.Exception.Message)" -ForegroundColor Red
    } finally {
        if ($pushed) {
            try { Pop-Location } catch { }
        }
        $env:PYTHONUTF8       = $prevPyUtf8
        $env:PYTHONIOENCODING = $prevPyIo
    }
}

# ===================== ГЛАВНОЕ МЕНЮ =====================
if (-not $env:AEROCODE_MENU_NO_LOOP) {
    while ($true) {
        Write-Host ""
        Write-Host "==============================================" -ForegroundColor DarkCyan
        Write-Host "       AeroCode Lab 1.5.1 Patcher Menu        " -ForegroundColor Cyan
        Write-Host "==============================================" -ForegroundColor DarkCyan
        Write-Host "  Папка установки: $WorkDir" -ForegroundColor Gray
        Write-Host ""
        Write-Host "  1) Скачать / обновить программу"
        Write-Host "  2) Проверить систему и установить требования"
        Write-Host "  3) Запустить программу"
        Write-Host "  0) Выход"
        Write-Host ""

        $rawChoice = Read-Host "Выберите пункт [0-3]"
        if ($null -eq $rawChoice) {
            break
        }
        $choice = $rawChoice.Trim()
        switch ($choice) {
            "1" { Download-AndDecrypt }
            "2" { Check-SystemAndRequirements }
            "3" { Start-Patcher }
            "0" {
                Write-Host "Выход." -ForegroundColor Gray
                break
            }
            default {
                Write-Host "[!] Неверный выбор. Введите 0, 1, 2 или 3." -ForegroundColor Yellow
            }
        }
        if ($choice -eq "0") { break }
    }
}

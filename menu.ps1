#requires -Version 5.1
<#
.SYNOPSIS
    Загрузчик и меню управления AeroCode Lab 1.5.1 Patcher.
    Загружается на GitHub вместе с app.enc.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ===================== НАСТРОЙКИ =====================
$GitHubUser = "22215-cm"
$GitHubRepo = "aerocode-patcher"
$Branch     = "main"
$WorkDir    = Join-Path $env:USERPROFILE "AeroCodeLab-Patcher"
# =====================================================

# Включаем TLS 1.2 (обязательно для PowerShell 5.1 при работе с GitHub / python.org)
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

try {
    [Console]::InputEncoding  = [System.Text.UTF8Encoding]::new($false)
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
} catch { }

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$BaseRawUrl = "https://raw.githubusercontent.com/$GitHubUser/$GitHubRepo/$Branch"

function ConvertFrom-SecureStringToPlainText {
    param([Parameter(Mandatory)][Security.SecureString]$SecureString)
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureString)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

function Refresh-SessionPath {
    $machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
    $userPath    = [Environment]::GetEnvironmentVariable("Path", "User")
    $parts = @()
    if ($machinePath) { $parts += $machinePath.TrimEnd(';') }
    if ($userPath)    { $parts += $userPath.TrimEnd(';') }
    $env:Path = ($parts -join ';')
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
        $wc.Dispose()
    }
}

function Test-PythonCandidate {
    param(
        [Parameter(Mandatory)][string]$Exe,
        [string[]]$PrefixArgs = @()
    )

    # Отсеиваем ложную заглушку Microsoft Store (WindowsApps\python.exe)
    if ($Exe -match '(?i)\\Microsoft\\WindowsApps\\') {
        return $null
    }

    try {
        $cmdInfo = Get-Command -Name $Exe -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmdInfo -and $cmdInfo.Source -match '(?i)\\Microsoft\\WindowsApps\\') {
            return $null
        }
        $resolvedExe = if ($cmdInfo) { $cmdInfo.Source } elseif (Test-Path -LiteralPath $Exe -PathType Leaf) { $Exe } else { return $null }

        $probeCode = 'import sys, struct; print(f"{sys.version_info[0]}.{sys.version_info[1]}.{sys.version_info[2]}|{struct.calcsize(\"P\")*8}|{sys.executable}")'
        $allArgs = @()
        if ($PrefixArgs.Count -gt 0) { $allArgs += $PrefixArgs }
        $allArgs += @("-c", $probeCode)

        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = "SilentlyContinue"
        try {
            $out = & $resolvedExe @allArgs 2>$null
            $exitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $prevEap
        }

        if ($exitCode -ne 0 -or -not $out) {
            return $null
        }

        $line = ($out | Select-Object -First 1).ToString().Trim()
        if ($line -match '^(\d+\.\d+\.\d+)\|(\d+)\|(.+)$') {
            $ver  = $Matches[1]
            $bits = [int]$Matches[2]
            $path = $Matches[3]
            if ($path -match '(?i)\\Microsoft\\WindowsApps\\') {
                return $null
            }
            return [PSCustomObject]@{
                Exe        = $resolvedExe
                PrefixArgs = $PrefixArgs
                Version    = $ver
                Bits       = $bits
                RealPath   = $path
                Is314x64   = ($ver -like "3.14.*" -and $bits -eq 64)
            }
        }
    } catch { }
    return $null
}

function Find-Python314 {
    $candidates = @(
        @{ Exe = "py";      Args = @("-3.14") },
        @{ Exe = "python";  Args = @() },
        @{ Exe = "python3"; Args = @() },
        @{ Exe = (Join-Path $env:LOCALAPPDATA "Programs\Python\Python314\python.exe"); Args = @() },
        @{ Exe = (Join-Path $env:ProgramFiles "Python314\python.exe"); Args = @() },
        @{ Exe = "C:\Python314\python.exe"; Args = @() }
    )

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
        $matches = [regex]::Matches($html, 'href="3\.14\.(\d+)/"')
        if ($matches.Count -gt 0) {
            $patches = @()
            foreach ($m in $matches) {
                $patches += [int]$m.Groups[1].Value
            }
            $sorted = $patches | Sort-Object -Descending -Unique
            foreach ($p in $sorted) {
                $ver = "3.14.$p"
                $url = "https://www.python.org/ftp/python/$ver/python-$ver-amd64.exe"
                try {
                    $req = [System.Net.HttpWebRequest]::Create($url)
                    $req.Method = "HEAD"
                    $req.Timeout = 8000
                    $resp = $req.GetResponse()
                    $resp.Close()
                    return $url
                } catch {
                    continue
                }
            }
        }
    } catch { } finally {
        $wc.Dispose()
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
            -Wait -PassThru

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
            Write-Host "[!] Python 3.14 (64-bit) не найден (заглушка Microsoft Store проигнорирована)." -ForegroundColor Yellow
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
        $reqLines = Get-Content -LiteralPath $reqFile | Where-Object { $_.Trim() -ne "" -and -not $_.Trim().StartsWith("#") }
        if ($reqLines.Count -gt 0 -and $pyCheck.Found) {
            Write-Host "[i] Найден requirements.txt — проверяю и доустанавливаю зависимости через pip..." -ForegroundColor Cyan
            $pipArgs = @()
            if ($pyCheck.Info.PrefixArgs.Count -gt 0) { $pipArgs += $pyCheck.Info.PrefixArgs }
            $pipArgs += @("-m", "pip", "install", "--quiet", "--disable-pip-version-check", "-r", $reqFile)
            & $pyCheck.Info.Exe @pipArgs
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
    $running = Get-Process -Name "AeroCodeLab" -ErrorAction SilentlyContinue
    if ($running) {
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

function Download-AndDecrypt {
    Write-Host ""
    Write-Host "=== Скачивание и расшифровка программы ===" -ForegroundColor Cyan

    if ($GitHubUser -eq "ТВОЙ_НИК" -or $GitHubRepo -eq "НАЗВАНИЕ_РЕПО") {
        Write-Host "[!] В скрипте menu.ps1 не настроены `$GitHubUser и `$GitHubRepo." -ForegroundColor Red
        return
    }

    $secPass = Read-Host "Введите пароль" -AsSecureString
    $password = $null

    $stamp   = [Guid]::NewGuid().ToString("N")
    $tempEnc = Join-Path ([IO.Path]::GetTempPath()) "aerocode_app_$stamp.enc"
    $tempZip = Join-Path ([IO.Path]::GetTempPath()) "aerocode_app_$stamp.zip"

    $inFs      = $null
    $outFs     = $null
    $cryptoStr = $null
    $aes       = $null
    $decryptor = $null
    $kdf       = $null
    $zipCheck  = $null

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

        $fileInfo = Get-Item -LiteralPath $tempEnc
        if ($fileInfo.Length -le 32) {
            Write-Host "[!] Скачанный файл app.enc повреждён или слишком мал." -ForegroundColor Red
            return
        }

        Write-Host "[i] Расшифровка архива..." -ForegroundColor Cyan
        $inFs = New-Object System.IO.FileStream($tempEnc, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)

        $salt = New-Object byte[] 16
        $iv   = New-Object byte[] 16
        $r1 = $inFs.Read($salt, 0, 16)
        $r2 = $inFs.Read($iv, 0, 16)
        if ($r1 -ne 16 -or $r2 -ne 16) {
            Write-Host "[!] Неверный формат файла app.enc." -ForegroundColor Red
            return
        }

        $passwordBytes = [System.Text.Encoding]::UTF8.GetBytes($password)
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
            return
        } finally {
            [Array]::Clear($key, 0, $key.Length)
            [Array]::Clear($passwordBytes, 0, $passwordBytes.Length)
        }

        $cryptoStr.Dispose(); $cryptoStr = $null
        $outFs.Dispose();     $outFs     = $null
        $inFs.Dispose();      $inFs      = $null

        # Дополнительная проверка сигнатуры ZIP (PK\x03\x04) на случай совпадения PKCS7-паддинга
        $sig = New-Object byte[] 4
        $zipCheck = New-Object System.IO.FileStream($tempZip, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $readSig = $zipCheck.Read($sig, 0, 4)
        $zipCheck.Dispose(); $zipCheck = $null

        if ($readSig -ne 4 -or $sig[0] -ne 0x50 -or $sig[1] -ne 0x4B -or $sig[2] -ne 0x03 -or $sig[3] -ne 0x04) {
            Write-Host "[!] Неверный пароль (расшифрованные данные не являются ZIP-архивом)." -ForegroundColor Red
            return
        }

        if (-not (Test-Path -LiteralPath $WorkDir)) {
            New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
        }

        # Распаковываем с перезаписью существующих файлов
        $archive = [System.IO.Compression.ZipFile]::OpenRead($tempZip)
        try {
            foreach ($entry in $archive.Entries) {
                if ([string]::IsNullOrEmpty($entry.Name)) { continue }
                $destPath = Join-Path $WorkDir $entry.FullName
                $destDir  = Split-Path -Parent $destPath
                if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
                    New-Item -ItemType Directory -Path $destDir -Force | Out-Null
                }
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destPath, $true)
            }
        } finally {
            $archive.Dispose()
        }

        Write-Host "[+] Программа успешно распакована в: $WorkDir" -ForegroundColor Green
        Check-SystemAndRequirements
    } catch {
        Write-Host "[!] Ошибка при расшифровке или распаковке: $($_.Exception.Message)" -ForegroundColor Red
    } finally {
        if ($null -ne $zipCheck)  { $zipCheck.Dispose() }
        if ($null -ne $cryptoStr) { $cryptoStr.Dispose() }
        if ($null -ne $outFs)     { $outFs.Dispose() }
        if ($null -ne $inFs)      { $inFs.Dispose() }
        if ($null -ne $decryptor) { $decryptor.Dispose() }
        if ($null -ne $aes)       { $aes.Dispose() }
        if ($null -ne $kdf)       { $kdf.Dispose() }

        if (Test-Path -LiteralPath $tempEnc) { Remove-Item -LiteralPath $tempEnc -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $tempZip) { Remove-Item -LiteralPath $tempZip -Force -ErrorAction SilentlyContinue }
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

    $running = Get-Process -Name "AeroCodeLab" -ErrorAction SilentlyContinue
    if ($running) {
        Write-Host "[!] AeroCodeLab.exe сейчас запущен. Закройте его перед патчингом." -ForegroundColor Yellow
        $ans = Read-Host "Продолжить всё равно? (y/N)"
        if ($ans -notmatch '^(?i)y(es)?$') {
            return
        }
    }

    $pyCheck = Find-Python314
    if (-not $pyCheck.Found) {
        Write-Host "[!] Не найден Python 3.14 (64-bit). Сначала выполните пункт 2 (Проверить систему и установить требования)." -ForegroundColor Red
        return
    }

    # Воспроизводим логику run.bat: UTF-8 (chcp 65001), переход в папку скрипта, запуск py -3.14 patch.py (или python)
    $prevLoc = Get-Location
    try {
        & chcp.com 65001 > $null 2>&1
        Set-Location -LiteralPath $WorkDir
        Write-Host "[i] Запуск patch.py через $($pyCheck.Info.Exe) $($pyCheck.Info.PrefixArgs -join ' ')..." -ForegroundColor Cyan
        Write-Host ""

        $runArgs = @()
        if ($pyCheck.Info.PrefixArgs.Count -gt 0) { $runArgs += $pyCheck.Info.PrefixArgs }
        $runArgs += "patch.py"

        & $pyCheck.Info.Exe @runArgs
    } finally {
        Set-Location -LiteralPath $prevLoc
    }
}

# ===================== ГЛАВНОЕ МЕНЮ =====================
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

    $choice = (Read-Host "Выберите пункт [0-3]").Trim()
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

# WinOptimizer installer - НЕ РЕДАКТИРОВАТЬ (собирается автоматически)
$ErrorActionPreference = 'Stop'
$InstallUrl   = '@@INSTALL_URL@@'
$InstallDir   = Join-Path $env:ProgramData 'WinOptimizer'
$InstalledPs1 = Join-Path $InstallDir 'WinOptimizer.ps1'

# Самоповышение прав администратора.
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) {
    if ($PSCommandPath) {
        Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',"`"$PSCommandPath`""
    } else {
        Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-Command',"irm '$InstallUrl' | iex"
    }
    return
}

# Установка программы на ПК клиента + ярлык в меню Пуск.
function Install-Self {
    try {
        if ($PSCommandPath -and ($PSCommandPath -ieq $InstalledPs1)) { return } # уже запущено из установленной копии
        New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
        if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
            Copy-Item $PSCommandPath $InstalledPs1 -Force
        } elseif ($InstallUrl -notmatch '@@' ) {
            (Invoke-RestMethod $InstallUrl) | Set-Content $InstalledPs1 -Encoding UTF8
        } else {
            return
        }
        $wsh = New-Object -ComObject WScript.Shell
        $lnk = $wsh.CreateShortcut((Join-Path ([Environment]::GetFolderPath('Programs')) 'WinOptimizer.lnk'))
        $lnk.TargetPath = 'powershell.exe'
        $lnk.Arguments  = "-ExecutionPolicy Bypass -File `"$InstalledPs1`""
        $lnk.Save()
        Write-Ok "Программа установлена. Ярлык: Пуск -> WinOptimizer"
    } catch {
        Write-Warn "Установку пропустили: $($_.Exception.Message)"
    }
}

# ============================================================
#  WinOptimizer - Common.psm1
#  Общие вспомогательные функции (вывод, размеры, удаление,
#  точка восстановления, подтверждение).
# ============================================================

function Write-Title {
    param([string]$Text)
    Write-Host ""
    Write-Host ("=" * 60) -ForegroundColor DarkCyan
    Write-Host "  $Text" -ForegroundColor Cyan
    Write-Host ("=" * 60) -ForegroundColor DarkCyan
}

function Write-Info  { param([string]$m) Write-Host "[*] $m" -ForegroundColor Gray }
function Write-Ok    { param([string]$m) Write-Host "[+] $m" -ForegroundColor Green }
function Write-Warn  { param([string]$m) Write-Host "[!] $m" -ForegroundColor Yellow }
function Write-Err   { param([string]$m) Write-Host "[x] $m" -ForegroundColor Red }

# Перевод байтов в человекочитаемый вид
function Format-Size {
    param([long]$Bytes)
    if ($Bytes -lt 1KB)      { return "$Bytes B" }
    elseif ($Bytes -lt 1MB)  { return "{0:N1} KB" -f ($Bytes / 1KB) }
    elseif ($Bytes -lt 1GB)  { return "{0:N1} MB" -f ($Bytes / 1MB) }
    else                     { return "{0:N2} GB" -f ($Bytes / 1GB) }
}

# Размер папки (рекурсивно, ошибки игнорируются — занятые файлы и т.п.)
function Get-FolderSize {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return [long]0 }
    $sum = (Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue |
            Measure-Object -Property Length -Sum).Sum
    if ($null -eq $sum) { return [long]0 }
    return [long]$sum
}

# Удаление содержимого папки. Возвращает освобождённые байты.
# Занятые/защищённые файлы пропускаются без падения.
function Clear-PathContents {
    param([string]$Path)
    [long]$freed = 0
    if (-not (Test-Path -LiteralPath $Path)) { return $freed }

    Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue | ForEach-Object {
        $item = $_
        try {
            if ($item.PSIsContainer) {
                $size = (Get-ChildItem -LiteralPath $item.FullName -Recurse -Force -File -ErrorAction SilentlyContinue |
                         Measure-Object -Property Length -Sum).Sum
            } else {
                $size = $item.Length
            }
            Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction Stop
            if ($size) { $freed += [long]$size }
        } catch {
            # файл занят процессом или нет прав — пропускаем
        }
    }
    return $freed
}

# Запрос подтверждения (y/n), по умолчанию - нет
function Confirm-Action {
    param([string]$Question)
    $ans = Read-Host "$Question [y/N]"
    return ($ans -match '^(y|yes|д|да)$')
}

# Проверка прав администратора
function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Создание точки восстановления перед изменениями системы.
# Требует включённой защиты системы и прав админа.
function New-SafeRestorePoint {
    param([string]$Description = "WinOptimizer")
    try {
        if (-not (Test-IsAdmin)) {
            Write-Warn "Точка восстановления пропущена: нужны права администратора."
            return $false
        }
        Write-Info "Создаю точку восстановления (может занять до минуты)..."
        Checkpoint-Computer -Description $Description -RestorePointType "MODIFY_SETTINGS" -ErrorAction Stop
        Write-Ok "Точка восстановления создана."
        return $true
    } catch {
        Write-Warn "Не удалось создать точку восстановления (возможно, защита системы выключена)."
        return $false
    }
}

# ============================================================
#  WinOptimizer - License.psm1
#  Оффлайн-лицензирование с подписью RSA и привязкой к HWID.
#
#  Модель:
#   - Ключ подписан ПРИВАТНЫМ ключом продавца (KeyGen.ps1).
#   - Клиент проверяет подпись ВСТРОЕННЫМ публичным ключом.
#     Подделать/сгенерировать ключ без приватного ключа нельзя.
#   - При активации ключ привязывается к HWID этого ПК.
#   - Если в ключе задан hwid (node-locked) — ключ работает
#     только на том железе. Если не задан — привязка мягкая
#     (фиксируется при первой активации).
#   - RevokedIds — локальный чёрный список: впиши сюда id
#     слитого ключа и выпусти обновление, чтобы его отозвать.
# ============================================================


# --- Встроенный ПУБЛИЧНЫЙ ключ (вписывается при генерации пары) ---
$script:PublicKeyXml = '<RSAKeyValue><Modulus>0ZquXdJueg7P5U4mr0vwk7/mtPzWTQ8jAGXQfX2oBTFeik1G37DkMtpycFDr0+8Wek6BenAQH2NSVpcMLIZz2R8rwyiB4KZQxkVmI/ISaEm/JBWoTB+txKLfP2ahl0cCohRReS2q2rd1ZGQeOYw0iObTtdAUSGAS0ryJ+KhCneJTfe6f4wlVTo3BGwNMJ57QZO1WQSC7HP0L1lSTdqCTjlZWbZ37lyR1EmhoVsRCR2udeD8rZsBfUanJ/E1TFueGMhq/7aOUqY+yt24yeaftKdFpcTUoiXy0lW0wHEKWMdKoqqG5yOGWFPFDoxmBZhJ13m034gpEPzBB1ctVB0/hjQ==</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>'

# --- Отозванные ключи (id из поля "id" ключа) ---
$script:RevokedIds = @(
    # 'order-12345'
)

$script:Prefix = 'WOPT1'

# ------------------------- Base64Url -------------------------
function ConvertTo-Base64Url {
    param([byte[]]$Bytes)
    return [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+','-').Replace('/','_')
}
function ConvertFrom-Base64Url {
    param([string]$Text)
    $s = $Text.Replace('-','+').Replace('_','/')
    switch ($s.Length % 4) { 2 { $s += '==' } 3 { $s += '=' } }
    return [Convert]::FromBase64String($s)
}

# ------------------------- HWID ------------------------------
# Стабильный отпечаток железа: UUID платы + серийник матплаты +
# ProcessorId. Хешируется в 24 hex-символа.
function Get-HardwareId {
    $parts = @()
    try { $parts += (Get-CimInstance Win32_ComputerSystemProduct -ErrorAction SilentlyContinue).UUID } catch {}
    try { $parts += (Get-CimInstance Win32_BaseBoard -ErrorAction SilentlyContinue).SerialNumber } catch {}
    try { $parts += (Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1).ProcessorId } catch {}

    $raw = ($parts | Where-Object { $_ -and $_.Trim() -ne '' }) -join '|'
    if ([string]::IsNullOrWhiteSpace($raw)) {
        # запасной вариант: имя ПК + серийник системного тома
        $raw = "$env:COMPUTERNAME|$((Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$env:SystemDrive'" -ErrorAction SilentlyContinue).VolumeSerialNumber)"
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($raw))
    $hex = ([System.BitConverter]::ToString($hash)).Replace('-','')
    return $hex.Substring(0, 24).ToUpper()
}

# ------------------------- RSA -------------------------------
function Get-PublicRsa {
    $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
    $rsa.FromXmlString($script:PublicKeyXml)
    return $rsa
}

# Собрать строку лицензии (используется ТОЛЬКО генератором KeyGen).
# $PrivateRsa — RSACryptoServiceProvider с приватным ключом.
function New-LicenseString {
    param([object]$Payload, [object]$PrivateRsa)
    $json  = ($Payload | ConvertTo-Json -Compress)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $sig   = $PrivateRsa.SignData($bytes, "SHA256")
    return "$($script:Prefix).$(ConvertTo-Base64Url $bytes).$(ConvertTo-Base64Url $sig)"
}

# Разобрать строку лицензии на части. Возвращает объект или $null.
function Read-LicenseString {
    param([string]$License)
    if ([string]::IsNullOrWhiteSpace($License)) { return $null }
    $p = $License.Trim().Split('.')
    if ($p.Count -ne 3 -or $p[0] -ne $script:Prefix) { return $null }
    try {
        $bytes   = ConvertFrom-Base64Url $p[1]
        $sig     = ConvertFrom-Base64Url $p[2]
        $json    = [System.Text.Encoding]::UTF8.GetString($bytes)
        $payload = $json | ConvertFrom-Json
        return [pscustomobject]@{ Payload = $payload; Bytes = $bytes; Sig = $sig }
    } catch { return $null }
}

# Проверить ключ: формат -> подпись -> отзыв -> срок.
# Возвращает @{ Ok; Reason; Payload }. HWID здесь НЕ проверяется.
function Test-LicenseValid {
    param([string]$License)
    $parsed = Read-LicenseString $License
    if ($null -eq $parsed) { return @{ Ok = $false; Reason = "Неверный формат ключа"; Payload = $null } }

    $rsa = Get-PublicRsa
    if (-not $rsa.VerifyData($parsed.Bytes, "SHA256", $parsed.Sig)) {
        return @{ Ok = $false; Reason = "Ключ недействителен (подпись не совпадает)"; Payload = $null }
    }
    $pl = $parsed.Payload
    if ($script:RevokedIds -contains $pl.id) {
        return @{ Ok = $false; Reason = "Ключ отозван"; Payload = $pl }
    }
    if ($pl.exp) {
        try {
            if ([datetime]::ParseExact($pl.exp, "yyyy-MM-dd", $null) -lt (Get-Date).Date) {
                return @{ Ok = $false; Reason = "Срок лицензии истёк ($($pl.exp))"; Payload = $pl }
            }
        } catch {}
    }
    return @{ Ok = $true; Reason = "OK"; Payload = $pl }
}

# ------------------------- Активация -------------------------
function Get-ActivationPath {
    $dir = Join-Path $env:ProgramData "WinOptimizer"
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return (Join-Path $dir "activation.dat")
}

# Проверить, активирован ли продукт на этом ПК (без запроса).
function Test-Activated {
    $file = Get-ActivationPath
    if (-not (Test-Path $file)) { return $false }
    try { $act = Get-Content $file -Raw | ConvertFrom-Json } catch { return $false }

    $v = Test-LicenseValid $act.license
    if (-not $v.Ok) { return $false }

    $current = Get-HardwareId
    $pl = $v.Payload

    # node-locked: ключ жёстко привязан к железу
    if ($pl.hwid) { return ($pl.hwid -eq $current) }

    # мягкая привязка: сверяем с зафиксированным при активации HWID
    return ($act.hwid -eq $current)
}

# Записать файл активации.
function Save-Activation {
    param([string]$License, [string]$Hwid)
    $obj = [pscustomobject]@{
        license     = $License
        hwid        = $Hwid
        activatedAt = (Get-Date).ToString("s")
    }
    $obj | ConvertTo-Json | Set-Content -Path (Get-ActivationPath) -Encoding UTF8
}

# Главная точка входа для приложения.
# Возвращает $true, если можно запускать; $false — если нет.
function Invoke-Activation {
    param([int]$MaxTries = 3)

    if (Test-Activated) { return $true }

    $current = Get-HardwareId
    Write-Title "АКТИВАЦИЯ"
    Write-Host "  Этот ПК ещё не активирован." -ForegroundColor Yellow
    Write-Host "  Ваш код оборудования (HWID):" -ForegroundColor Gray
    Write-Host "      $current" -ForegroundColor Cyan
    Write-Host "  (для привязанного ключа отправьте этот HWID продавцу)" -ForegroundColor DarkGray
    Write-Host ""

    for ($i = 1; $i -le $MaxTries; $i++) {
        $key = Read-Host "  Введите лицензионный ключ"
        $v = Test-LicenseValid $key
        if (-not $v.Ok) {
            Write-Err $v.Reason
            continue
        }
        $pl = $v.Payload
        if ($pl.hwid -and $pl.hwid -ne $current) {
            Write-Err "Этот ключ привязан к другому ПК."
            continue
        }
        Save-Activation -License $key.Trim() -Hwid $current
        Write-Ok "Активация успешна. Спасибо за покупку!"
        Start-Sleep 1
        return $true
    }
    Write-Err "Превышено число попыток. Запустите снова с действительным ключом."
    return $false
}

# ============================================================
#  WinOptimizer - Cleanup.psm1
#  Очистка мусора. Все цели безопасны: временные файлы,
#  кэш обновлений, корзина, эскизы, (опц.) кэш браузеров.
#  Сначала показывает, сколько освободится, потом удаляет.
# ============================================================


# Возвращает список безопасных целей очистки.
# Каждая цель: Name (описание) + Path (папка).
function Get-CleanupTargets {
    $targets = @(
        [pscustomobject]@{ Name = "Временные файлы пользователя"; Path = $env:TEMP }
        [pscustomobject]@{ Name = "Временные файлы Windows";       Path = (Join-Path $env:windir "Temp") }
        [pscustomobject]@{ Name = "Кэш обновлений Windows";        Path = (Join-Path $env:windir "SoftwareDistribution\Download") }
        [pscustomobject]@{ Name = "Отчёты об ошибках Windows";     Path = (Join-Path $env:ProgramData "Microsoft\Windows\WER\ReportQueue") }
        [pscustomobject]@{ Name = "Кэш доставки обновлений";       Path = (Join-Path $env:windir "Logs\CBS") }
    )

    # Кэш браузеров (добавляем только если папка существует)
    $browserCaches = @(
        @{ Name = "Кэш Google Chrome";  Path = "$env:LOCALAPPDATA\Google\Chrome\User Data\Default\Cache" }
        @{ Name = "Кэш Microsoft Edge"; Path = "$env:LOCALAPPDATA\Microsoft\Edge\User Data\Default\Cache" }
    )
    foreach ($b in $browserCaches) {
        if (Test-Path -LiteralPath $b.Path) {
            $targets += [pscustomobject]@{ Name = $b.Name; Path = $b.Path }
        }
    }
    return $targets
}

# Показывает предварительный отчёт: сколько занимает каждая цель.
function Show-CleanupPreview {
    param([array]$Targets)
    Write-Title "АНАЛИЗ МУСОРА"
    [long]$total = 0
    foreach ($t in $Targets) {
        $size = Get-FolderSize -Path $t.Path
        $total += $size
        $sizeStr = (Format-Size $size).PadLeft(10)
        Write-Host ("  {0}  {1}" -f $sizeStr, $t.Name) -ForegroundColor White
    }
    Write-Host ("-" * 60) -ForegroundColor DarkGray
    Write-Host ("  {0}  ИТОГО можно освободить" -f (Format-Size $total).PadLeft(10)) -ForegroundColor Green
    return $total
}

# Полный цикл очистки: анализ -> подтверждение -> удаление -> корзина.
function Invoke-Cleanup {
    $targets = Get-CleanupTargets
    $estimate = Show-CleanupPreview -Targets $targets

    if ($estimate -le 0) {
        Write-Ok "Мусора почти нет — чистить нечего."
        return
    }

    Write-Host ""
    if (-not (Confirm-Action "Очистить перечисленное?")) {
        Write-Warn "Очистка отменена."
        return
    }

    Write-Title "ОЧИСТКА"
    [long]$freed = 0
    foreach ($t in $targets) {
        Write-Info "Чищу: $($t.Name)"
        $freed += Clear-PathContents -Path $t.Path
    }

    # Корзина — отдельной командой
    try {
        Clear-RecycleBin -Force -ErrorAction Stop
        Write-Ok "Корзина очищена."
    } catch {
        Write-Info "Корзина уже пуста или недоступна."
    }

    Write-Host ""
    Write-Ok ("Готово. Освобождено примерно: {0}" -f (Format-Size $freed))
}

# Очистка хранилища компонентов через DISM (безопасно, системная команда).
# Убирает старые версии обновлений из WinSxS. Требует админа.
# Показывает, что делалось и сколько места освободилось на системном диске.
function Invoke-ComponentCleanup {
    Write-Title "ОЧИСТКА ХРАНИЛИЩА КОМПОНЕНТОВ (DISM)"
    if (-not (Test-IsAdmin)) {
        Write-Warn "Нужны права администратора. Запусти инструмент от имени администратора."
        return
    }

    $driveLetter = $env:SystemDrive.TrimEnd(':')
    try { $before = [long](Get-PSDrive $driveLetter -ErrorAction Stop).Free } catch { $before = $null }

    Write-Info "Что будет сделано: удаление устаревших (замещённых обновлениями) версий"
    Write-Info "компонентов Windows из хранилища WinSxS. Активные компоненты не трогаются."
    Write-Host ""

    # Предварительный анализ хранилища (размер и рекомендация DISM)
    Write-Info "Анализирую хранилище компонентов..."
    try {
        $analyze = & dism.exe /Online /Cleanup-Image /AnalyzeComponentStore 2>&1
        $analyze | Where-Object {
            $_ -match 'Component Store|Reclaimable|Recommended|хранилищ|подлежащ|Рекоменд|очистк'
        } | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
    } catch { }

    Write-Host ""
    Write-Info "Удаляю старые версии компонентов. Это может занять несколько минут..."
    try {
        & dism.exe /Online /Cleanup-Image /StartComponentCleanup | Out-Host
    } catch {
        Write-Err "DISM завершился с ошибкой: $($_.Exception.Message)"
        return
    }

    Write-Host ""
    Write-Ok "Очистка хранилища компонентов завершена."
    Write-Info "Удалены устаревшие версии компонентов Windows (папка WinSxS)."

    if ($null -ne $before) {
        try {
            $after = [long](Get-PSDrive $driveLetter -ErrorAction Stop).Free
            $freed = $after - $before
            if ($freed -gt 0) {
                Write-Ok ("Освобождено на диске {0}: {1}" -f $env:SystemDrive, (Format-Size $freed))
            } else {
                Write-Info "Дополнительно места не освободилось — хранилище уже было оптимизировано."
            }
        } catch {
            Write-Info "Свободное место на диске оценить не удалось."
        }
    }
}


# ============================================================
#  WinOptimizer - главный файл запуска
#  Текстовое меню в PowerShell.
#  Запуск:  правый клик -> "Запустить с помощью PowerShell"
#           или:  powershell -ExecutionPolicy Bypass -File WinOptimizer.ps1
# ============================================================

$ProductName = "WinOptimizer"
$Version     = "1.0.0"


# --- Проверка лицензии -----------------------------------------------------
# Без действительного ключа (привязанного к этому ПК) дальше не пускаем.
if (-not (Invoke-Activation)) {
    Read-Host "`n  Enter для выхода"
    exit
}

# --- Заставка --------------------------------------------------------------
function Show-Banner {
    Clear-Host
    Write-Host ""
    Write-Host "   __      __ _        ___        _   _       _              " -ForegroundColor Cyan
    Write-Host "   \ \    / /(_) _ _  / _ \ _ __ | |_(_) _ __(_) ___ ___ _ _ " -ForegroundColor Cyan
    Write-Host "    \ \/\/ / | || ' \| (_) | '_ \|  _| || '  \ |(_ // -_) '_|" -ForegroundColor Cyan
    Write-Host "     \_/\_/  |_||_||_|\___/| .__/ \__|_||_|_|_|/__|\___|_|  " -ForegroundColor Cyan
    Write-Host "                           |_|                              " -ForegroundColor Cyan
    Write-Host "        $ProductName  v$Version" -ForegroundColor DarkCyan
    Write-Host ""
}

# --- Главное меню ----------------------------------------------------------
function Show-Menu {
    Show-Banner
    Write-Host "  [1]  Анализ и очистка мусора" -ForegroundColor White
    Write-Host "  [2]  Глубокая очистка хранилища компонентов (DISM)" -ForegroundColor White
    Write-Host "  [3]  Оптимизация производительности      (скоро)" -ForegroundColor DarkGray
    Write-Host "  [4]  Сеть: сброс DNS                      (скоро)" -ForegroundColor DarkGray
    Write-Host "  [5]  Информация о системе                 (скоро)" -ForegroundColor DarkGray
    Write-Host ""
    Write-Host "  [0]  Выход" -ForegroundColor White
    Write-Host ""
}

Install-Self

# --- Цикл меню -------------------------------------------------------------
do {
    Show-Menu
    $choice = Read-Host "  Выбор"
    switch ($choice) {
        '1' { Invoke-Cleanup;          Read-Host "`n  Enter для возврата в меню" }
        '2' { Invoke-ComponentCleanup; Read-Host "`n  Enter для возврата в меню" }
        '3' { Write-Warn "Модуль в разработке.";  Start-Sleep 1 }
        '4' { Write-Warn "Модуль в разработке.";  Start-Sleep 1 }
        '5' { Write-Warn "Модуль в разработке.";  Start-Sleep 1 }
        '0' { break }
        default { Write-Warn "Неверный выбор."; Start-Sleep 1 }
    }
} while ($choice -ne '0')

Write-Host "`n  Спасибо за использование $ProductName!" -ForegroundColor Cyan

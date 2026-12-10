<#
  Полная установка WAP Gemini на Windows:
  WSL2 + Docker Desktop -> .env -> сборка контейнера -> запуск -> проверка -> правило брандмауэра.

  Использование (или просто двойной клик по install.bat):
    powershell -ExecutionPolicy Bypass -File install.ps1 [-ApiKey KEY] [-Password PASS] [-Port 8080] [-Model gemini-2.5-flash] [-Yes]

  Повторный запуск безопасен: обновит образ и перезапустит контейнер.
#>
param(
    [string]$ApiKey = $env:GEMINI_API_KEY,
    [string]$Password = $env:WAP_PASSWORD,
    [string]$Port = "",
    [string]$Model = "",
    [switch]$Yes
)

$ErrorActionPreference = "Continue"
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
$AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $AppDir

function Step($m) { Write-Host "==> $m" -ForegroundColor Green }
function Warn($m) { Write-Host "[!] $m" -ForegroundColor Yellow }
function Die($m)  { Write-Host "[x] $m" -ForegroundColor Red; if (-not $Yes) { Read-Host "Enter — выход" | Out-Null }; exit 1 }

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

$DockerBin = "C:\Program Files\Docker\Docker\resources\bin"
$DockerExe = "C:\Program Files\Docker\Docker\Docker Desktop.exe"
if ((Test-Path $DockerBin) -and ($env:Path -notlike "*$DockerBin*")) { $env:Path = "$DockerBin;$env:Path" }
function Test-Cmd($c) { [bool](Get-Command $c -ErrorAction SilentlyContinue) }

# ------------------------------------------------------------ .env helpers
$EnvFile = Join-Path $AppDir ".env"
$Utf8NoBom = New-Object Text.UTF8Encoding $false
function Read-EnvLines { if (Test-Path $EnvFile) { @([IO.File]::ReadAllLines($EnvFile, $Utf8NoBom)) } else { @() } }
function Get-EnvValue($k) {
    $l = Read-EnvLines | Where-Object { $_ -match "^$k=" } | Select-Object -Last 1
    if ($l) { $l.Substring($k.Length + 1) } else { "" }
}
function Set-EnvValue($k, $v) {
    $lines = @(Read-EnvLines | Where-Object { $_ -notmatch "^$k=" }) + "$k=$v"
    [IO.File]::WriteAllText($EnvFile, (($lines -join "`n") + "`n"), $Utf8NoBom)
}

# ------------------------------------------------------------ права администратора
$needDocker = -not (Test-Cmd docker)
$portGuess = if ($Port) { $Port } elseif (Get-EnvValue PORT) { Get-EnvValue PORT } else { "8080" }
$ruleName = "WAP Gemini $portGuess"
$needFw = -not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)

if (($needDocker -or $needFw) -and -not (Test-Admin)) {
    Step "Нужны права администратора — перезапуск с повышением"
    $a = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$($MyInvocation.MyCommand.Path)`"")
    if ($ApiKey)   { $a += @("-ApiKey", "`"$ApiKey`"") }
    if ($Password) { $a += @("-Password", "`"$Password`"") }
    if ($Port)     { $a += @("-Port", $Port) }
    if ($Model)    { $a += @("-Model", $Model) }
    if ($Yes)      { $a += "-Yes" }
    try { Start-Process powershell -Verb RunAs -ArgumentList $a -Wait } catch { Die "Повышение прав отменено" }
    exit
}

# ------------------------------------------------------------ WSL2 + Docker Desktop
if ($needDocker) {
    Step "Проверка WSL2"
    $wslOk = $false
    try { wsl.exe --status *> $null; $wslOk = ($LASTEXITCODE -eq 0) } catch {}
    if (-not $wslOk) {
        Step "Установка WSL2 (может потребоваться перезагрузка)"
        wsl.exe --install --no-distribution
        Warn "Если WSL установился впервые — перезагрузите компьютер и запустите install.bat ещё раз."
    }

    Step "Установка Docker Desktop"
    if (Test-Cmd winget) {
        winget install -e --id Docker.DockerDesktop --accept-package-agreements --accept-source-agreements --silent
    } else {
        $inst = Join-Path $env:TEMP "DockerDesktopInstaller.exe"
        Step "Скачивание установщика Docker Desktop"
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest "https://desktop.docker.com/win/main/amd64/Docker%20Desktop%20Installer.exe" -OutFile $inst -UseBasicParsing
        Start-Process $inst -ArgumentList "install", "--quiet", "--accept-license", "--backend=wsl-2" -Wait
    }
    if (-not (Test-Path $DockerBin)) { Die "Docker Desktop не установился. Установите вручную: https://www.docker.com/products/docker-desktop/" }
    $env:Path = "$DockerBin;$env:Path"
    try { net localgroup docker-users "$env:USERNAME" /add *> $null } catch {}
} else {
    Step "Docker уже установлен: $(docker --version)"
}

# ------------------------------------------------------------ запуск Docker Engine
function Test-Engine { try { docker info *> $null; return ($LASTEXITCODE -eq 0) } catch { return $false } }
if (-not (Test-Engine)) {
    Step "Запуск Docker Desktop"
    if (Test-Path $DockerExe) { Start-Process $DockerExe } else { Die "Не найден $DockerExe" }
    $t = 0
    while (-not (Test-Engine)) {
        if ($t -ge 300) { Die "Docker Engine не запустился за 5 минут. Перезагрузите ПК и запустите скрипт снова." }
        Start-Sleep 5; $t += 5; Write-Host -NoNewline "."
    }
    Write-Host ""
}
Step "Docker Engine работает"

# ------------------------------------------------------------ .env
if (-not (Test-Path $EnvFile)) {
    [IO.File]::WriteAllText($EnvFile, ([IO.File]::ReadAllText((Join-Path $AppDir ".env.example")) -replace "`r", ""), $Utf8NoBom)
}
if (-not $ApiKey) { $ApiKey = Get-EnvValue GEMINI_API_KEY }
if (-not $ApiKey -and -not $Yes) { $ApiKey = Read-Host "Введите GEMINI_API_KEY (https://aistudio.google.com/apikey)" }
if (-not $ApiKey) { Die "GEMINI_API_KEY не задан (параметр -ApiKey)" }
Set-EnvValue GEMINI_API_KEY $ApiKey.Trim()

if (-not $Password -and -not (Get-EnvValue WAP_PASSWORD) -and -not $Yes) {
    $Password = Read-Host "Пароль для входа в WAP (Enter — без пароля)"
}
if ($Password) { Set-EnvValue WAP_PASSWORD $Password }
if ($Port)     { Set-EnvValue PORT $Port }
if ($Model)    { Set-EnvValue GEMINI_MODEL $Model }
$AppPort = Get-EnvValue PORT; if (-not $AppPort) { $AppPort = "8080" }

# ------------------------------------------------------------ сборка и запуск
Step "Сборка и запуск контейнера"
docker compose up -d --build --remove-orphans
if ($LASTEXITCODE -ne 0) { Die "docker compose завершился с ошибкой" }

Step "Проверка работоспособности"
$ok = $false
for ($i = 0; $i -lt 30; $i++) {
    try {
        if ((Invoke-WebRequest "http://127.0.0.1:$AppPort/health" -UseBasicParsing -TimeoutSec 3).Content -match "ok") { $ok = $true; break }
    } catch {}
    Start-Sleep 2
}
if (-not $ok) { docker compose logs --tail=50; Die "Сервис не отвечает на порту $AppPort" }

# ------------------------------------------------------------ брандмауэр
$ruleName = "WAP Gemini $AppPort"
if (-not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) {
    if (Test-Admin) {
        New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP -LocalPort $AppPort -Action Allow | Out-Null
        Step "Брандмауэр: открыт порт $AppPort"
    } else {
        Warn "Порт $AppPort не открыт в брандмауэре (нужны права администратора)"
    }
}

$ip = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
       Where-Object { $_.IPAddress -notmatch "^(127\.|169\.254\.)" -and $_.InterfaceAlias -notmatch "vEthernet|WSL|Loopback" } |
       Select-Object -First 1).IPAddress
if (-not $ip) { $ip = "<IP-компьютера>" }

Write-Host ""
Write-Host "Готово! WAP Gemini запущен." -ForegroundColor Green
Write-Host "  Телефон:  http://${ip}:$AppPort/"
Write-Host "  WML:      http://${ip}:$AppPort/wml"
Write-Host "  Логи:     docker compose logs -f   (в папке $AppDir)"
Write-Host "  Стоп:     docker compose down"
if (-not $Yes) { Read-Host "Enter — выход" | Out-Null }

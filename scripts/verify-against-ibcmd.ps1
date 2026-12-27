<#
.SYNOPSIS
    Сверка konflow-engine.exe со штатным ibcmd на вашей конфигурации (.cf, файловой 1Cv8.1CD или MS SQL).
    Работает строго в режиме read-only: исходная база не изменяется.

.EXAMPLE
    .\verify-against-ibcmd.ps1 -Engine .\konflow-engine.exe -Ibcmd "C:\Program Files\1cv8\8.3.27.2214\bin\ibcmd.exe" -Cf "D:\path\1cv8.cf" -PlatformVersion "8.3.27.2214"

.EXAMPLE
    .\verify-against-ibcmd.ps1 -Engine .\konflow-engine.exe -Ibcmd "C:\Program Files\1cv8\8.3.27.2214\bin\ibcmd.exe" -FileBase "D:\path\ib" -PlatformVersion "8.3.27.2214"

.EXAMPLE
    .\verify-against-ibcmd.ps1 -Engine .\konflow-engine.exe -Ibcmd "C:\Program Files\1cv8\8.5.1.1529\bin\ibcmd.exe" -SqlServer "localhost" -SqlDatabase "my_db" -PlatformVersion "8.5.1.1529"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Engine,
    [Parameter(Mandatory = $true)][string]$Ibcmd,
    [Parameter(Mandatory = $true)][string]$PlatformVersion,
    [string]$Cf,
    [string]$FileBase,
    [string]$SqlServer,
    [string]$SqlDatabase,
    [string]$SqlUser,
    [string]$WorkDir = (Join-Path ([System.IO.Path]::GetTempPath()) "konflow-engine-verify"),
    [switch]$KeepFiles
)

$ErrorActionPreference = 'Stop'

$modes = @($Cf, $FileBase, $SqlServer) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
if ($modes.Count -ne 1) {
    throw "Укажите ровно один источник: -Cf, -FileBase или -SqlServer (вместе с -SqlDatabase)."
}
if ($SqlServer -and [string]::IsNullOrWhiteSpace($SqlDatabase)) {
    throw "Для MS SQL укажите -SqlDatabase."
}
if (-not (Test-Path $Engine)) { throw "Не найден движок: $Engine" }
if (-not (Test-Path $Ibcmd))  { throw "Не найден ibcmd: $Ibcmd" }

New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$refDir    = Join-Path $WorkDir "ref-ibcmd"
$engDir    = Join-Path $WorkDir "out-engine"
$ibDataDir = Join-Path $WorkDir "ibcmd-data"
$tmpIb     = Join-Path $WorkDir "tmp-ib"
$report    = Join-Path $WorkDir "engine-report.json"

foreach ($d in @($refDir, $engDir, $ibDataDir, $tmpIb)) {
    if (Test-Path $d) { Remove-Item -Recurse -Force $d }
}
New-Item -ItemType Directory -Force -Path $ibDataDir | Out-Null

try {
    # 1. Эталонная выгрузка через ibcmd
    Write-Host "[1/2] Запуск штатного ibcmd..." -ForegroundColor Cyan
    $swStd = [System.Diagnostics.Stopwatch]::StartNew()
    if ($Cf) {
        New-Item -ItemType Directory -Force -Path $tmpIb | Out-Null
        & $Ibcmd infobase "--data=$ibDataDir" create "--db-path=$tmpIb" --create-database "--load=$Cf"
        if ($LASTEXITCODE -ne 0) { throw "ibcmd infobase create завершился с кодом $LASTEXITCODE" }
        & $Ibcmd config "--data=$ibDataDir" export "--db-path=$tmpIb" $refDir
    } elseif ($FileBase) {
        & $Ibcmd config "--data=$ibDataDir" export "--db-path=$FileBase" $refDir
    } else {
        $ibArgs = @("config", "--data=$ibDataDir", "export", "--dbms=MSSQLServer", "--db-server=$SqlServer", "--db-name=$SqlDatabase")
        if ($SqlUser) {
            $ibArgs += "--db-user=$SqlUser"
            if ($env:KONFLOW_ENGINE_DB_PASSWORD) { $ibArgs += "--db-pwd=$env:KONFLOW_ENGINE_DB_PASSWORD" }
        }
        $ibArgs += $refDir
        & $Ibcmd @ibArgs
    }
    $swStd.Stop()
    if ($LASTEXITCODE -ne 0) { throw "ibcmd config export завершился с кодом $LASTEXITCODE" }
    if ($Cf) {
        # ConfigDumpInfo.xml отражает состояние временной базы, в эталон CF не входит
        Remove-Item (Join-Path $refDir "ConfigDumpInfo.xml") -ErrorAction SilentlyContinue
    }
    Write-Host ("      ibcmd: {0:N2} с" -f $swStd.Elapsed.TotalSeconds) -ForegroundColor Green

    # 2. Выгрузка движком + побайтная сверка
    Write-Host "[2/2] Запуск konflow-engine..." -ForegroundColor Cyan
    if ($Cf) {
        $engArgs = @("cf-export", "--file=$Cf", "--out=$engDir", "--platform-version=$PlatformVersion", "--compare=$refDir", "--json-report=$report")
    } elseif ($FileBase) {
        $engArgs = @("dump", "--file-base=$FileBase", "--out=$engDir", "--platform-version=$PlatformVersion", "--compare=$refDir", "--json-report=$report")
    } else {
        $engArgs = @("dump", "--sql-server=$SqlServer", "--sql-database=$SqlDatabase", "--dbms=mssql", "--out=$engDir", "--platform-version=$PlatformVersion", "--compare=$refDir", "--json-report=$report")
        if ($SqlUser) { $engArgs += "--sql-user=$SqlUser" }
    }

    $swEng = [System.Diagnostics.Stopwatch]::StartNew()
    & $Engine @engArgs
    $engExit = $LASTEXITCODE
    $swEng.Stop()

    Write-Host ""
    Write-Host "=== ИТОГ ===" -ForegroundColor Yellow
    Write-Host ("ibcmd:          {0:N2} с" -f $swStd.Elapsed.TotalSeconds)
    Write-Host ("konflow-engine: {0:N2} с (код возврата {1})" -f $swEng.Elapsed.TotalSeconds, $engExit)
    if ($swEng.Elapsed.TotalSeconds -gt 0 -and $engExit -eq 0) {
        Write-Host ("Ускорение:      {0:N2}×" -f ($swStd.Elapsed.TotalSeconds / $swEng.Elapsed.TotalSeconds))
    }
    if (Test-Path $report) {
        Write-Host "JSON-отчёт:     $report"
    }
    if ($engExit -eq 10) {
        Write-Warning "Движок вернул код 10 (честный отказ). Создайте Issue с содержимым $report — это поможет добавить поддержку формата."
    } elseif ($engExit -ne 0) {
        throw "konflow-engine завершился с кодом $engExit"
    }
}
finally {
    if (-not $KeepFiles) {
        foreach ($d in @($refDir, $engDir, $ibDataDir, $tmpIb)) {
            if (Test-Path $d) { Remove-Item -Recurse -Force $d -ErrorAction SilentlyContinue }
        }
    }
}

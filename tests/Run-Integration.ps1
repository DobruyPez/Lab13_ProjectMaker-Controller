[CmdletBinding()]
param(
    [string]$PlatformExe,
    [switch]$CreateDemo,
    [ValidateRange(5, 600)][int]$TimeoutSeconds = 60,
    [string]$OutputDirectory = [System.IO.Path]::GetTempPath()
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repository = Split-Path -Parent $PSScriptRoot
$utf8 = [System.Text.UTF8Encoding]::new($true)

if (!$PlatformExe) {
    $platformDirectories = @()
    foreach ($programFiles in @($env:ProgramFiles, [Environment]::GetEnvironmentVariable('ProgramFiles(x86)'))) {
        if (!$programFiles) { continue }
        foreach ($edition in @('1cv8', '1cv8t')) {
            $directory = Join-Path $programFiles $edition
            if (Test-Path -LiteralPath $directory -PathType Container) {
                $platformDirectories += Get-ChildItem -LiteralPath $directory -Directory |
                    Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' }
            }
        }
    }
    foreach ($directory in ($platformDirectories | Sort-Object { [version]$_.Name } -Descending)) {
        foreach ($binary in @('1cv8.exe', '1cv8t.exe')) {
            $candidate = Join-Path $directory.FullName "bin\$binary"
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                $PlatformExe = $candidate
                break
            }
        }
        if ($PlatformExe) { break }
    }
}
if (!$PlatformExe) { throw 'Платформа 1С не найдена. Укажите -PlatformExe.' }
$exe = (Get-Item -LiteralPath $PlatformExe).FullName
if ([IO.Path]::GetFileName($exe) -notin @('1cv8.exe','1cv8t.exe')) {
    throw 'Укажите файл Конфигуратора: 1cv8.exe или 1cv8t.exe.'
}
$outputRoot = (Get-Item -LiteralPath $OutputDirectory).FullName
$run = Join-Path $outputRoot ('projectmaker-tests-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($run) | Out-Null
Write-Host "Артефакты прогона: $run"
$database = Join-Path $run 'db'
$source = Join-Path $run 'configuration'
$results = [System.Collections.Generic.List[object]]::new()

function Invoke-OneC {
    param([string]$Step, [string[]]$Arguments)
    $log = Join-Path $run "$Step.log"
    # Start-Process joins arguments into one Windows command line.
    $switches = @('/DisableStartupDialogs', '/DisableStartupMessages', '/Out', ('"' + $log + '"'))
    $process = Start-Process -FilePath $exe -ArgumentList ($Arguments + $switches) -WindowStyle Hidden -PassThru
    try {
        if (!$process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill() } catch [System.InvalidOperationException] {}
            throw "$Step превысил тайм-аут. Журнал: $log"
        }
        if ($process.ExitCode -ne 0) {
            if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Encoding UTF8 | Write-Host }
            throw "$Step завершился с кодом $($process.ExitCode). Журнал: $log"
        }
    } finally { $process.Dispose() }
}

function Invoke-Suite {
    param([string]$Name, [string]$User = '')
    $command = @('ENTERPRISE', ('/F"' + $database + '"'), '/C', ('"' + $Name + '|' + $run + '"'))
    if ($User) { $command += "/N$User" }
    $marker = Join-Path $run "$Name.result.txt"
    try {
        Invoke-OneC $Name $command
        if (!(Test-Path -LiteralPath $marker -PathType Leaf)) { throw "1С не создала файл результата. Журнал: $run\$Name.log" }
        $outcome = [IO.File]::ReadAllText($marker).Trim()
        if ($outcome -ne 'OK') { throw $outcome }
        $results.Add([pscustomobject]@{ suite = $Name; status = 'passed' })
        Write-Host "PASS $Name"
    } catch {
        $results.Add([pscustomobject]@{ suite = $Name; status = 'failed'; message = $_.Exception.Message })
        Write-Host "FAIL $Name — $($_.Exception.Message)"
        return $false
    }
    return $true
}

try {
    Copy-Item -LiteralPath (Join-Path $repository 'configuration') -Destination $source -Recurse
    $commonMetadata = Join-Path $source 'CommonModules\УчетЗадач.xml'
    $commonXml = [IO.File]::ReadAllText($commonMetadata)
    if (!$commonXml.Contains('<ServerCall>false</ServerCall>')) {
        throw 'Ожидался внутренний серверный модуль УчетЗадач. Проверьте подключение тестового модуля.'
    }
    [IO.File]::WriteAllText($commonMetadata, $commonXml.Replace('<ServerCall>false</ServerCall>', '<ServerCall>true</ServerCall>'), $utf8)
    $commonModule = Join-Path $source 'CommonModules\УчетЗадач\Ext\Module.bsl'
    foreach ($part in @('Fixtures.bsl', 'Workflow.bsl', 'Access.bsl', 'Workload.bsl', 'Summary.bsl', 'Demo.bsl', 'Dispatch.bsl')) {
        [IO.File]::AppendAllText($commonModule, [Environment]::NewLine + [IO.File]::ReadAllText((Join-Path $PSScriptRoot $part)), $utf8)
    }
    $startup = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'TestClient.bsl'))
    [IO.File]::WriteAllText((Join-Path $source 'Ext\ManagedApplicationModule.bsl'), $startup, $utf8)

    Invoke-OneC 'create' @('CREATEINFOBASE', ('File="' + $database + '"'))
    $designer = @('DESIGNER', ('/F"' + $database + '"'))
    Invoke-OneC 'load' ($designer + @('/LoadConfigFromFiles', ('"' + $source + '"')))
    Invoke-OneC 'update' ($designer + @('/UpdateDBCfg', '-WarningsAsErrors'))
    Invoke-OneC 'syntax' ($designer + @('/CheckConfig', '-ConfigLogIntegrity', '-CheckModules', '-Server', '-ThinClientManagedApplication'))
    $results.Add([pscustomobject]@{ suite = 'syntax'; status = 'passed' })
    Write-Host 'PASS syntax'

    if (!(Invoke-Suite 'bootstrap')) { throw 'Не удалось создать администратора тестовой базы.' }
    if ($CreateDemo) {
        if (!(Invoke-Suite 'demo' 'testadmin')) { throw 'Не удалось подготовить демонстрационные данные.' }
        $production = Join-Path $repository 'configuration'
        $adminDesigner = $designer + @('/Ntestadmin')
        Invoke-OneC 'demo-restore' ($adminDesigner + @('/LoadConfigFromFiles', ('"' + $production + '"')))
        Invoke-OneC 'demo-update' ($adminDesigner + @('/UpdateDBCfg', '-WarningsAsErrors'))
        Invoke-OneC 'demo-check' ($adminDesigner + @('/CheckConfig', '-ConfigLogIntegrity', '-CheckModules', '-Server', '-ThinClientManagedApplication'))
        $results.Add([pscustomobject]@{ suite = 'demo-production-configuration'; status = 'passed' })
        Write-Host "Демонстрационная ИБ: $database"
        return
    }
    if (!(Invoke-Suite 'seed' 'testadmin')) { throw 'Не удалось подготовить контрольные данные.' }

    $failed = 0
    foreach ($suite in @(
        @{ Name = 'workflow'; User = 'testadmin' },
        @{ Name = 'access-manager'; User = 'testmanager' },
        @{ Name = 'access-worker'; User = 'testworker' },
        @{ Name = 'access-unmapped'; User = 'testunmapped' },
        @{ Name = 'workload-admin'; User = 'testadmin' },
        @{ Name = 'workload-manager'; User = 'testmanager' },
        @{ Name = 'workload-worker'; User = 'testworker' },
        @{ Name = 'workload-unmapped'; User = 'testunmapped' },
        @{ Name = 'summary-admin'; User = 'testadmin' },
        @{ Name = 'summary-manager'; User = 'testmanager' },
        @{ Name = 'forms-manager'; User = 'testmanager' },
        @{ Name = 'forms-worker'; User = 'testworker' }
    )) {
        if (!(Invoke-Suite $suite.Name $suite.User)) { $failed++ }
    }
    if ($failed) { throw "Не прошли проверки: $failed. См. summary.json и файлы *.result.txt в $run" }
} catch {
    $results.Add([pscustomobject]@{ suite = 'run'; status = 'failed'; message = $_.Exception.Message })
    throw
} finally {
    $summary = [ordered]@{ platform = $exe; database = $database; results = @($results.ToArray()) }
    $summary | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $run 'summary.json') -Encoding UTF8
}

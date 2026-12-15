# ==============================================================================
# GMS Compose Runtime Adapter Module (PS 5.1 & PowerShell 7+ Compatible)
# ==============================================================================
# Wraps `docker compose -p <ProjectName> -f <ComposeFile>` lifecycle operations
# behind the unified GMS runtime adapter interface.
# ==============================================================================

Set-StrictMode -Version Latest

function Invoke-GmsComposeCommand {
    param(
        [Parameter(Mandatory = $true)][string]$ProjectName,
        [Parameter(Mandatory = $true)][string]$ComposeFile,
        [Parameter(Mandatory = $false)][string]$EnvFilePath = '',
        [Parameter(Mandatory = $true)][Alias('Args')][string[]]$CommandArgs,
        [Parameter(Mandatory = $false)][scriptblock]$DockerExecutor = $null
    )
    $fullArgs = @('compose', '-p', $ProjectName)
    if (-not [string]::IsNullOrWhiteSpace($EnvFilePath)) {
        $fullArgs += @('--env-file', $EnvFilePath)
    }
    $fullArgs += @('-f', $ComposeFile)
    $fullArgs += $CommandArgs

    if ($DockerExecutor) {
        return (& $DockerExecutor ([string[]]$fullArgs))
    }
    if (-not (Get-Command Invoke-GmsNativeProcess -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $PSScriptRoot 'Gms.Runtime.Common.psm1') -Force 3>$null
    }
    $res = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $fullArgs
    $global:LASTEXITCODE = [int]$res.ExitCode
    if ($res.ExitCode -eq 0) { return $res.Stdout }
    if (-not [string]::IsNullOrWhiteSpace($res.Stderr)) {
        if (-not [string]::IsNullOrWhiteSpace($res.Stdout)) {
            return ($res.Stdout.TrimEnd("`r", "`n") + "`n" + $res.Stderr)
        }
        return $res.Stderr
    }
    return $res.Stdout
}

function Assert-GmsComposePreflight {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $false)][switch]$SkipDaemonCheck
    )
    $ProjectName = [string]$Context['ProjectName']
    $ComposeFile = [string]$Context['ComposeFile']
    $EnvFilePath = [string]$Context['EnvFilePath']
    $Spec = $Context['Spec']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    if (-not (Test-Path -LiteralPath $ComposeFile -PathType Leaf)) {
        throw "Compose file not found: $ComposeFile"
    }
    if (-not (Test-Path -LiteralPath $EnvFilePath -PathType Leaf)) {
        throw "Environment file not found: $EnvFilePath"
    }

    if (-not $SkipDaemonCheck) {
        if (-not (Get-Command Test-GmsDockerDaemonReady -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $PSScriptRoot 'Gms.Runtime.Common.psm1') -Force 3>$null
        }
        $daemonProbe = Test-GmsDockerDaemonReady -DockerBinary 'docker' -TimeoutMs 15000 -DockerExecutor $DockerExecutor
        if (-not $daemonProbe.Ready) {
            throw "Docker daemon is not responsive ($($daemonProbe.Reason))."
        }

        $cfgOut = Invoke-GmsComposeCommand -ProjectName $ProjectName -ComposeFile $ComposeFile -EnvFilePath $EnvFilePath -Args @('config', '--quiet') -DockerExecutor $DockerExecutor
        if ($LASTEXITCODE -ne 0) {
            throw "Docker Compose configuration validation failed (Exit=$LASTEXITCODE): $($cfgOut | Out-String)"
        }

        if ($Spec) {
            [void](Assert-GmsExistingMountsAndVolumes -Spec $Spec -DockerExecutor $DockerExecutor)
            [void](Assert-GmsPostgresProtected -Spec $Spec -DockerExecutor $DockerExecutor)
        }
    }

    return [PSCustomObject]@{
        RuntimeMode = 'Compose'
        PreflightOk = $true
        ProjectName = $ProjectName
        ComposeFile = $ComposeFile
    }
}

function Get-GmsComposeServiceContainerIds {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][string]$ServiceName,
        [Parameter(Mandatory = $false)][switch]$IncludeStopped
    )
    $ProjectName = [string]$Context['ProjectName']
    $ComposeFile = [string]$Context['ComposeFile']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }
    $psArgs = @('ps', '-q')
    if ($IncludeStopped) { $psArgs += '-a' }
    $psArgs += $ServiceName
    $raw = (Invoke-GmsComposeCommand -ProjectName $ProjectName -ComposeFile $ComposeFile -Args $psArgs -DockerExecutor $DockerExecutor | Out-String).Trim()
    if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
    return @($raw -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Stop-GmsComposeWriters {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $false)][switch]$ForceKillIfStillRunning,
        [Parameter(Mandatory = $false)][switch]$WarnOnlyOnStopError
    )
    $ProjectName = [string]$Context['ProjectName']
    $ComposeFile = [string]$Context['ComposeFile']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    $stopOut = Invoke-GmsComposeCommand -ProjectName $ProjectName -ComposeFile $ComposeFile -Args @('stop', 'backend', 'migrator') -DockerExecutor $DockerExecutor
    if ($LASTEXITCODE -ne 0) {
        if ($WarnOnlyOnStopError) {
            Write-Host "  [WARN] docker compose stop reported non-zero ($LASTEXITCODE): $($stopOut | Out-String)" -ForegroundColor Yellow
        } else {
            throw "Failed to stop database writer services (backend, migrator): $($stopOut | Out-String)"
        }
    }

    $psOut = Invoke-GmsComposeCommand -ProjectName $ProjectName -ComposeFile $ComposeFile -Args @('ps', '--services', '--filter', 'status=running') -DockerExecutor $DockerExecutor
    $runningWriters = @($psOut | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^(backend|migrator)$' })
    if ($runningWriters.Count -gt 0) {
        if ($ForceKillIfStillRunning) {
            Write-Host "  [WARN] Writer services ($($runningWriters -join ', ')) still running. Enforcing kill..." -ForegroundColor Yellow
            [void](Invoke-GmsComposeCommand -ProjectName $ProjectName -ComposeFile $ComposeFile -Args @('kill', 'backend', 'migrator') -DockerExecutor $DockerExecutor)
        } else {
            throw "CRITICAL WRITER SHUTDOWN FAILURE: Writer services ($($runningWriters -join ', ')) are still reported as running after stop command."
        }
    }
    return $true
}

function Invoke-GmsComposeMigrator {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][string[]]$CommandArgs
    )
    $ProjectName = [string]$Context['ProjectName']
    $ComposeFile = [string]$Context['ComposeFile']
    $EnvFilePath = [string]$Context['EnvFilePath']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    $runArgs = @('run', '--rm', 'migrator') + $CommandArgs
    return (Invoke-GmsComposeCommand -ProjectName $ProjectName -ComposeFile $ComposeFile -EnvFilePath $EnvFilePath -Args $runArgs -DockerExecutor $DockerExecutor)
}

function Deploy-GmsComposeServices {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context
    )
    $ProjectName = [string]$Context['ProjectName']
    $ComposeFile = [string]$Context['ComposeFile']
    $EnvFilePath = [string]$Context['EnvFilePath']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    $out = Invoke-GmsComposeCommand -ProjectName $ProjectName -ComposeFile $ComposeFile -EnvFilePath $EnvFilePath -Args @('up', '-d', '--no-build', '--remove-orphans') -DockerExecutor $DockerExecutor
    if ($LASTEXITCODE -ne 0) {
        throw "Docker compose up terminated with error code ${LASTEXITCODE}: $($out | Out-String)"
    }
    return $out
}

function Test-GmsComposeHealth {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $false)][bool]$RequireFrontend = $true,
        [Parameter(Mandatory = $false)][bool]$RequireNginx = $false,
        [Parameter(Mandatory = $false)][int]$PgMaxAttempts = 20,
        [Parameter(Mandatory = $false)][int]$BackendMaxAttempts = 15
    )
    $ProjectName = [string]$Context['ProjectName']
    $ComposeFile = [string]$Context['ComposeFile']
    $EnvFilePath = [string]$Context['EnvFilePath']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    $pgHealthy = $false
    for ($i = 0; $i -lt $PgMaxAttempts; $i++) {
        $pgIds = @(Get-GmsComposeServiceContainerIds -Context $Context -ServiceName 'postgres')
        if ($pgIds.Count -gt 0) {
            $st = if ($DockerExecutor) { (& $DockerExecutor @('inspect', '--format={{.State.Health.Status}}', $pgIds[0]) | Out-String).Trim() } else { (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format={{.State.Health.Status}}', $pgIds[0]) -TimeoutMs 15000).Stdout.Trim() }
            if ($st -eq 'healthy') { $pgHealthy = $true; break }
        }
        Start-Sleep -Seconds 5
    }
    if (-not $pgHealthy) { throw "PostgreSQL database container failed to reach healthy state after retries." }

    $beReady = $false
    for ($i = 0; $i -lt $BackendMaxAttempts; $i++) {
        $beIds = @(Get-GmsComposeServiceContainerIds -Context $Context -ServiceName 'backend')
        if ($beIds.Count -gt 0) {
            $st = if ($DockerExecutor) { (& $DockerExecutor @('inspect', '--format={{.State.Health.Status}}', $beIds[0]) | Out-String).Trim() } else { (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format={{.State.Health.Status}}', $beIds[0]) -TimeoutMs 15000).Stdout.Trim() }
            if ($st -eq 'healthy') { $beReady = $true; break }
        }
        Start-Sleep -Seconds 4
    }
    if (-not $beReady) { throw "GMS Backend NestJS service failed to reach healthy state after retries." }

    $feIds = @(Get-GmsComposeServiceContainerIds -Context $Context -ServiceName 'frontend')
    if ($feIds.Count -gt 0) {
        $feHealth = if ($DockerExecutor) { (& $DockerExecutor @('inspect', '--format={{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}', $feIds[0]) | Out-String).Trim() } else { (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format={{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}', $feIds[0]) -TimeoutMs 15000).Stdout.Trim() }
        if ($feHealth -ne 'healthy' -and $feHealth -ne 'running') {
            throw "GMS Frontend service container is not healthy (Status: $feHealth)."
        }
    } elseif ($RequireFrontend) {
        throw "GMS Frontend service container was not found in compose stack."
    }

    $ngIds = @(Get-GmsComposeServiceContainerIds -Context $Context -ServiceName 'nginx-proxy')
    if ($ngIds.Count -eq 0) { $ngIds = @(Get-GmsComposeServiceContainerIds -Context $Context -ServiceName 'nginx') }
    if ($ngIds.Count -gt 0) {
        $ngHealth = if ($DockerExecutor) { (& $DockerExecutor @('inspect', '--format={{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}', $ngIds[0]) | Out-String).Trim() } else { (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format={{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}', $ngIds[0]) -TimeoutMs 15000).Stdout.Trim() }
        if ($ngHealth -ne 'healthy' -and $ngHealth -ne 'running') {
            throw "GMS Nginx reverse proxy container is not healthy (Status: $ngHealth)."
        }
    } elseif ($RequireNginx) {
        throw "GMS Nginx reverse proxy container was not found in compose stack."
    }

    return [PSCustomObject]@{
        PostgresHealthy = $true
        BackendHealthy  = $true
        FrontendHealthy = ($feIds.Count -gt 0)
        NginxContainerId = if ($ngIds.Count -gt 0) { $ngIds[0] } else { '' }
    }
}

Export-ModuleMember -Function @(
    'Invoke-GmsComposeCommand',
    'Assert-GmsComposePreflight',
    'Get-GmsComposeServiceContainerIds',
    'Stop-GmsComposeWriters',
    'Invoke-GmsComposeMigrator',
    'Deploy-GmsComposeServices',
    'Test-GmsComposeHealth'
)

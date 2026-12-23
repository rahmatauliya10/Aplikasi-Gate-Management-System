# ==============================================================================
# GMS Compose Runtime Adapter Module (PS 5.1 & PowerShell 7+ Compatible)
# ==============================================================================
# Wraps `docker compose -p <ProjectName> -f <ComposeFile>` lifecycle operations
# behind the unified GMS runtime adapter interface.
#
# When $Context['Spec'] is provided (and UseLegacyStaticCompose is not set), this
# adapter generates a scoped, least-privilege Compose JSON specification on the
# fly directly from the validated declarative runtime specification and verified
# immutable @sha256 image digests:
#   - Networks and persistent volumes are declared `external: true` so Compose
#     never deletes or recreates protected PostgreSQL, Nginx, uploads, logs, or
#     backup storage.
#   - Only target application services (`backend`, `frontend`) are replaced via
#     `docker compose up -d --no-deps --no-build --pull never --wait`.
#   - Legacy Standalone DockerCli containers transitioning to Compose for the
#     first time are staged safely to `<name>-legacy-<hex>`; already Compose-owned
#     containers are NEVER renamed during updates or rollbacks.
# ==============================================================================

Set-StrictMode -Version Latest

function Resolve-GmsComposeHelperModules {
    if (-not (Get-Command Invoke-GmsNativeProcess -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $PSScriptRoot 'Gms.Runtime.Common.psm1') -Force -DisableNameChecking 3>$null
    }
    if (-not (Get-Command Build-GmsServiceEnvironmentMap -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $PSScriptRoot 'Gms.Runtime.DockerCli.psm1') -Force -DisableNameChecking 3>$null
    }
}

function Invoke-GmsComposeCommand {
    param(
        [Parameter(Mandatory = $true)][string]$ProjectName,
        [Parameter(Mandatory = $true)][string]$ComposeFile,
        [Parameter(Mandatory = $false)][string]$EnvFilePath = '',
        [Parameter(Mandatory = $true)][Alias('Args')][string[]]$CommandArgs,
        [Parameter(Mandatory = $false)][scriptblock]$DockerExecutor = $null,
        [Parameter(Mandatory = $false)][int]$TimeoutMs = 180000
    )
    Resolve-GmsComposeHelperModules
    $fullArgs = @('compose', '-p', $ProjectName)
    if (-not [string]::IsNullOrWhiteSpace($EnvFilePath)) {
        $fullArgs += @('--env-file', $EnvFilePath)
    }
    $fullArgs += @('-f', $ComposeFile)
    $fullArgs += $CommandArgs

    if ($DockerExecutor) {
        return (& $DockerExecutor ([string[]]$fullArgs))
    }
    $res = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $fullArgs -TimeoutMs $TimeoutMs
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

function Test-GmsUseSpecDrivenCompose {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    if ($Context.ContainsKey('UseLegacyStaticCompose') -and [bool]$Context['UseLegacyStaticCompose']) {
        return $false
    }
    return ($null -ne $Context['Spec'] -and $Context['Spec'] -is [System.Collections.IDictionary] -and $Context['Spec'].Contains('services'))
}

function Build-GmsSpecDrivenComposeObject {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $false)][string[]]$ServicesToInclude = @('backend', 'frontend'),
        [Parameter(Mandatory = $false)][switch]$AllowPlaceholderImages,
        [Parameter(Mandatory = $false)][switch]$AllowMissingSecrets
    )
    Resolve-GmsComposeHelperModules
    $Spec = $Context['Spec']
    if ($null -eq $Spec) {
        throw "Build-GmsSpecDrivenComposeObject requires a validated Runtime Specification (Spec)."
    }

    $servicesOut = [ordered]@{}
    $referencedNets = @{}
    $referencedVols = @{}
    $gitSha = if ($Context.ContainsKey('GitSha')) { [string]$Context['GitSha'] } else { '' }

    foreach ($svcName in $ServicesToInclude) {
        if ($svcName -eq 'postgres') {
            throw "CRITICAL POSTGRES PROTECTION: Spec-driven Compose generator must NEVER emit protected 'postgres' service."
        }
        if (-not $Spec['services'].Contains($svcName)) { continue }
        $svc = $Spec['services'][$svcName]

        [string]$imgRef = switch ($svcName) {
            'backend'  { if ($Context.ContainsKey('BackendImage') -and $Context['BackendImage']) { [string]$Context['BackendImage'] } elseif ($env:BACKEND_IMAGE) { [string]$env:BACKEND_IMAGE } else { '' } }
            'frontend' { if ($Context.ContainsKey('FrontendImage') -and $Context['FrontendImage']) { [string]$Context['FrontendImage'] } elseif ($env:FRONTEND_IMAGE) { [string]$env:FRONTEND_IMAGE } else { '' } }
            'migrator' { if ($Context.ContainsKey('MigratorImage') -and $Context['MigratorImage']) { [string]$Context['MigratorImage'] } elseif ($env:MIGRATOR_IMAGE) { [string]$env:MIGRATOR_IMAGE } else { '' } }
            default    { if ($svc.Contains('image') -and $svc['image']) { [string]$svc['image'] } else { '' } }
        }
        if ([string]::IsNullOrWhiteSpace($imgRef)) {
            if ($AllowPlaceholderImages -and $svc.Contains('repository') -and -not [string]::IsNullOrWhiteSpace([string]$svc['repository'])) {
                $imgRef = "$([string]$svc['repository']):preflight-placeholder"
            } else {
                throw "Immutable image reference is required for Compose service '$svcName'."
            }
        }

        $svcDef = [ordered]@{
            image          = $imgRef
            pull_policy    = 'never'
            container_name = [string]$svc['containerName']
            restart        = if ($svc.Contains('restartPolicy') -and $svc['restartPolicy']) { [string]$svc['restartPolicy'] } else { 'unless-stopped' }
        }
        if ($svc.Contains('user') -and -not [string]::IsNullOrWhiteSpace([string]$svc['user'])) {
            $svcDef['user'] = [string]$svc['user']
        }
        if ($svc.Contains('command') -and $svc['command'] -and @($svc['command']).Count -gt 0) {
            $svcDef['command'] = @($svc['command'] | ForEach-Object { [string]$_ })
        }
        if ($svc.Contains('securityOpt') -and $svc['securityOpt'] -and @($svc['securityOpt']).Count -gt 0) {
            $svcDef['security_opt'] = @($svc['securityOpt'] | ForEach-Object { [string]$_ })
        }
        if ($svc.Contains('capDrop') -and $svc['capDrop'] -and @($svc['capDrop']).Count -gt 0) {
            $svcDef['cap_drop'] = @($svc['capDrop'] | ForEach-Object { [string]$_ })
        }
        if ($svc.Contains('capAdd') -and $svc['capAdd'] -and @($svc['capAdd']).Count -gt 0) {
            $svcDef['cap_add'] = @($svc['capAdd'] | ForEach-Object { [string]$_ })
        }
        if ($svc.Contains('ports') -and $svc['ports'] -and @($svc['ports']).Count -gt 0) {
            $svcDef['ports'] = @($svc['ports'] | ForEach-Object { [string]$_ })
        }

        $netMap = [ordered]@{}
        foreach ($nk in @($svc['networks'])) {
            $netKey = [string]$nk
            $referencedNets[$netKey] = $true
            $alias = ''
            if ($svc.Contains('networkAliases') -and $svc['networkAliases'] -and $svc['networkAliases'].Contains($netKey)) {
                $alias = [string]$svc['networkAliases'][$netKey]
            } elseif ($svcName -in @('backend', 'frontend', 'migrator', 'nginx-proxy')) {
                $alias = $svcName
            }
            if (-not [string]::IsNullOrWhiteSpace($alias)) {
                $netMap[$netKey] = [ordered]@{ aliases = @($alias) }
            } else {
                $netMap[$netKey] = @{}
            }
        }
        $svcDef['networks'] = $netMap

        if ($svc.Contains('mounts') -and $svc['mounts'] -and @($svc['mounts']).Count -gt 0) {
            $volList = New-Object System.Collections.Generic.List[object]
            foreach ($m in $svc['mounts']) {
                $vk = [string]$m['volumeKey']
                $vDef = $Spec['resolvedVolumes'][$vk]
                $entry = [ordered]@{
                    type      = [string]$vDef['type']
                    source    = if ([string]$vDef['type'] -eq 'volume') { $vk } else { [string]$vDef['source'] }
                    target    = [string]$m['target']
                    read_only = [bool]$m['readOnly']
                }
                if ([string]$vDef['type'] -eq 'volume') {
                    $referencedVols[$vk] = $vDef
                }
                $volList.Add($entry)
            }
            $svcDef['volumes'] = $volList.ToArray()
        }

        if ($svcName -in @('backend', 'migrator')) {
            $envMap = Build-GmsServiceEnvironmentMap -Context $Context -ServiceName $svcName -AllowMissingSecrets:$AllowMissingSecrets
            $envOut = [ordered]@{}
            foreach ($ek in $envMap.Keys) {
                $envOut[$ek] = [string]$envMap[$ek]
            }
            if ($envOut.Count -gt 0) {
                $svcDef['environment'] = $envOut
            }
        } elseif ($svc.Contains('environment') -and $svc['environment'] -and $svc['environment'].Count -gt 0) {
            $envOut = [ordered]@{}
            foreach ($ek in $svc['environment'].Keys) {
                $envOut[$ek] = [string]$svc['environment'][$ek]
            }
            $svcDef['environment'] = $envOut
        }

        if ($svc.Contains('resources') -and $svc['resources']) {
            $res = $svc['resources']
            $limits = [ordered]@{}
            if ($res.Contains('cpus') -and $res['cpus']) { $limits['cpus'] = [string]$res['cpus'] }
            if ($res.Contains('memory') -and $res['memory']) { $limits['memory'] = [string]$res['memory'] }
            $resBlock = [ordered]@{ limits = $limits }
            if ($res.Contains('memoryReservation') -and $res['memoryReservation']) {
                $resBlock['reservations'] = [ordered]@{ memory = [string]$res['memoryReservation'] }
            }
            $svcDef['deploy'] = [ordered]@{ resources = $resBlock }
        }

        if ($svc.Contains('healthcheck') -and $svc['healthcheck'] -and $svc['healthcheck'].Contains('test')) {
            $hc = $svc['healthcheck']
            $hcObj = [ordered]@{
                test     = @($hc['test'] | ForEach-Object { [string]$_ })
                interval = "$([int]$hc['intervalSec'])s"
                timeout  = "$([int]$hc['timeoutSec'])s"
                retries  = [int]$hc['retries']
            }
            if ($hc.Contains('startPeriodSec') -and [int]$hc['startPeriodSec'] -gt 0) {
                $hcObj['start_period'] = "$([int]$hc['startPeriodSec'])s"
            }
            $svcDef['healthcheck'] = $hcObj
        }

        if ($svc.Contains('logging') -and $svc['logging']) {
            $lg = $svc['logging']
            $svcDef['logging'] = [ordered]@{
                driver  = [string]$lg['driver']
                options = [ordered]@{
                    'max-size' = [string]$lg['maxSize']
                    'max-file' = [string]$lg['maxFile']
                }
            }
        }

        # Explicit GMS ownership metadata only; Compose injects real com.docker.compose.* labels cleanly.
        $gmsLabels = Get-GmsContainerOwnershipLabels -Spec $Spec -ServiceName $svcName -RuntimeMode 'Compose' -GitSha $gitSha
        if ($svc.Contains('labels') -and $svc['labels']) {
            foreach ($lk in $svc['labels'].Keys) {
                $gmsLabels[[string]$lk] = [string]$svc['labels'][$lk]
            }
        }
        $svcDef['labels'] = $gmsLabels
        $servicesOut[$svcName] = $svcDef
    }

    $netsOut = [ordered]@{}
    foreach ($nk in $referencedNets.Keys) {
        $netsOut[$nk] = [ordered]@{
            external = $true
            name     = [string]$Spec['networks'][$nk]['name']
        }
    }

    $composeObj = [ordered]@{
        name     = [string]$Spec['projectName']
        services = $servicesOut
        networks = $netsOut
    }
    if ($referencedVols.Count -gt 0) {
        $volsOut = [ordered]@{}
        foreach ($vk in $referencedVols.Keys) {
            $volsOut[$vk] = [ordered]@{
                external = $true
                name     = [string]$referencedVols[$vk]['source']
            }
        }
        $composeObj['volumes'] = $volsOut
    }
    return $composeObj
}

function Write-GmsTransientComposeConfigFiles {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$ComposeObject
    )
    Resolve-GmsComposeHelperModules
    $Spec = $Context['Spec']
    $root = if ($Context.ContainsKey('StateRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Context['StateRoot'])) {
        [string]$Context['StateRoot']
    } elseif ($Spec -and $Spec.Contains('stateRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Spec['stateRoot'])) {
        [string]$Spec['stateRoot']
    } else {
        [string]$Context['WorkspaceRoot']
    }
    $composeDir = [System.IO.Path]::Combine((Get-GmsLockDirectory -WorkspaceRoot $root), 'compose')
    if (-not (Test-Path -LiteralPath $composeDir -PathType Container)) {
        New-Item -Path $composeDir -ItemType Directory -Force | Out-Null
    }
    $uid = [System.Guid]::NewGuid().ToString('N').Substring(0, 12)
    $composeFile = [System.IO.Path]::Combine($composeDir, "gms-compose-$uid.json")
    $emptyEnvFile = [System.IO.Path]::Combine($composeDir, "gms-empty-$uid.env")

    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText($composeFile, ($ComposeObject | ConvertTo-Json -Depth 20), $utf8NoBom)
    [System.IO.File]::WriteAllText($emptyEnvFile, '', $utf8NoBom)
    Protect-GmsRestrictedFileAcl -FilePath $composeFile
    Protect-GmsRestrictedFileAcl -FilePath $emptyEnvFile

    return [PSCustomObject]@{
        ComposeFile  = $composeFile
        EmptyEnvFile = $emptyEnvFile
        Directory    = $composeDir
    }
}

function Remove-GmsTransientComposeConfigFiles {
    param([Parameter(Mandatory = $false)][object]$FilesObj)
    if ($null -eq $FilesObj) { return }
    foreach ($p in @($FilesObj.ComposeFile, $FilesObj.EmptyEnvFile)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$p) -and (Test-Path -LiteralPath ([string]$p) -PathType Leaf)) {
            Remove-Item -LiteralPath ([string]$p) -Force -ErrorAction SilentlyContinue
        }
    }
}

function Assert-GmsComposePreflight {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $false)][switch]$SkipDaemonCheck,
        [Parameter(Mandatory = $false)][switch]$SkipCredentialCheck
    )
    Resolve-GmsComposeHelperModules
    $ProjectName = [string]$Context['ProjectName']
    $ComposeFile = [string]$Context['ComposeFile']
    $EnvFilePath = [string]$Context['EnvFilePath']
    $Spec = $Context['Spec']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }
    $specDriven = Test-GmsUseSpecDrivenCompose -Context $Context

    if (-not $specDriven -and -not (Test-Path -LiteralPath $ComposeFile -PathType Leaf)) {
        throw "Compose file not found: $ComposeFile"
    }
    if (-not (Test-Path -LiteralPath $EnvFilePath -PathType Leaf)) {
        throw "Environment file not found: $EnvFilePath"
    }

    if ($specDriven) {
        $allowMissingSec = [bool]$SkipCredentialCheck
        $compObj = Build-GmsSpecDrivenComposeObject -Context $Context -ServicesToInclude @('backend', 'frontend', 'migrator') -AllowPlaceholderImages -AllowMissingSecrets:$allowMissingSec
        $tmpFiles = $null
        try {
            $tmpFiles = Write-GmsTransientComposeConfigFiles -Context $Context -ComposeObject $compObj
            if (-not $SkipDaemonCheck) {
                $daemonProbe = Test-GmsDockerDaemonReady -DockerBinary 'docker' -TimeoutMs 15000 -DockerExecutor $DockerExecutor
                if (-not $daemonProbe.Ready) {
                    throw "Docker daemon is not responsive ($($daemonProbe.Reason))."
                }
                [void](Ensure-GmsDockerNetworks -Context $Context -DryRun)
                $cfgOut = Invoke-GmsComposeCommand -ProjectName $ProjectName -ComposeFile $tmpFiles.ComposeFile -EnvFilePath $tmpFiles.EmptyEnvFile -Args @('config', '--quiet') -DockerExecutor $DockerExecutor
                if ($LASTEXITCODE -ne 0) {
                    throw "Spec-driven Docker Compose configuration validation failed (Exit=$LASTEXITCODE): $($cfgOut | Out-String)"
                }
                [void](Assert-GmsExistingMountsAndVolumes -Spec $Spec -DockerExecutor $DockerExecutor)
                [void](Assert-GmsPostgresProtected -Spec $Spec -DockerExecutor $DockerExecutor)
            }
        } finally {
            Remove-GmsTransientComposeConfigFiles -FilesObj $tmpFiles
        }
        return [PSCustomObject]@{
            RuntimeMode = 'Compose'
            PreflightOk = $true
            SpecDriven  = $true
            ProjectName = $ProjectName
            SpecPath    = [string]$Spec['specPath']
        }
    }

    if (-not $SkipDaemonCheck) {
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
        SpecDriven  = $false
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
    Resolve-GmsComposeHelperModules
    $ProjectName = [string]$Context['ProjectName']
    $ComposeFile = [string]$Context['ComposeFile']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    if (Test-GmsUseSpecDrivenCompose -Context $Context) {
        $Spec = $Context['Spec']
        if (-not $Spec['services'].Contains($ServiceName)) { return @() }
        $psArgs = @('ps', '-q')
        if ($IncludeStopped) { $psArgs += '-a' }
        $psArgs += @('--filter', "label=com.docker.compose.project=$ProjectName", '--filter', "label=com.docker.compose.service=$ServiceName")
        $raw = (Invoke-GmsDockerCliRaw -Args $psArgs -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($raw)) {
            return @($raw -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        return @()
    }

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
    Resolve-GmsComposeHelperModules
    if (Test-GmsUseSpecDrivenCompose -Context $Context) {
        # Reuse container-level writer stop logic (disables backend restart=no BEFORE stop, stops backend + active migrator, never touches postgres or nginx-proxy)
        return (Stop-GmsDockerCliWriters -Context $Context -ForceKillIfStillRunning:$ForceKillIfStillRunning -WarnOnlyOnStopError:$WarnOnlyOnStopError)
    }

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
    Resolve-GmsComposeHelperModules
    $ProjectName = [string]$Context['ProjectName']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    if (Test-GmsUseSpecDrivenCompose -Context $Context) {
        $Spec = $Context['Spec']
        [void](Ensure-GmsDockerNetworks -Context $Context -NetworkKeys @('db-net'))
        $baseName = [string]$Spec['services']['migrator']['containerName']
        $runName = "$baseName-run-$([System.Guid]::NewGuid().ToString('N').Substring(0, 8))"
        $compObj = Build-GmsSpecDrivenComposeObject -Context $Context -ServicesToInclude @('migrator')
        $tmpFiles = $null
        try {
            $tmpFiles = Write-GmsTransientComposeConfigFiles -Context $Context -ComposeObject $compObj
            $runArgs = @('run', '--rm', '-T', '--no-deps', '--pull', 'never', '--name', $runName, 'migrator') + $CommandArgs
            return (Invoke-GmsComposeCommand -ProjectName $ProjectName -ComposeFile $tmpFiles.ComposeFile -EnvFilePath $tmpFiles.EmptyEnvFile -Args $runArgs -DockerExecutor $DockerExecutor)
        } finally {
            Remove-GmsTransientComposeConfigFiles -FilesObj $tmpFiles
        }
    }

    $ComposeFile = [string]$Context['ComposeFile']
    $EnvFilePath = [string]$Context['EnvFilePath']
    $runArgs = @('run', '--rm', 'migrator') + $CommandArgs
    return (Invoke-GmsComposeCommand -ProjectName $ProjectName -ComposeFile $ComposeFile -EnvFilePath $EnvFilePath -Args $runArgs -DockerExecutor $DockerExecutor)
}

function Invoke-GmsComposeResilientMigrator {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][string[]]$CommandArgs,
        [Parameter(Mandatory = $true)][string]$OperationId,
        [Parameter(Mandatory = $false)][string]$TargetReleaseTag = '',
        [Parameter(Mandatory = $false)][int]$MonitorTimeoutSeconds = 600,
        [Parameter(Mandatory = $false)][int]$PollIntervalSeconds = 2
    )
    Resolve-GmsComposeHelperModules
    $Spec = $Context['Spec']
    if (-not (Test-GmsUseSpecDrivenCompose -Context $Context)) {
        return (Invoke-GmsDockerCliResilientMigrator -Context $Context -CommandArgs $CommandArgs -OperationId $OperationId -TargetReleaseTag $TargetReleaseTag -MonitorTimeoutSeconds $MonitorTimeoutSeconds -PollIntervalSeconds $PollIntervalSeconds)
    }

    $ProjectName = [string]$Context['ProjectName']
    $EffectiveStateRoot = if ($Context.ContainsKey('StateRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Context['StateRoot'])) {
        [string]$Context['StateRoot']
    } elseif ($Spec -and $Spec.Contains('stateRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Spec['stateRoot'])) {
        [string]$Spec['stateRoot']
    } else {
        [string]$Context['WorkspaceRoot']
    }
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    $activeContainers = @(Get-GmsMigratorContainerRuntimeState -Context $Context | Where-Object { $_.Running })
    if ($activeContainers.Count -gt 0) {
        $existing = $activeContainers[0]
        if ($existing.OperationId -eq $OperationId) {
            Write-Host "[GMS Compose Migrator] Re-attaching to running migrator '$($existing.ContainerName)' for Op '$OperationId'..." -ForegroundColor Yellow
            return (Wait-GmsDockerCliResilientMigrator -Context $Context -ContainerName $existing.ContainerName -OperationId $OperationId -TargetReleaseTag $TargetReleaseTag -MonitorTimeoutSeconds $MonitorTimeoutSeconds -PollIntervalSeconds $PollIntervalSeconds)
        }
        throw "CRITICAL MIGRATOR CONCURRENCY VIOLATION: Active migrator container '$($existing.ContainerName)' (Op='$($existing.OperationId)') is still running."
    }

    $advLock = Test-GmsPostgresAdvisoryLockActive -Context $Context
    if ($advLock.Active) {
        throw "CRITICAL MIGRATOR CONCURRENCY VIOLATION: PostgreSQL holds $($advLock.AdvisoryLockCount) active advisory lock(s). Refusing to launch concurrent migration."
    }

    [void](Ensure-GmsDockerNetworks -Context $Context -NetworkKeys @('db-net'))
    $baseName = [string]$Spec['services']['migrator']['containerName']
    $runName = "$baseName-mig-$($OperationId.Substring(0, [Math]::Min(8, $OperationId.Length)))-$([System.Guid]::NewGuid().ToString('N').Substring(0, 6))"
    $compObj = Build-GmsSpecDrivenComposeObject -Context $Context -ServicesToInclude @('migrator')
    $tmpFiles = $null
    try {
        $tmpFiles = Write-GmsTransientComposeConfigFiles -Context $Context -ComposeObject $compObj
        $runArgs = @(
            'run', '-d', '--no-deps', '--pull', 'never',
            '--name', $runName,
            '--label', 'com.gms.role=migrator',
            '--label', "com.gms.operation-id=$OperationId",
            'migrator'
        ) + $CommandArgs
        $launchOut = Invoke-GmsComposeCommand -ProjectName $ProjectName -ComposeFile $tmpFiles.ComposeFile -EnvFilePath $tmpFiles.EmptyEnvFile -Args $runArgs -DockerExecutor $DockerExecutor
        if ($LASTEXITCODE -ne 0) {
            throw "Failed launching detached Compose migrator '$runName': $(ConvertTo-GmsRedactedDiagnostic -Text ($launchOut | Out-String))"
        }
        $cid = ($launchOut | Out-String).Trim()
        [void](Write-GmsMigratorExecutionState -WorkspaceRoot $EffectiveStateRoot -MigratorState ([ordered]@{
            operationId      = $OperationId
            containerName    = $runName
            containerId      = $cid
            targetReleaseTag = $TargetReleaseTag
            command          = ($CommandArgs -join ' ')
            status           = 'RUNNING'
            startedAtUtc     = (Get-Date).ToUniversalTime().ToString('o')
            updatedAtUtc     = (Get-Date).ToUniversalTime().ToString('o')
        }))
    } finally {
        Remove-GmsTransientComposeConfigFiles -FilesObj $tmpFiles
    }

    return (Wait-GmsDockerCliResilientMigrator -Context $Context -ContainerName $runName -OperationId $OperationId -TargetReleaseTag $TargetReleaseTag -MonitorTimeoutSeconds $MonitorTimeoutSeconds -PollIntervalSeconds $PollIntervalSeconds)
}

function Deploy-GmsComposeServices {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context
    )
    Resolve-GmsComposeHelperModules
    $ProjectName = [string]$Context['ProjectName']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    if (-not (Test-GmsUseSpecDrivenCompose -Context $Context)) {
        $ComposeFile = [string]$Context['ComposeFile']
        $EnvFilePath = [string]$Context['EnvFilePath']
        $out = Invoke-GmsComposeCommand -ProjectName $ProjectName -ComposeFile $ComposeFile -EnvFilePath $EnvFilePath -Args @('up', '-d', '--no-build', '--remove-orphans') -DockerExecutor $DockerExecutor
        if ($LASTEXITCODE -ne 0) {
            throw "Docker compose up terminated with error code ${LASTEXITCODE}: $($out | Out-String)"
        }
        return $out
    }

    $Spec = $Context['Spec']
    $BackendImage = if ($Context.ContainsKey('BackendImage') -and $Context['BackendImage']) { [string]$Context['BackendImage'] } else { [string]$env:BACKEND_IMAGE }
    $FrontendImage = if ($Context.ContainsKey('FrontendImage') -and $Context['FrontendImage']) { [string]$Context['FrontendImage'] } else { [string]$env:FRONTEND_IMAGE }
    if ([string]::IsNullOrWhiteSpace($BackendImage) -or [string]::IsNullOrWhiteSpace($FrontendImage)) {
        throw "BackendImage and FrontendImage are required for spec-driven Compose deployment."
    }
    $Context['BackendImage'] = $BackendImage
    $Context['FrontendImage'] = $FrontendImage

    # 1. Verify immutable images exist locally + ensure external networks exist before touching containers
    [void](Ensure-GmsDockerNetworks -Context $Context -NetworkKeys @('db-net', 'proxy-net'))
    [void](Assert-GmsDockerCliPreMutationReady -Context $Context -CheckImages)

    # 2. Protect PostgreSQL (never remove/recreate!) & snapshot preserved Nginx container ID
    $pgState = Assert-GmsPostgresProtected -Spec $Spec -DockerExecutor $DockerExecutor
    $pgName = [string]$Spec['services']['postgres']['containerName']
    if (-not $pgState.Present) {
        $allowCreatePg = [bool]($Context.ContainsKey('AllowCreateMissingPostgres') -and $Context['AllowCreateMissingPostgres'])
        if (-not $allowCreatePg) {
            throw "CRITICAL POSTGRES PROTECTION: Container '$pgName' is missing. Implicit creation is disabled."
        }
        $pgEnvMap = Build-GmsServiceEnvironmentMap -Context $Context -ServiceName 'postgres'
        $tmpPgEnv = Write-GmsTransientEnvFile -WorkspaceRoot ([string]$Context['WorkspaceRoot']) -EnvMap $pgEnvMap
        try {
            Recreate-GmsDockerCliServiceContainer -Context $Context -ServiceName 'postgres' -ImageRef ([string]$Spec['services']['postgres']['image']) -EnvFilePath $tmpPgEnv
        } finally {
            Remove-Item -LiteralPath $tmpPgEnv -Force -ErrorAction SilentlyContinue
        }
        $pgState = Assert-GmsPostgresProtected -Spec $Spec -DockerExecutor $DockerExecutor
    } elseif ($pgState.Status -ne 'running') {
        $pgStartOut = Invoke-GmsDockerCliRaw -Args @('start', $pgName) -DockerExecutor $DockerExecutor
        if ($LASTEXITCODE -ne 0) { throw "Failed starting existing PostgreSQL container '$pgName': $($pgStartOut | Out-String)" }
    }
    [void](Wait-GmsDockerCliContainerHealthy -ContainerName $pgName -TimeoutSeconds 90 -AllowRunningWithoutHealthcheck -DockerExecutor $DockerExecutor)
    $prePgId = [string]$pgState.ContainerId

    $preNgId = ''
    if ([bool]$Spec['gateway']['requireNginx'] -and $Spec['services'].Contains('nginx-proxy')) {
        $ngSpec = $Spec['services']['nginx-proxy']
        $ngName = [string]$ngSpec['containerName']
        $preserveNginx = ($Spec['gateway'].Contains('preserveExistingNginx') -and [bool]$Spec['gateway']['preserveExistingNginx']) -or ($ngSpec.Contains('preserveExisting') -and [bool]$ngSpec['preserveExisting'])
        if ($preserveNginx) {
            $ngInsp = (Invoke-GmsDockerCliRaw -Args @('inspect', '--format', '{{.Id}}', $ngName) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
            if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($ngInsp)) {
                throw "CRITICAL GATEWAY VIOLATION (P0-01): preserveExistingNginx=true, but Nginx container '$ngName' does not exist."
            }
            $preNgId = $ngInsp
        }
    }

    # 3. Build and validate scoped Compose configuration BEFORE mutating any containers!
    $targetServices = @('backend', 'frontend')
    $compObj = Build-GmsSpecDrivenComposeObject -Context $Context -ServicesToInclude $targetServices
    $tmpFiles = $null
    $stageRecords = New-Object System.Collections.Generic.List[hashtable]
    $composeDeploySucceeded = $false
    $composeUpStarted = $false

    try {
        $tmpFiles = Write-GmsTransientComposeConfigFiles -Context $Context -ComposeObject $compObj
        $cfgArgs = @('config', '--quiet')
        $cfgOut = Invoke-GmsComposeCommand -ProjectName $ProjectName -ComposeFile $tmpFiles.ComposeFile -EnvFilePath $tmpFiles.EmptyEnvFile -Args $cfgArgs -DockerExecutor $DockerExecutor
        if ($LASTEXITCODE -ne 0) {
            throw "Scoped Compose configuration validation failed before container mutation (Exit=${LASTEXITCODE}): $($cfgOut | Out-String)"
        }

        # 4. Pre-inspect ALL target services BEFORE touching any container (fail fast without half-staged state)
        $legacyPlans = New-Object System.Collections.Generic.List[hashtable]
        foreach ($svcName in $targetServices) {
            $svcSpec = $Spec['services'][$svcName]
            $cname = [string]$svcSpec['containerName']
            $existsId = (Invoke-GmsDockerCliRaw -Args @('ps', '-a', '-q', '-f', "name=^/${cname}$") -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
            if ($LASTEXITCODE -ne 0) {
                throw "Failed querying existing container '$cname' prior to Compose staging."
            }
            if ([string]::IsNullOrWhiteSpace($existsId)) { continue }

            [void](Assert-GmsContainerOwnership -Context $Context -ContainerName $cname)
            $inspJson = (Invoke-GmsDockerCliRaw -Args @('inspect', '--format', '{{json .}}', $cname) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
            if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($inspJson)) {
                throw "Failed inspecting existing container '$cname' prior to Compose staging."
            }
            $inspObj = $inspJson | ConvertFrom-Json
            $lblObj = if ($inspObj.Config -and $inspObj.Config.PSObject.Properties['Labels']) { $inspObj.Config.Labels } else { $null }
            $cProj = if ($lblObj -and $lblObj.PSObject.Properties['com.docker.compose.project']) { [string]$lblObj.'com.docker.compose.project' } else { '' }
            $cSvc  = if ($lblObj -and $lblObj.PSObject.Properties['com.docker.compose.service']) { [string]$lblObj.'com.docker.compose.service' } else { '' }

            if ($cProj -ne $ProjectName -or $cSvc -ne $svcName) {
                $wasRunning = ($inspObj.State -and [string]$inspObj.State.Status -eq 'running')
                $actualRestart = if ($inspObj.HostConfig -and $inspObj.HostConfig.RestartPolicy -and -not [string]::IsNullOrWhiteSpace([string]$inspObj.HostConfig.RestartPolicy.Name)) {
                    [string]$inspObj.HostConfig.RestartPolicy.Name
                } elseif ($svcSpec.Contains('restartPolicy') -and $svcSpec['restartPolicy']) {
                    [string]$svcSpec['restartPolicy']
                } else {
                    'unless-stopped'
                }
                if ($actualRestart -eq 'on-failure' -and $inspObj.HostConfig.RestartPolicy.MaximumRetryCount -gt 0) {
                    $actualRestart = "on-failure:$($inspObj.HostConfig.RestartPolicy.MaximumRetryCount)"
                }
                $legacyName = "${cname}-legacy-$([System.Guid]::NewGuid().ToString('N').Substring(0, 6))"
                $legacyPlans.Add(@{
                    ServiceName         = $svcName
                    ContainerName       = $cname
                    LegacyName          = $legacyName
                    ActualRestartPolicy = $actualRestart
                    WasRunning          = [bool]$wasRunning
                })
            }
        }

        # 5. Stage legacy Standalone CLI containers INSIDE try/finally with per-step state tracking
        foreach ($plan in $legacyPlans) {
            $cname = [string]$plan['ContainerName']
            $legacyName = [string]$plan['LegacyName']
            $rec = @{
                Plan            = $plan
                RestartModified = $false
                StoppedByUs     = $false
                RenamedToLegacy = $false
            }
            $stageRecords.Add($rec)

            $updOut = Invoke-GmsDockerCliRaw -Args @('update', '--restart=no', $cname) -DockerExecutor $DockerExecutor
            if ($LASTEXITCODE -ne 0) {
                throw "Failed disabling restart policy while staging '$cname': $($updOut | Out-String)"
            }
            $rec['RestartModified'] = $true

            if ($plan['WasRunning']) {
                $stpOut = Invoke-GmsDockerCliRaw -Args @('stop', '-t', '15', $cname) -DockerExecutor $DockerExecutor
                if ($LASTEXITCODE -ne 0) {
                    throw "Failed stopping legacy container '$cname' during staging: $($stpOut | Out-String)"
                }
                $postStopStatus = (Invoke-GmsDockerCliRaw -Args @('inspect', '--format', '{{.State.Status}}', $cname) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
                if ($LASTEXITCODE -ne 0 -or $postStopStatus -eq 'running') {
                    throw "Legacy container '$cname' did not stop cleanly during staging (status=$postStopStatus)."
                }
                $rec['StoppedByUs'] = $true
            }

            $renOut = Invoke-GmsDockerCliRaw -Args @('rename', $cname, $legacyName) -DockerExecutor $DockerExecutor
            if ($LASTEXITCODE -ne 0) {
                throw "Failed staging legacy container '$cname' -> '$legacyName': $($renOut | Out-String)"
            }
            $rec['RenamedToLegacy'] = $true
        }

        # 6. Apply scoped Compose replacement (backend + frontend only, external networks/volumes, pull_policy=never)
        $composeUpStarted = $true
        $upArgs = @('up', '-d', '--no-deps', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '120') + $targetServices
        $upOut = Invoke-GmsComposeCommand -ProjectName $ProjectName -ComposeFile $tmpFiles.ComposeFile -EnvFilePath $tmpFiles.EmptyEnvFile -Args $upArgs -DockerExecutor $DockerExecutor -TimeoutMs 240000
        if ($LASTEXITCODE -ne 0) {
            throw "Scoped Compose deployment failed (Exit=${LASTEXITCODE}): $($upOut | Out-String)"
        }

        $beName = [string]$Spec['services']['backend']['containerName']
        $feName = [string]$Spec['services']['frontend']['containerName']
        [void](Wait-GmsDockerCliContainerHealthy -ContainerName $beName -TimeoutSeconds 90 -DockerExecutor $DockerExecutor)
        [void](Wait-GmsDockerCliContainerHealthy -ContainerName $feName -TimeoutSeconds 60 -AllowRunningWithoutHealthcheck -DockerExecutor $DockerExecutor)

        # Verify Compose group ownership labels on recreated containers
        foreach ($svcName in $targetServices) {
            $cname = [string]$Spec['services'][$svcName]['containerName']
            $cLbls = ((Invoke-GmsDockerCliRaw -Args @('inspect', '--format', '{{json .Config.Labels}}', $cname) -DockerExecutor $DockerExecutor) | Out-String).Trim() | ConvertFrom-Json
            if ([string]$cLbls.'com.docker.compose.project' -ne $ProjectName -or [string]$cLbls.'com.docker.compose.service' -ne $svcName) {
                throw "CRITICAL COMPOSE GROUPING FAILURE: Container '$cname' lacks expected Compose project '$ProjectName' / service '$svcName' labels."
            }
        }

        # Handle preserved existing nginx-proxy without recreating it
        if ($preNgId) {
            $ngName = [string]$Spec['services']['nginx-proxy']['containerName']
            $postNgId = (Invoke-GmsDockerCliRaw -Args @('inspect', '--format', '{{.Id}}', $ngName) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
            if ($postNgId -ne $preNgId) {
                throw "CRITICAL GATEWAY VIOLATION: Preserved Nginx container ID changed unexpectedly ($preNgId -> $postNgId)."
            }
            $ngStatus = (Invoke-GmsDockerCliRaw -Args @('inspect', '--format', '{{.State.Status}}', $ngName) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
            if ($ngStatus -ne 'running') {
                $sOut = Invoke-GmsDockerCliRaw -Args @('start', $ngName) -DockerExecutor $DockerExecutor
                if ($LASTEXITCODE -ne 0) { throw "Failed starting preserved Nginx '$ngName': $($sOut | Out-String)" }
            }
            [void](Wait-GmsDockerCliContainerHealthy -ContainerName $ngName -TimeoutSeconds 45 -AllowRunningWithoutHealthcheck -DockerExecutor $DockerExecutor)
            $reloadOut = Invoke-GmsDockerCliRaw -Args @('exec', $ngName, 'nginx', '-s', 'reload') -DockerExecutor $DockerExecutor
            if ($LASTEXITCODE -ne 0) {
                throw "Failed controlled nginx -s reload on preserved Nginx '$ngName': $($reloadOut | Out-String)"
            }
        }

        [void](Assert-GmsExistingMountsAndVolumes -Spec $Spec -DockerExecutor $DockerExecutor)
        $postPg = Assert-GmsPostgresProtected -Spec $Spec -RequireRunning -DockerExecutor $DockerExecutor
        if ($prePgId -and $postPg.ContainerId -ne $prePgId) {
            throw "CRITICAL POSTGRES PROTECTION VIOLATION: PostgreSQL container ID changed during Compose deploy ($prePgId -> $($postPg.ContainerId))."
        }
        $bePorts = (Invoke-GmsDockerCliRaw -Args @('port', $beName) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($bePorts)) {
            throw "CRITICAL SECURITY VIOLATION: Backend container '$beName' exposes host ports: $bePorts"
        }

        $composeDeploySucceeded = $true
        return $true
    } finally {
        Remove-GmsTransientComposeConfigFiles -FilesObj $tmpFiles
        for ($idx = $stageRecords.Count - 1; $idx -ge 0; $idx--) {
            $rec = $stageRecords[$idx]
            $plan = $rec['Plan']
            $cname = [string]$plan['ContainerName']
            $legacyName = [string]$plan['LegacyName']
            $origRestart = [string]$plan['ActualRestartPolicy']
            $wasRunning = [bool]$plan['WasRunning']

            if ($composeDeploySucceeded) {
                if ($rec['RenamedToLegacy']) {
                    [void](Invoke-GmsDockerCliRaw -Args @('rm', '-f', $legacyName) -DockerExecutor $DockerExecutor -SuppressStderr)
                }
                continue
            }

            if ($rec['RenamedToLegacy']) {
                $legacyExists = (Invoke-GmsDockerCliRaw -Args @('ps', '-a', '-q', '-f', "name=^/${legacyName}$") -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
                if (-not [string]::IsNullOrWhiteSpace($legacyExists)) {
                    Write-Host "  [WARN] Compose deploy/staging failed; restoring staged fallback '$legacyName' -> '$cname'..." -ForegroundColor Yellow
                    if ($composeUpStarted) {
                        $partialNewId = (Invoke-GmsDockerCliRaw -Args @('ps', '-a', '-q', '-f', "name=^/${cname}$") -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
                        if (-not [string]::IsNullOrWhiteSpace($partialNewId)) {
                            [void](Invoke-GmsDockerCliRaw -Args @('update', '--restart=no', $cname) -DockerExecutor $DockerExecutor -SuppressStderr)
                            [void](Invoke-GmsDockerCliRaw -Args @('stop', '-t', '10', $cname) -DockerExecutor $DockerExecutor -SuppressStderr)
                            $rmOut = Invoke-GmsDockerCliRaw -Args @('rm', '-f', $cname) -DockerExecutor $DockerExecutor -SuppressStderr
                            if ($LASTEXITCODE -ne 0) {
                                Write-Warning "Cleanup could not remove partial Compose container '$cname': $($rmOut | Out-String)"
                            }
                        }
                    }
                    $renBackOut = Invoke-GmsDockerCliRaw -Args @('rename', $legacyName, $cname) -DockerExecutor $DockerExecutor -SuppressStderr
                    if ($LASTEXITCODE -ne 0) {
                        Write-Warning "Failed restoring legacy container '$legacyName' -> '$cname': $($renBackOut | Out-String)"
                        continue
                    }
                } else {
                    Write-Warning "Expected staged fallback container '$legacyName' was not found during rollback."
                    continue
                }
            } else {
                Write-Host "  [WARN] Compose staging aborted before rename for '$cname'; restoring pre-staging state..." -ForegroundColor Yellow
            }

            if ($rec['RestartModified'] -or $rec['RenamedToLegacy']) {
                $rstUpd = Invoke-GmsDockerCliRaw -Args @('update', "--restart=$origRestart", $cname) -DockerExecutor $DockerExecutor -SuppressStderr
                if ($LASTEXITCODE -ne 0) {
                    Write-Warning "Failed restoring restart policy '$origRestart' on '$cname': $($rstUpd | Out-String)"
                }
            }
            if ($wasRunning) {
                $curSt = (Invoke-GmsDockerCliRaw -Args @('inspect', '--format', '{{.State.Status}}', $cname) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
                if ($curSt -ne 'running') {
                    $stOut = Invoke-GmsDockerCliRaw -Args @('start', $cname) -DockerExecutor $DockerExecutor -SuppressStderr
                    if ($LASTEXITCODE -ne 0) {
                        Write-Warning "Failed restarting preserved container '$cname': $($stOut | Out-String)"
                    }
                }
            } else {
                $curSt = (Invoke-GmsDockerCliRaw -Args @('inspect', '--format', '{{.State.Status}}', $cname) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
                if ($curSt -eq 'running') {
                    [void](Invoke-GmsDockerCliRaw -Args @('stop', '-t', '15', $cname) -DockerExecutor $DockerExecutor -SuppressStderr)
                }
            }
        }
    }
}

function Test-GmsComposeHealth {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $false)][bool]$RequireFrontend = $true,
        [Parameter(Mandatory = $false)][bool]$RequireNginx = $false,
        [Parameter(Mandatory = $false)][int]$PgMaxAttempts = 20,
        [Parameter(Mandatory = $false)][int]$BackendMaxAttempts = 15,
        [Parameter(Mandatory = $false)][switch]$SkipHttpGatewayProbe
    )
    Resolve-GmsComposeHelperModules
    $ProjectName = [string]$Context['ProjectName']
    $ComposeFile = [string]$Context['ComposeFile']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    if (Test-GmsUseSpecDrivenCompose -Context $Context) {
        $Spec = $Context['Spec']
        [void](Test-GmsDockerCliHealth -Context $Context -RequireFrontend:$RequireFrontend -RequireNginx:$RequireNginx -SkipHttpGatewayProbe:$SkipHttpGatewayProbe)
        $mustGroup = @('backend')
        if ($RequireFrontend) { $mustGroup += 'frontend' }
        foreach ($svcName in $mustGroup) {
            $cname = [string]$Spec['services'][$svcName]['containerName']
            $lblRaw = (Invoke-GmsDockerCliRaw -Args @('inspect', '--format', '{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}', $cname) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
            if ($LASTEXITCODE -ne 0 -or $lblRaw -ne "${ProjectName}|${svcName}") {
                throw "CRITICAL COMPOSE GROUPING FAILURE: Service '$svcName' ($cname) is not in Compose group '$ProjectName' (actual='$lblRaw')."
            }
        }
        return [PSCustomObject]@{
            PostgresHealthy  = $true
            BackendHealthy   = $true
            FrontendHealthy  = $RequireFrontend
            ComposeGrouped   = $true
            DnsVerified      = $true
        }
    }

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
        PostgresHealthy  = $true
        BackendHealthy   = $true
        FrontendHealthy  = ($feIds.Count -gt 0)
        NginxContainerId = if ($ngIds.Count -gt 0) { $ngIds[0] } else { '' }
    }
}

Export-ModuleMember -Function @(
    'Build-GmsSpecDrivenComposeObject',
    'Invoke-GmsComposeCommand',
    'Assert-GmsComposePreflight',
    'Get-GmsComposeServiceContainerIds',
    'Stop-GmsComposeWriters',
    'Invoke-GmsComposeMigrator',
    'Invoke-GmsComposeResilientMigrator',
    'Deploy-GmsComposeServices',
    'Test-GmsComposeHealth'
)

# ==============================================================================
# GMS Compose-Free Docker CLI Runtime Adapter Module (PS 5.1 & PS 7+ Compatible)
# ==============================================================================
# Orchestrates GMS containers directly via signed `docker.exe` / `docker` CLI
# driven by declarative runtime JSON specifications, without invoking
# `docker-compose.exe` and without forging fake Docker Compose metadata labels.
# ==============================================================================

Set-StrictMode -Version Latest

function Invoke-GmsDockerCliRaw {
    param(
        [Parameter(Mandatory = $true)][Alias('Args')][string[]]$DockerArgs,
        [Parameter(Mandatory = $false)][scriptblock]$DockerExecutor = $null,
        [Parameter(Mandatory = $false)][switch]$SuppressStderr
    )
    if ($DockerExecutor) {
        return (& $DockerExecutor ([string[]]$DockerArgs))
    }
    if ($SuppressStderr) {
        return (& docker @DockerArgs 2>$null)
    }
    return (& docker @DockerArgs 2>&1)
}

function ConvertFrom-GmsEnvValue {
    param(
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$DotEnvMap = @{},
        [Parameter(Mandatory = $false)][string]$DefaultValue = $null
    )
    $proc = [System.Environment]::GetEnvironmentVariable($Key)
    if (-not [string]::IsNullOrEmpty($proc)) { return $proc }
    if ($DotEnvMap -and $DotEnvMap.Contains($Key) -and -not [string]::IsNullOrEmpty([string]$DotEnvMap[$Key])) {
        return [string]$DotEnvMap[$Key]
    }
    return $DefaultValue
}

function Build-GmsServiceEnvironmentMap {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][string]$ServiceName,
        [Parameter(Mandatory = $false)][switch]$AllowMissingSecrets
    )
    $Spec = $Context['Spec']
    $SvcSpec = $Spec['services'][$ServiceName]
    $DotEnvMap = if ($Context.ContainsKey('DotEnvMap') -and $Context['DotEnvMap']) {
        $Context['DotEnvMap']
    } else {
        Read-GmsDotEnv -EnvFilePath ([string]$Context['EnvFilePath'])
    }

    $envOut = [ordered]@{}
    if ($ServiceName -eq 'backend') {
        foreach ($k in $DotEnvMap.Keys) {
            $envOut[$k] = [string]$DotEnvMap[$k]
        }
    }

    $pgDb = ConvertFrom-GmsEnvValue -Key 'POSTGRES_DB' -DotEnvMap $DotEnvMap -DefaultValue 'gms'
    $appUser = ConvertFrom-GmsEnvValue -Key 'GMS_APP_USER' -DotEnvMap $DotEnvMap -DefaultValue 'gms_app'
    $appPass = ConvertFrom-GmsEnvValue -Key 'GMS_APP_PASSWORD' -DotEnvMap $DotEnvMap
    $ownerUser = ConvertFrom-GmsEnvValue -Key 'GMS_OWNER_USER' -DotEnvMap $DotEnvMap -DefaultValue 'gms_owner'
    $ownerPass = ConvertFrom-GmsEnvValue -Key 'GMS_OWNER_PASSWORD' -DotEnvMap $DotEnvMap
    $backupUser = ConvertFrom-GmsEnvValue -Key 'GMS_BACKUP_USER' -DotEnvMap $DotEnvMap -DefaultValue 'gms_backup'
    $backupPass = ConvertFrom-GmsEnvValue -Key 'GMS_BACKUP_PASSWORD' -DotEnvMap $DotEnvMap
    $pgUserFallback = ConvertFrom-GmsEnvValue -Key 'POSTGRES_USER' -DotEnvMap $DotEnvMap -DefaultValue 'postgres'
    $pgPassFallback = ConvertFrom-GmsEnvValue -Key 'POSTGRES_PASSWORD' -DotEnvMap $DotEnvMap

    if ($ServiceName -eq 'backend') {
        $u = if ($appPass) { $appUser } else { $pgUserFallback }
        $p = if ($appPass) { $appPass } else { $pgPassFallback }
        if ($u -and $p) {
            $envOut['DATABASE_URL'] = "postgresql://${u}:${p}@postgres:5432/${pgDb}?schema=public"
        } elseif (-not $AllowMissingSecrets -and -not $envOut.Contains('DATABASE_URL')) {
            throw "Missing GMS_APP_PASSWORD/POSTGRES_PASSWORD in env for backend DATABASE_URL."
        }
        $bu = if ($backupPass) { $backupUser } else { $u }
        $bp = if ($backupPass) { $backupPass } else { $p }
        if ($bu -and $bp) {
            $envOut['BACKUP_DATABASE_URL'] = "postgresql://${bu}:${bp}@postgres:5432/${pgDb}?schema=public"
        }
    } elseif ($ServiceName -eq 'migrator') {
        $mu = if ($ownerPass) { $ownerUser } else { $pgUserFallback }
        $mp = if ($ownerPass) { $ownerPass } else { $pgPassFallback }
        if ($mu -and $mp) {
            $envOut['DATABASE_URL'] = "postgresql://${mu}:${mp}@postgres:5432/${pgDb}?schema=public"
        } elseif (-not $AllowMissingSecrets) {
            throw "Missing GMS_OWNER_PASSWORD/POSTGRES_PASSWORD in env for migrator DATABASE_URL."
        }
        $bu = if ($backupPass) { $backupUser } else { $mu }
        $bp = if ($backupPass) { $backupPass } else { $mp }
        if ($bu -and $bp) {
            $envOut['BACKUP_DATABASE_URL'] = "postgresql://${bu}:${bp}@postgres:5432/${pgDb}?schema=public"
        }
        $bkpSecret = ConvertFrom-GmsEnvValue -Key 'BACKUP_SIGNATURE_SECRET' -DotEnvMap $DotEnvMap
        if ($bkpSecret) { $envOut['BACKUP_SIGNATURE_SECRET'] = $bkpSecret }
        $envOut['GMS_APP_USER'] = $appUser
    } elseif ($ServiceName -eq 'postgres') {
        foreach ($pk in @('POSTGRES_USER', 'POSTGRES_PASSWORD', 'POSTGRES_DB', 'GMS_APP_USER', 'GMS_APP_PASSWORD', 'GMS_OWNER_USER', 'GMS_OWNER_PASSWORD', 'GMS_BACKUP_USER', 'GMS_BACKUP_PASSWORD', 'GMS_RESTORE_USER', 'GMS_RESTORE_PASSWORD')) {
            $val = ConvertFrom-GmsEnvValue -Key $pk -DotEnvMap $DotEnvMap
            if (-not [string]::IsNullOrEmpty($val)) { $envOut[$pk] = $val }
        }
    }

    if ($SvcSpec.Contains('environment') -and $SvcSpec['environment']) {
        foreach ($ek in $SvcSpec['environment'].Keys) {
            $rawVal = [string]$SvcSpec['environment'][$ek]
            $envOut[$ek] = Resolve-GmsPlaceholders -Value $rawVal -EnvMap $DotEnvMap -AllowUnresolved:$AllowMissingSecrets
        }
    }

    if ($SvcSpec.Contains('forbiddenEnvKeys') -and $SvcSpec['forbiddenEnvKeys']) {
        foreach ($fk in $SvcSpec['forbiddenEnvKeys']) {
            if ($envOut.Contains($fk)) {
                $envOut.Remove($fk)
            }
        }
    }

    return $envOut
}

function Write-GmsTransientEnvFile {
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceRoot,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$EnvMap
    )
    $maintDir = Get-GmsLockDirectory -WorkspaceRoot $WorkspaceRoot
    if (-not (Test-Path -LiteralPath $maintDir -PathType Container)) {
        New-Item -Path $maintDir -ItemType Directory -Force | Out-Null
    }
    $guid = [System.Guid]::NewGuid().ToString('N').Substring(0, 12)
    $envTmp = Join-Path -Path $maintDir -ChildPath ".runtime-$guid.env"
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($k in $EnvMap.Keys) {
        $v = ([string]$EnvMap[$k]) -replace "`r|`n", ""
        $lines.Add("${k}=${v}")
    }
    [System.IO.File]::WriteAllLines($envTmp, $lines, [System.Text.UTF8Encoding]::new($false))
    Protect-GmsRestrictedFileAcl -FilePath $envTmp
    return $envTmp
}

function Ensure-GmsDockerNetworks {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $false)][switch]$DryRun
    )
    $Spec = $Context['Spec']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    foreach ($netKey in @('db-net', 'proxy-net')) {
        $netSpec = $Spec['networks'][$netKey]
        $netName = [string]$netSpec['name']
        $mustBeInternal = [bool]$netSpec['internal']

        $inspectRaw = (Invoke-GmsDockerCliRaw -Args @('network', 'inspect', $netName) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String)
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($inspectRaw)) {
            $netParsed = $inspectRaw | ConvertFrom-Json
            while ($netParsed -is [System.Array] -and $netParsed.Length -gt 0) { $netParsed = $netParsed[0] }
            $netObj = $netParsed
            if ($netObj -and $mustBeInternal -and -not [bool]$netObj.Internal) {
                throw "CRITICAL SECURITY VIOLATION: Existing Docker network '$netName' ($netKey) is NOT internal (Internal=$($netObj.Internal)). Refusing to attach database containers to a non-internal network."
            }
            continue
        }

        if ($DryRun) { continue }

        $createArgs = @('network', 'create', '--driver', [string]$netSpec['driver'])
        if ($mustBeInternal) { $createArgs += '--internal' }
        $createArgs += @('--label', "com.gms.project=$([string]$Spec['projectName'])", '--label', "com.gms.network=$netKey", $netName)
        $createOut = Invoke-GmsDockerCliRaw -Args $createArgs -DockerExecutor $DockerExecutor
        if ($LASTEXITCODE -ne 0) {
            throw "Failed creating Docker network '$netName': $($createOut | Out-String)"
        }
    }
    return $true
}

function Assert-GmsDockerCliPreflight {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $false)][switch]$SkipDaemonCheck
    )
    $Spec = $Context['Spec']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }
    if ($null -eq $Spec) {
        throw "DockerCli adapter requires a validated declarative Runtime Specification (Spec)."
    }

    if (-not $SkipDaemonCheck) {
        $infoOut = Invoke-GmsDockerCliRaw -Args @('info') -DockerExecutor $DockerExecutor
        if ($LASTEXITCODE -ne 0) {
            throw "Docker daemon is not responsive (Exit=$LASTEXITCODE): $($infoOut | Out-String)"
        }
        [void](Ensure-GmsDockerNetworks -Context $Context -DryRun)
        [void](Assert-GmsExistingMountsAndVolumes -Spec $Spec -DockerExecutor $DockerExecutor)
        [void](Assert-GmsPostgresProtected -Spec $Spec -DockerExecutor $DockerExecutor)

        # Ensure backend & postgres never publish host port 3001 / 5432
        foreach ($svcKey in @('backend', 'postgres')) {
            $cname = [string]$Spec['services'][$svcKey]['containerName']
            $portsRaw = (Invoke-GmsDockerCliRaw -Args @('port', $cname) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
            if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($portsRaw)) {
                throw "CRITICAL SECURITY VIOLATION: Protected internal container '$cname' exposes host ports: $portsRaw"
            }
        }
    }

    return [PSCustomObject]@{
        RuntimeMode = 'DockerCli'
        PreflightOk = $true
        ProjectName = [string]$Spec['projectName']
        SpecPath    = [string]$Spec['specPath']
    }
}

function Get-GmsDockerCliServiceContainerIds {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][string]$ServiceName,
        [Parameter(Mandatory = $false)][switch]$IncludeStopped
    )
    $Spec = $Context['Spec']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }
    if (-not $Spec['services'].Contains($ServiceName)) { return @() }
    $cname = [string]$Spec['services'][$ServiceName]['containerName']

    $idOut = (Invoke-GmsDockerCliRaw -Args @('inspect', '--format', '{{.Id}} {{.State.Running}}', $cname) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($idOut)) {
        return @()
    }
    $parts = $idOut.Split(' ')
    $cid = $parts[0].Trim()
    $isRunning = ($parts.Count -gt 1 -and $parts[1].Trim() -eq 'true')
    if (-not $IncludeStopped -and -not $isRunning) {
        return @()
    }
    return @($cid)
}

function Stop-GmsDockerCliWriters {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $false)][switch]$ForceKillIfStillRunning,
        [Parameter(Mandatory = $false)][switch]$WarnOnlyOnStopError
    )
    $Spec = $Context['Spec']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    foreach ($svcKey in @('backend', 'migrator')) {
        if (-not $Spec['services'].Contains($svcKey)) { continue }
        $cname = [string]$Spec['services'][$svcKey]['containerName']
        $runningIds = @(Get-GmsDockerCliServiceContainerIds -Context $Context -ServiceName $svcKey)
        if ($runningIds.Count -eq 0) { continue }

        $stopOut = Invoke-GmsDockerCliRaw -Args @('stop', '-t', '15', $cname) -DockerExecutor $DockerExecutor
        if ($LASTEXITCODE -ne 0) {
            if ($WarnOnlyOnStopError) {
                Write-Host "  [WARN] docker stop $cname returned ($LASTEXITCODE): $($stopOut | Out-String)" -ForegroundColor Yellow
            } else {
                throw "Failed to stop writer container '$cname': $($stopOut | Out-String)"
            }
        }

        $stillRunning = @(Get-GmsDockerCliServiceContainerIds -Context $Context -ServiceName $svcKey)
        if ($stillRunning.Count -gt 0) {
            if ($ForceKillIfStillRunning) {
                Write-Host "  [WARN] Writer container '$cname' still running. Enforcing docker kill..." -ForegroundColor Yellow
                [void](Invoke-GmsDockerCliRaw -Args @('kill', $cname) -DockerExecutor $DockerExecutor)
            } else {
                throw "CRITICAL WRITER SHUTDOWN FAILURE: Writer container '$cname' is still running after docker stop."
            }
        }
    }
    return $true
}

function New-GmsDockerContainerArgs {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Spec,
        [Parameter(Mandatory = $true)][string]$ServiceName,
        [Parameter(Mandatory = $true)][string]$ImageRef,
        [Parameter(Mandatory = $true)][string]$PrimaryNetworkKey,
        [Parameter(Mandatory = $false)][string]$ContainerNameOverride = '',
        [Parameter(Mandatory = $false)][string]$EnvFilePath = '',
        [Parameter(Mandatory = $false)][string]$GitSha = '',
        [Parameter(Mandatory = $false)][switch]$IsRunRm
    )
    $svc = $Spec['services'][$ServiceName]
    $cname = if ($ContainerNameOverride) { $ContainerNameOverride } else { [string]$svc['containerName'] }
    $netName = [string]$Spec['networks'][$PrimaryNetworkKey]['name']

    $args = New-Object System.Collections.Generic.List[string]
    if ($IsRunRm) {
        $args.Add('run')
        $args.Add('--rm')
    } else {
        $args.Add('create')
    }

    $args.Add('--name'); $args.Add($cname)
    $args.Add('--network'); $args.Add($netName)
    $primaryAlias = if ($svc.Contains('networkAliases') -and $svc['networkAliases'] -and $svc['networkAliases'].Contains($PrimaryNetworkKey)) {
        [string]$svc['networkAliases'][$PrimaryNetworkKey]
    } elseif ($ServiceName -in @('postgres', 'backend', 'frontend', 'nginx-proxy')) {
        $ServiceName
    } else { '' }
    if ($primaryAlias) {
        $args.Add('--network-alias')
        $args.Add($primaryAlias)
    }

    if (-not $IsRunRm -and $svc.Contains('restartPolicy') -and $svc['restartPolicy']) {
        $args.Add('--restart'); $args.Add([string]$svc['restartPolicy'])
    }
    if ($svc.Contains('user') -and -not [string]::IsNullOrWhiteSpace([string]$svc['user'])) {
        $args.Add('--user'); $args.Add([string]$svc['user'])
    }
    if ($svc.Contains('securityOpt') -and $svc['securityOpt']) {
        foreach ($so in $svc['securityOpt']) {
            $args.Add('--security-opt'); $args.Add([string]$so)
        }
    }
    if ($svc.Contains('capDrop') -and $svc['capDrop']) {
        foreach ($cd in $svc['capDrop']) {
            $args.Add('--cap-drop'); $args.Add([string]$cd)
        }
    }
    if ($svc.Contains('capAdd') -and $svc['capAdd']) {
        foreach ($ca in $svc['capAdd']) {
            $args.Add('--cap-add'); $args.Add([string]$ca)
        }
    }
    if ($svc.Contains('resources') -and $svc['resources']) {
        $res = $svc['resources']
        if ($res.Contains('cpus') -and $res['cpus']) { $args.Add('--cpus'); $args.Add([string]$res['cpus']) }
        if ($res.Contains('memory') -and $res['memory']) { $args.Add('--memory'); $args.Add([string]$res['memory']) }
        if ($res.Contains('memoryReservation') -and $res['memoryReservation']) { $args.Add('--memory-reservation'); $args.Add([string]$res['memoryReservation']) }
    }
    if ($svc.Contains('logging') -and $svc['logging']) {
        $logSpec = $svc['logging']
        $args.Add('--log-driver'); $args.Add([string]$logSpec['driver'])
        if ($logSpec.Contains('maxSize') -and $logSpec['maxSize']) { $args.Add('--log-opt'); $args.Add("max-size=$([string]$logSpec['maxSize'])") }
        if ($logSpec.Contains('maxFile') -and $logSpec['maxFile']) { $args.Add('--log-opt'); $args.Add("max-file=$([string]$logSpec['maxFile'])") }
    }
    if ($svc.Contains('healthcheck') -and $svc['healthcheck']) {
        $hc = $svc['healthcheck']
        $testCmd = if ([string]$hc['test'][0] -eq 'CMD-SHELL' -and $hc['test'].Count -ge 2) {
            [string]$hc['test'][1]
        } else {
            ($hc['test'] -join ' ')
        }
        $args.Add('--health-cmd'); $args.Add($testCmd)
        $args.Add('--health-interval'); $args.Add("$([int]$hc['intervalSec'])s")
        $args.Add('--health-timeout'); $args.Add("$([int]$hc['timeoutSec'])s")
        $args.Add('--health-retries'); $args.Add([string][int]$hc['retries'])
        $args.Add('--health-start-period'); $args.Add("$([int]$hc['startPeriodSec'])s")
    }
    if ($svc.Contains('ports') -and $svc['ports']) {
        foreach ($p in $svc['ports']) {
            $args.Add('-p'); $args.Add([string]$p)
        }
    }
    if ($svc.Contains('mounts') -and $svc['mounts']) {
        foreach ($m in $svc['mounts']) {
            $volDef = $Spec['resolvedVolumes'][[string]$m['volumeKey']]
            $mountSpec = "$([string]$volDef['source']):$([string]$m['target'])"
            if ([bool]$m['readOnly']) { $mountSpec += ':ro' }
            $args.Add('-v'); $args.Add($mountSpec)
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($EnvFilePath)) {
        $args.Add('--env-file'); $args.Add($EnvFilePath)
    }

    # Explicit non-Compose GMS ownership metadata labels (never forge Compose hashes!)
    $labels = Get-GmsContainerOwnershipLabels -Spec $Spec -ServiceName $ServiceName -RuntimeMode 'DockerCli' -GitSha $GitSha
    foreach ($lk in $labels.Keys) {
        $args.Add('--label'); $args.Add("$lk=$($labels[$lk])")
    }

    $args.Add($ImageRef)
    if (-not $IsRunRm -and $svc.Contains('command') -and $svc['command']) {
        foreach ($cmdArg in @($svc['command'])) {
            $args.Add([string]$cmdArg)
        }
    }
    return $args.ToArray()
}

function Invoke-GmsDockerCliMigrator {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][string[]]$CommandArgs
    )
    $Spec = $Context['Spec']
    $WorkspaceRoot = [string]$Context['WorkspaceRoot']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }
    $MigratorImage = if ($Context.ContainsKey('MigratorImage') -and $Context['MigratorImage']) { [string]$Context['MigratorImage'] } else { [string]$env:MIGRATOR_IMAGE }
    if ([string]::IsNullOrWhiteSpace($MigratorImage)) {
        throw "MigratorImage reference is required for DockerCli migrator execution."
    }

    [void](Ensure-GmsDockerNetworks -Context $Context)

    $baseName = [string]$Spec['services']['migrator']['containerName']
    $runName = "$baseName-run-$([System.Guid]::NewGuid().ToString('N').Substring(0, 8))"
    $envMap = Build-GmsServiceEnvironmentMap -Context $Context -ServiceName 'migrator'
    $tmpEnvFile = Write-GmsTransientEnvFile -WorkspaceRoot $WorkspaceRoot -EnvMap $envMap

    try {
        $gitSha = if ($Context.ContainsKey('GitSha')) { [string]$Context['GitSha'] } else { '' }
        $createRunArgs = New-GmsDockerContainerArgs `
            -Spec $Spec `
            -ServiceName 'migrator' `
            -ImageRef $MigratorImage `
            -PrimaryNetworkKey 'db-net' `
            -ContainerNameOverride $runName `
            -EnvFilePath $tmpEnvFile `
            -GitSha $gitSha `
            -IsRunRm
        $fullArgs = $createRunArgs + $CommandArgs
        return (Invoke-GmsDockerCliRaw -Args $fullArgs -DockerExecutor $DockerExecutor)
    } finally {
        if ($tmpEnvFile -and (Test-Path -LiteralPath $tmpEnvFile -PathType Leaf)) {
            Remove-Item -LiteralPath $tmpEnvFile -Force -ErrorAction SilentlyContinue
        }
    }
}

function Wait-GmsDockerCliContainerHealthy {
    param(
        [Parameter(Mandatory = $true)][string]$ContainerName,
        [Parameter(Mandatory = $false)][int]$TimeoutSeconds = 90,
        [Parameter(Mandatory = $false)][switch]$AllowRunningWithoutHealthcheck,
        [Parameter(Mandatory = $false)][scriptblock]$DockerExecutor = $null
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastState = 'unknown'
    while ((Get-Date) -lt $deadline) {
        $raw = (Invoke-GmsDockerCliRaw -Args @('inspect', '--format', '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}', $ContainerName) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and $raw.Contains('|')) {
            $p = $raw.Split('|')
            $status = $p[0].Trim()
            $health = $p[1].Trim()
            $lastState = "$status/$health"
            if ($health -eq 'healthy') { return $true }
            if ($AllowRunningWithoutHealthcheck -and $status -eq 'running' -and $health -eq 'none') { return $true }
            if ($status -eq 'exited' -or $status -eq 'dead') {
                throw "Container '$ContainerName' terminated prematurely (State=$lastState)."
            }
        }
        Start-Sleep -Seconds 2
    }
    throw "Container '$ContainerName' failed to reach healthy state within ${TimeoutSeconds}s (LastState=$lastState)."
}

function Recreate-GmsDockerCliServiceContainer {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][string]$ServiceName,
        [Parameter(Mandatory = $true)][string]$ImageRef,
        [Parameter(Mandatory = $false)][string]$EnvFilePath = ''
    )
    $Spec = $Context['Spec']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }
    $svc = $Spec['services'][$ServiceName]
    $cname = [string]$svc['containerName']
    $nets = @($svc['networks'])
    $primaryNetKey = [string]$nets[0]
    $gitSha = if ($Context.ContainsKey('GitSha')) { [string]$Context['GitSha'] } else { '' }

    # Remove existing instance of this non-database service only
    $existing = (Invoke-GmsDockerCliRaw -Args @('ps', '-a', '-q', '-f', "name=^/${cname}$") -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
    if (-not [string]::IsNullOrWhiteSpace($existing)) {
        [void](Invoke-GmsDockerCliRaw -Args @('stop', '-t', '15', $cname) -DockerExecutor $DockerExecutor -SuppressStderr)
        $rmOut = Invoke-GmsDockerCliRaw -Args @('rm', '-f', $cname) -DockerExecutor $DockerExecutor
        if ($LASTEXITCODE -ne 0) {
            throw "Failed removing existing container '$cname' prior to replacement: $($rmOut | Out-String)"
        }
    }

    $createArgs = New-GmsDockerContainerArgs `
        -Spec $Spec `
        -ServiceName $ServiceName `
        -ImageRef $ImageRef `
        -PrimaryNetworkKey $primaryNetKey `
        -EnvFilePath $EnvFilePath `
        -GitSha $gitSha

    $createOut = Invoke-GmsDockerCliRaw -Args $createArgs -DockerExecutor $DockerExecutor
    if ($LASTEXITCODE -ne 0) {
        throw "docker create failed for service '$ServiceName' ($cname): $($createOut | Out-String)"
    }

    # Connect additional networks (e.g., backend -> db-net / proxy-net) with aliases BEFORE starting container
    for ($i = 1; $i -lt $nets.Count; $i++) {
        $extraNetKey = [string]$nets[$i]
        $extraNetName = [string]$Spec['networks'][$extraNetKey]['name']
        $connArgs = @('network', 'connect')
        $extraAlias = if ($svc.Contains('networkAliases') -and $svc['networkAliases'] -and $svc['networkAliases'].Contains($extraNetKey)) {
            [string]$svc['networkAliases'][$extraNetKey]
        } elseif ($ServiceName -in @('postgres', 'backend', 'frontend', 'nginx-proxy')) {
            $ServiceName
        } else { '' }
        if ($extraAlias) {
            $connArgs += @('--alias', $extraAlias)
        }
        $connArgs += @($extraNetName, $cname)
        $connOut = Invoke-GmsDockerCliRaw -Args $connArgs -DockerExecutor $DockerExecutor
        if ($LASTEXITCODE -ne 0) {
            throw "docker network connect failed for '$cname' on '$extraNetName': $($connOut | Out-String)"
        }
    }

    $startOut = Invoke-GmsDockerCliRaw -Args @('start', $cname) -DockerExecutor $DockerExecutor
    if ($LASTEXITCODE -ne 0) {
        throw "docker start failed for service '$ServiceName' ($cname): $($startOut | Out-String)"
    }
    return $true
}

function Deploy-GmsDockerCliServices {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context
    )
    $Spec = $Context['Spec']
    $WorkspaceRoot = [string]$Context['WorkspaceRoot']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    $BackendImage = if ($Context.ContainsKey('BackendImage') -and $Context['BackendImage']) { [string]$Context['BackendImage'] } else { [string]$env:BACKEND_IMAGE }
    $FrontendImage = if ($Context.ContainsKey('FrontendImage') -and $Context['FrontendImage']) { [string]$Context['FrontendImage'] } else { [string]$env:FRONTEND_IMAGE }
    if ([string]::IsNullOrWhiteSpace($BackendImage) -or [string]::IsNullOrWhiteSpace($FrontendImage)) {
        throw "BackendImage and FrontendImage are required for DockerCli service deployment."
    }

    [void](Ensure-GmsDockerNetworks -Context $Context)

    # CRITICAL POSTGRES PROTECTION: Existing running postgres container & volume are NEVER removed/recreated.
    $pgState = Assert-GmsPostgresProtected -Spec $Spec -DockerExecutor $DockerExecutor
    $pgName = [string]$Spec['services']['postgres']['containerName']
    if (-not $pgState.Present) {
        $allowCreatePg = [bool]($Context.ContainsKey('AllowCreateMissingPostgres') -and $Context['AllowCreateMissingPostgres'])
        if (-not $allowCreatePg) {
            throw "CRITICAL POSTGRES PROTECTION: Container '$pgName' is missing. Implicit creation of database container is disabled during normal deployment."
        }
        $pgEnvMap = Build-GmsServiceEnvironmentMap -Context $Context -ServiceName 'postgres'
        $tmpPgEnv = Write-GmsTransientEnvFile -WorkspaceRoot $WorkspaceRoot -EnvMap $pgEnvMap
        try {
            $pgImg = [string]$Spec['services']['postgres']['image']
            Recreate-GmsDockerCliServiceContainer -Context $Context -ServiceName 'postgres' -ImageRef $pgImg -EnvFilePath $tmpPgEnv
        } finally {
            Remove-Item -LiteralPath $tmpPgEnv -Force -ErrorAction SilentlyContinue
        }
    } elseif ($pgState.Status -ne 'running') {
        Write-Host "[GMS DockerCli] Starting stopped protected PostgreSQL container '$pgName' without recreation..." -ForegroundColor Cyan
        $pgStartOut = Invoke-GmsDockerCliRaw -Args @('start', $pgName) -DockerExecutor $DockerExecutor
        if ($LASTEXITCODE -ne 0) { throw "Failed starting existing PostgreSQL container '$pgName': $($pgStartOut | Out-String)" }
    }
    [void](Wait-GmsDockerCliContainerHealthy -ContainerName $pgName -TimeoutSeconds 90 -AllowRunningWithoutHealthcheck -DockerExecutor $DockerExecutor)

    # Deploy backend (with transient ACL-protected env-file)
    $beEnvMap = Build-GmsServiceEnvironmentMap -Context $Context -ServiceName 'backend'
    $tmpBeEnv = Write-GmsTransientEnvFile -WorkspaceRoot $WorkspaceRoot -EnvMap $beEnvMap
    $beName = [string]$Spec['services']['backend']['containerName']
    try {
        [void](Recreate-GmsDockerCliServiceContainer -Context $Context -ServiceName 'backend' -ImageRef $BackendImage -EnvFilePath $tmpBeEnv)
    } finally {
        Remove-Item -LiteralPath $tmpBeEnv -Force -ErrorAction SilentlyContinue
    }
    [void](Wait-GmsDockerCliContainerHealthy -ContainerName $beName -TimeoutSeconds 120 -DockerExecutor $DockerExecutor)

    # Deploy frontend
    $feName = [string]$Spec['services']['frontend']['containerName']
    [void](Recreate-GmsDockerCliServiceContainer -Context $Context -ServiceName 'frontend' -ImageRef $FrontendImage)
    [void](Wait-GmsDockerCliContainerHealthy -ContainerName $feName -TimeoutSeconds 60 -AllowRunningWithoutHealthcheck -DockerExecutor $DockerExecutor)

    # Deploy nginx-proxy if gateway requires it
    if ([bool]$Spec['gateway']['requireNginx'] -and $Spec['services'].Contains('nginx-proxy')) {
        $ngSpec = $Spec['services']['nginx-proxy']
        $ngName = [string]$ngSpec['containerName']
        $ngImg = if ($env:NGINX_IMAGE) { [string]$env:NGINX_IMAGE } else { [string]$ngSpec['image'] }
        [void](Recreate-GmsDockerCliServiceContainer -Context $Context -ServiceName 'nginx-proxy' -ImageRef $ngImg)
        [void](Wait-GmsDockerCliContainerHealthy -ContainerName $ngName -TimeoutSeconds 60 -AllowRunningWithoutHealthcheck -DockerExecutor $DockerExecutor)
    }

    # Verify backend & postgres remain unexposed on host and mounts remain intact
    [void](Assert-GmsExistingMountsAndVolumes -Spec $Spec -DockerExecutor $DockerExecutor)
    [void](Assert-GmsPostgresProtected -Spec $Spec -RequireRunning -DockerExecutor $DockerExecutor)
    $bePorts = (Invoke-GmsDockerCliRaw -Args @('port', $beName) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
    if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($bePorts)) {
        throw "CRITICAL SECURITY VIOLATION: Backend container '$beName' exposes host ports: $bePorts"
    }

    return $true
}

function Test-GmsDockerCliHealth {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $false)][bool]$RequireFrontend = $true,
        [Parameter(Mandatory = $false)][bool]$RequireNginx = $false,
        [Parameter(Mandatory = $false)][switch]$SkipHttpGatewayProbe
    )
    $Spec = $Context['Spec']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    $pgName = [string]$Spec['services']['postgres']['containerName']
    $beName = [string]$Spec['services']['backend']['containerName']
    $feName = [string]$Spec['services']['frontend']['containerName']

    [void](Wait-GmsDockerCliContainerHealthy -ContainerName $pgName -TimeoutSeconds 60 -AllowRunningWithoutHealthcheck -DockerExecutor $DockerExecutor)
    [void](Wait-GmsDockerCliContainerHealthy -ContainerName $beName -TimeoutSeconds 60 -DockerExecutor $DockerExecutor)
    if ($RequireFrontend) {
        [void](Wait-GmsDockerCliContainerHealthy -ContainerName $feName -TimeoutSeconds 45 -AllowRunningWithoutHealthcheck -DockerExecutor $DockerExecutor)
    }

    # Direct backend internal /api/health probe (no port 3001 opened on host!)
    $beProbe = Invoke-GmsDockerCliRaw -Args @(
        'exec', $beName, 'node', '-e',
        "require('http').get('http://127.0.0.1:3001/api/health',(r)=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))"
    ) -DockerExecutor $DockerExecutor
    if ($LASTEXITCODE -ne 0) {
        throw "DockerCli internal backend /api/health probe failed: $($beProbe | Out-String)"
    }

    # Verify Nginx DNS resolution to 'backend' after container replacement!
    $gatewayMode = [string]$Spec['gateway']['mode']
    if ($RequireNginx -and $Spec['services'].Contains('nginx-proxy')) {
        $ngName = [string]$Spec['services']['nginx-proxy']['containerName']
        [void](Wait-GmsDockerCliContainerHealthy -ContainerName $ngName -TimeoutSeconds 45 -AllowRunningWithoutHealthcheck -DockerExecutor $DockerExecutor)
        $dnsOut = Invoke-GmsDockerCliRaw -Args @('exec', $ngName, 'sh', '-c', 'getent hosts backend >/dev/null 2>&1 && getent hosts frontend >/dev/null 2>&1') -DockerExecutor $DockerExecutor
        if ($LASTEXITCODE -ne 0) {
            throw "CRITICAL PROXY DNS ERROR: '$ngName' could not resolve internal aliases 'backend'/'frontend': $($dnsOut | Out-String)"
        }
    } elseif ($RequireFrontend -and $gatewayMode -eq 'frontend-http-8080') {
        $dnsOut = Invoke-GmsDockerCliRaw -Args @('exec', $feName, 'sh', '-c', 'getent hosts backend >/dev/null 2>&1') -DockerExecutor $DockerExecutor
        if ($LASTEXITCODE -ne 0) {
            throw "CRITICAL FRONTEND NGINX DNS ERROR: '$feName' could not resolve backend alias over proxy-net: $($dnsOut | Out-String)"
        }
    }

    if (-not $SkipHttpGatewayProbe) {
        $httpPort = [int]$Spec['gateway']['httpPort']
        if ($RequireNginx -and $gatewayMode -eq 'nginx-proxy-tls-and-8080') {
            $tlsOut = Invoke-GmsDockerCliRaw -Args @(
                'exec', $beName, 'node', '-e',
                "const h=require('https');(async()=>{for(const p of ['/health','/api/health/readiness','/']){await new Promise((res,rej)=>{const q=h.get({hostname:'nginx-proxy',port:443,path:p,rejectUnauthorized:false},r=>r.statusCode===200?res():rej(new Error(p+'->'+r.statusCode)));q.on('error',rej);});}})().then(()=>process.exit(0)).catch(e=>{console.error(e);process.exit(1)})"
            ) -DockerExecutor $DockerExecutor
            if ($LASTEXITCODE -ne 0) {
                throw "HTTPS gateway probe via nginx-proxy failed: $($tlsOut | Out-String)"
            }
        } else {
            # Verify HTTP port (default 8080) end-to-end through host listener -> proxy -> frontend/backend
            $probeUrlApi = "http://127.0.0.1:${httpPort}/api/health"
            $probeUrlRoot = "http://127.0.0.1:${httpPort}/"
            try {
                $rRoot = Invoke-WebRequest -Uri $probeUrlRoot -UseBasicParsing -TimeoutSec 10
                if ([int]$rRoot.StatusCode -ne 200) { throw "HTTP $probeUrlRoot returned $($rRoot.StatusCode)" }
                $rApi = Invoke-WebRequest -Uri $probeUrlApi -UseBasicParsing -TimeoutSec 10
                if ([int]$rApi.StatusCode -ne 200) { throw "HTTP $probeUrlApi returned $($rApi.StatusCode)" }
            } catch {
                throw "HTTP gateway port $httpPort probe failed: $($_.Exception.Message)"
            }
        }
    }

    return [PSCustomObject]@{
        PostgresHealthy = $true
        BackendHealthy  = $true
        FrontendHealthy = $RequireFrontend
        DnsVerified     = $true
    }
}

Export-ModuleMember -Function @(
    'Invoke-GmsDockerCliRaw',
    'Build-GmsServiceEnvironmentMap',
    'Ensure-GmsDockerNetworks',
    'Assert-GmsDockerCliPreflight',
    'Get-GmsDockerCliServiceContainerIds',
    'Stop-GmsDockerCliWriters',
    'New-GmsDockerContainerArgs',
    'Invoke-GmsDockerCliMigrator',
    'Recreate-GmsDockerCliServiceContainer',
    'Deploy-GmsDockerCliServices',
    'Test-GmsDockerCliHealth'
)

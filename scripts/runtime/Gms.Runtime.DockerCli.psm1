# ==============================================================================
# GMS Compose-Free Docker CLI Runtime Adapter Module (PS 5.1 & PS 7+ Compatible)
# ==============================================================================
# Orchestrates GMS containers directly via signed `docker.exe` / `docker` CLI
# driven by declarative runtime JSON specifications, without invoking
# `docker-compose.exe` and without forging fake Docker Compose metadata labels.
# ==============================================================================

Set-StrictMode -Version Latest

$script:VerifiedDockerBinary = $null

function Set-GmsVerifiedDockerBinary {
    param([Parameter(Mandatory = $true)][string]$BinaryPath)
    $script:VerifiedDockerBinary = $BinaryPath
}

function ConvertTo-GmsUriComponent {
    param([Parameter(Mandatory = $false)][string]$Value = '')
    if ($null -eq $Value) { return '' }
    return [System.Uri]::EscapeDataString($Value)
}

function Invoke-GmsDockerCliResult {
    param(
        [Parameter(Mandatory = $true)][Alias('Args')][string[]]$DockerArgs,
        [Parameter(Mandatory = $false)][scriptblock]$DockerExecutor = $null,
        [Parameter(Mandatory = $false)][int]$TimeoutMs = 0
    )
    if ($DockerExecutor) {
        $global:LASTEXITCODE = 0
        $mockOut = & $DockerExecutor ([string[]]$DockerArgs)
        $ec = [int]$LASTEXITCODE
        $stdoutStr = if ($null -eq $mockOut) { '' } else { ($mockOut | Out-String) }
        return [PSCustomObject]@{
            ExitCode = $ec
            Stdout   = $stdoutStr
            Stderr   = ''
            TimedOut = $false
        }
    }
    $dockerExec = if (-not [string]::IsNullOrWhiteSpace($script:VerifiedDockerBinary)) { $script:VerifiedDockerBinary } else { 'docker' }
    if (-not (Get-Command Invoke-GmsNativeProcess -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $PSScriptRoot 'Gms.Runtime.Common.psm1') -Force 3>$null
    }
    return (Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList $DockerArgs -TimeoutMs $TimeoutMs)
}

function Invoke-GmsDockerCliRaw {
    param(
        [Parameter(Mandatory = $true)][Alias('Args')][string[]]$DockerArgs,
        [Parameter(Mandatory = $false)][scriptblock]$DockerExecutor = $null,
        [Parameter(Mandatory = $false)][switch]$SuppressStderr,
        [Parameter(Mandatory = $false)][int]$TimeoutMs = 0
    )
    $res = Invoke-GmsDockerCliResult -DockerArgs $DockerArgs -DockerExecutor $DockerExecutor -TimeoutMs $TimeoutMs
    $global:LASTEXITCODE = [int]$res.ExitCode
    if ($SuppressStderr -or $res.ExitCode -eq 0) {
        return $res.Stdout
    }
    if (-not [string]::IsNullOrWhiteSpace($res.Stderr)) {
        $safeStderr = if (Get-Command ConvertTo-GmsRedactedDiagnostic -ErrorAction SilentlyContinue) {
            ConvertTo-GmsRedactedDiagnostic -Text $res.Stderr
        } else {
            $res.Stderr
        }
        if (-not [string]::IsNullOrWhiteSpace($res.Stdout)) {
            return ($res.Stdout.TrimEnd("`r", "`n") + "`n" + $safeStderr)
        }
        return $safeStderr
    }
    return $res.Stdout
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
    # P0-03 Strict Least-Privilege Env Allowlist (NEVER copy full .env or postgres superuser secrets to backend/migrator!)
    $backendAllowlist = @(
        'PORT', 'NODE_ENV', 'CORS_ORIGIN', 'COOKIE_SECURE', 'SAME_SITE',
        'UPLOAD_DIR', 'MAX_FILE_SIZE_MB', 'LOCAL_BACKUP_DIR', 'OFFSITE_BACKUP_DIR',
        'JWT_ACCESS_SECRET', 'JWT_REFRESH_SECRET', 'JWT_ACCESS_EXPIRES_IN', 'JWT_REFRESH_EXPIRES_IN',
        'BACKUP_SIGNATURE_SECRET', 'ENABLE_TEST_SPEC_FIXTURES', 'GMS_TEST_HARNESS',
        'GMS_DISABLE_PROVISIONAL_OVERDUE', 'DEFAULT_ADMIN_EMAIL', 'DEFAULT_ADMIN_PASSWORD',
        'GMS_APP_USER', 'GMS_BACKUP_USER'
    )

    if ($ServiceName -eq 'backend') {
        foreach ($ak in $backendAllowlist) {
            $val = ConvertFrom-GmsEnvValue -Key $ak -DotEnvMap $DotEnvMap
            if (-not [string]::IsNullOrEmpty($val)) {
                $envOut[$ak] = $val
            }
        }
    }

    $pgDb = ConvertFrom-GmsEnvValue -Key 'POSTGRES_DB' -DotEnvMap $DotEnvMap -DefaultValue 'gms'
    $appUser = ConvertFrom-GmsEnvValue -Key 'GMS_APP_USER' -DotEnvMap $DotEnvMap -DefaultValue 'gms_app'
    $appPass = ConvertFrom-GmsEnvValue -Key 'GMS_APP_PASSWORD' -DotEnvMap $DotEnvMap
    $ownerUser = ConvertFrom-GmsEnvValue -Key 'GMS_OWNER_USER' -DotEnvMap $DotEnvMap -DefaultValue 'gms_owner'
    $ownerPass = ConvertFrom-GmsEnvValue -Key 'GMS_OWNER_PASSWORD' -DotEnvMap $DotEnvMap
    $backupUser = ConvertFrom-GmsEnvValue -Key 'GMS_BACKUP_USER' -DotEnvMap $DotEnvMap -DefaultValue 'gms_backup'
    $backupPass = ConvertFrom-GmsEnvValue -Key 'GMS_BACKUP_PASSWORD' -DotEnvMap $DotEnvMap
    $pgSuperUser = ConvertFrom-GmsEnvValue -Key 'POSTGRES_USER' -DotEnvMap $DotEnvMap -DefaultValue 'postgres'

    if ($ServiceName -eq 'backend') {
        if (-not $appPass -or $appUser -eq $pgSuperUser -or $appUser -eq 'postgres') {
            if (-not $AllowMissingSecrets) {
                throw "CRITICAL DB SECURITY VIOLATION (P0-03): Explicit least-privilege GMS_APP_PASSWORD (non-superuser '$appUser') is required for backend; superuser fallback to postgres is prohibited."
            }
        } else {
            $encU = ConvertTo-GmsUriComponent -Value $appUser
            $encP = ConvertTo-GmsUriComponent -Value $appPass
            $encDb = ConvertTo-GmsUriComponent -Value $pgDb
            $envOut['DATABASE_URL'] = "postgresql://${encU}:${encP}@postgres:5432/${encDb}?schema=public"
        }

        if (-not $backupPass -or $backupUser -eq $pgSuperUser -or $backupUser -eq 'postgres') {
            if (-not $AllowMissingSecrets) {
                throw "CRITICAL DB SECURITY VIOLATION (P0-03): Explicit least-privilege GMS_BACKUP_PASSWORD (non-superuser '$backupUser') is required for backend BACKUP_DATABASE_URL; fallback to superuser is prohibited."
            }
        } else {
            $encBu = ConvertTo-GmsUriComponent -Value $backupUser
            $encBp = ConvertTo-GmsUriComponent -Value $backupPass
            $encDb = ConvertTo-GmsUriComponent -Value $pgDb
            $envOut['BACKUP_DATABASE_URL'] = "postgresql://${encBu}:${encBp}@postgres:5432/${encDb}?schema=public"
        }
    } elseif ($ServiceName -eq 'migrator') {
        if (-not $ownerPass -or $ownerUser -eq $pgSuperUser -or $ownerUser -eq 'postgres') {
            if (-not $AllowMissingSecrets) {
                throw "CRITICAL DB SECURITY VIOLATION (P0-03): Explicit least-privilege GMS_OWNER_PASSWORD (non-superuser '$ownerUser') is required for migrator; superuser fallback to postgres is prohibited."
            }
        } else {
            $encMu = ConvertTo-GmsUriComponent -Value $ownerUser
            $encMp = ConvertTo-GmsUriComponent -Value $ownerPass
            $encDb = ConvertTo-GmsUriComponent -Value $pgDb
            $envOut['DATABASE_URL'] = "postgresql://${encMu}:${encMp}@postgres:5432/${encDb}?schema=public"
        }

        if (-not $backupPass -or $backupUser -eq $pgSuperUser -or $backupUser -eq 'postgres') {
            if (-not $AllowMissingSecrets) {
                throw "CRITICAL DB SECURITY VIOLATION (P0-03): Explicit least-privilege GMS_BACKUP_PASSWORD (non-superuser '$backupUser') is required for migrator BACKUP_DATABASE_URL; fallback to superuser is prohibited."
            }
        } else {
            $encBu = ConvertTo-GmsUriComponent -Value $backupUser
            $encBp = ConvertTo-GmsUriComponent -Value $backupPass
            $encDb = ConvertTo-GmsUriComponent -Value $pgDb
            $envOut['BACKUP_DATABASE_URL'] = "postgresql://${encBu}:${encBp}@postgres:5432/${encDb}?schema=public"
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
        [Parameter(Mandatory = $false)][switch]$DryRun,
        [Parameter(Mandatory = $false)][string[]]$NetworkKeys = @('db-net', 'proxy-net')
    )
    $Spec = $Context['Spec']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    foreach ($netKey in $NetworkKeys) {
        if (-not $Spec['networks'].Contains($netKey)) { continue }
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

function Assert-GmsContainerOwnership {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][string]$ContainerName
    )
    $Spec = $Context['Spec']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }
    $expectedProject = [string]$Spec['projectName']

    $lblRaw = (Invoke-GmsDockerCliRaw -Args @('inspect', '--format', '{{json .Config.Labels}}', $ContainerName) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($lblRaw)) {
        return $false
    }
    $lblObj = $lblRaw | ConvertFrom-Json
    $isGmsManaged = ($lblObj.PSObject.Properties['com.gms.managed'] -and [string]$lblObj.'com.gms.managed' -eq 'true' -and $lblObj.PSObject.Properties['com.gms.project'] -and [string]$lblObj.'com.gms.project' -eq $expectedProject)
    $isComposeOwned = ($lblObj.PSObject.Properties['com.docker.compose.project'] -and [string]$lblObj.'com.docker.compose.project' -eq $expectedProject)
    if (-not $isGmsManaged -and -not $isComposeOwned) {
        throw "CRITICAL OWNERSHIP VIOLATION (P0-09): Existing container '$ContainerName' is not owned by GMS project '$expectedProject' (missing com.gms.project or com.docker.compose.project label). Refusing removal."
    }
    return $true
}

function Assert-GmsDockerCliPreMutationReady {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $false)][switch]$CheckImages
    )
    $Spec = $Context['Spec']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    # Validate least-privilege service environment generation BEFORE stopping existing stack
    [void](Build-GmsServiceEnvironmentMap -Context $Context -ServiceName 'backend')
    [void](Build-GmsServiceEnvironmentMap -Context $Context -ServiceName 'migrator')

    if ($CheckImages) {
        $imgsToCheck = @()
        if ($Context.ContainsKey('BackendImage') -and $Context['BackendImage']) { $imgsToCheck += [string]$Context['BackendImage'] }
        if ($Context.ContainsKey('FrontendImage') -and $Context['FrontendImage']) { $imgsToCheck += [string]$Context['FrontendImage'] }
        if ($Context.ContainsKey('MigratorImage') -and $Context['MigratorImage']) { $imgsToCheck += [string]$Context['MigratorImage'] }
        foreach ($img in $imgsToCheck) {
            [void](Invoke-GmsDockerCliRaw -Args @('image', 'inspect', $img) -DockerExecutor $DockerExecutor -SuppressStderr)
            if ($LASTEXITCODE -ne 0) {
                throw "CRITICAL PRE-MUTATION PREFLIGHT FAILURE: Required image '$img' is not available locally."
            }
        }
    }

    foreach ($svcKey in @('backend', 'frontend')) {
        if ($Spec['services'].Contains($svcKey)) {
            $cname = [string]$Spec['services'][$svcKey]['containerName']
            $exists = (Invoke-GmsDockerCliRaw -Args @('ps', '-a', '-q', '-f', "name=^/${cname}$") -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
            if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($exists)) {
                [void](Assert-GmsContainerOwnership -Context $Context -ContainerName $cname)
            }
        }
    }
    return $true
}

function Assert-GmsDockerCliPreflight {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $false)][switch]$SkipDaemonCheck,
        [Parameter(Mandatory = $false)][switch]$SkipCredentialCheck
    )
    $Spec = $Context['Spec']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }
    if ($null -eq $Spec) {
        throw "DockerCli adapter requires a validated declarative Runtime Specification (Spec)."
    }

    if ($Context.ContainsKey('VerifiedDockerBinary') -and $Context['VerifiedDockerBinary']) {
        Set-GmsVerifiedDockerBinary -BinaryPath ([string]$Context['VerifiedDockerBinary'])
    }

    if (-not $SkipCredentialCheck) {
        [void](Build-GmsServiceEnvironmentMap -Context $Context -ServiceName 'backend')
        [void](Build-GmsServiceEnvironmentMap -Context $Context -ServiceName 'migrator')
    }

    if (-not $SkipDaemonCheck) {
        if (-not (Get-Command Test-GmsDockerDaemonReady -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $PSScriptRoot 'Gms.Runtime.Common.psm1') -Force 3>$null
        }
        $dockerBinProbe = if (-not [string]::IsNullOrWhiteSpace($script:VerifiedDockerBinary)) { $script:VerifiedDockerBinary } else { 'docker' }
        $daemonProbe = Test-GmsDockerDaemonReady -DockerBinary $dockerBinProbe -TimeoutMs 15000 -DockerExecutor $DockerExecutor
        if (-not $daemonProbe.Ready) {
            throw "Docker daemon is not responsive ($($daemonProbe.Reason))"
        }
        [void](Ensure-GmsDockerNetworks -Context $Context -DryRun)
        [void](Assert-GmsExistingMountsAndVolumes -Spec $Spec -DockerExecutor $DockerExecutor -DockerBinary $dockerBinProbe)
        [void](Assert-GmsPostgresProtected -Spec $Spec -DockerExecutor $DockerExecutor -DockerBinary $dockerBinProbe)

        # Ensure backend, migrator, & postgres NEVER publish host port 3001 / 5432, and frontend has no host port when Nginx owns 8080/443
        $noHostPortServices = @('backend', 'postgres')
        if ([bool]$Spec['gateway']['requireNginx']) { $noHostPortServices += 'frontend' }
        foreach ($svcKey in $noHostPortServices) {
            if (-not $Spec['services'].Contains($svcKey)) { continue }
            $cname = [string]$Spec['services'][$svcKey]['containerName']
            $portsRaw = (Invoke-GmsDockerCliRaw -Args @('port', $cname) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
            if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($portsRaw)) {
                throw "CRITICAL SECURITY VIOLATION: Internal service container '$cname' exposes host ports: $portsRaw"
            }
        }

        if ([bool]$Spec['gateway']['requireNginx'] -and $Spec['services'].Contains('nginx-proxy')) {
            $ngName = [string]$Spec['services']['nginx-proxy']['containerName']
            $ngExist = (Invoke-GmsDockerCliRaw -Args @('ps', '-a', '-q', '-f', "name=^/${ngName}$") -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
            if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($ngExist)) {
                $ngPorts = (Invoke-GmsDockerCliRaw -Args @('port', $ngName) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
                $expHttp = [int]$Spec['gateway']['httpPort']
                if (-not ($ngPorts -match ":$expHttp\b")) {
                    throw "CRITICAL GATEWAY VIOLATION: Preserved Nginx container '$ngName' is not bound to host HTTP port $expHttp (ports: '$ngPorts')."
                }
            } elseif ($Spec['gateway'].Contains('preserveExistingNginx') -and [bool]$Spec['gateway']['preserveExistingNginx']) {
                throw "CRITICAL GATEWAY VIOLATION: gateway.preserveExistingNginx=true, but existing Nginx container '$ngName' was not found."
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
        $anyIds = @(Get-GmsDockerCliServiceContainerIds -Context $Context -ServiceName $svcKey -IncludeStopped)
        if ($anyIds.Count -gt 0 -and $svcKey -eq 'backend') {
            # P0-05: Clear restart policy BEFORE stop so Docker daemon cannot auto-start writer on host reboot during maintenance/migration!
            [void](Invoke-GmsDockerCliRaw -Args @('update', '--restart=no', $cname) -DockerExecutor $DockerExecutor -SuppressStderr)
        }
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
        [Parameter(Mandatory = $false)][switch]$IsRunRm,
        [Parameter(Mandatory = $false)][switch]$IsDetachedRun,
        [Parameter(Mandatory = $false)][hashtable]$ExtraLabels = $null
    )
    $svc = $Spec['services'][$ServiceName]
    $cname = if ($ContainerNameOverride) { $ContainerNameOverride } else { [string]$svc['containerName'] }
    $netName = [string]$Spec['networks'][$PrimaryNetworkKey]['name']

    $args = New-Object System.Collections.Generic.List[string]
    if ($IsRunRm) {
        $args.Add('run')
        $args.Add('--rm')
    } elseif ($IsDetachedRun) {
        $args.Add('run')
        $args.Add('-d')
        $args.Add('--pull=never')
        $args.Add('--restart')
        $args.Add('no')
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

    if (-not $IsRunRm -and -not $IsDetachedRun -and $svc.Contains('restartPolicy') -and $svc['restartPolicy']) {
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
    if ($null -ne $ExtraLabels) {
        foreach ($elk in $ExtraLabels.Keys) {
            $args.Add('--label'); $args.Add("$elk=$($ExtraLabels[$elk])")
        }
    }

    $args.Add($ImageRef)
    if (-not $IsRunRm -and -not $IsDetachedRun -and $svc.Contains('command') -and $svc['command']) {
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
    $EffectiveStateRoot = if ($Context.ContainsKey('StateRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Context['StateRoot'])) {
        [string]$Context['StateRoot']
    } elseif ($Spec -and $Spec.Contains('stateRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Spec['stateRoot'])) {
        [string]$Spec['stateRoot']
    } else {
        $WorkspaceRoot
    }
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }
    $MigratorImage = if ($Context.ContainsKey('MigratorImage') -and $Context['MigratorImage']) { [string]$Context['MigratorImage'] } else { [string]$env:MIGRATOR_IMAGE }
    if ([string]::IsNullOrWhiteSpace($MigratorImage)) {
        throw "MigratorImage reference is required for DockerCli migrator execution."
    }

    [void](Ensure-GmsDockerNetworks -Context $Context -NetworkKeys @('db-net'))

    $baseName = [string]$Spec['services']['migrator']['containerName']
    $runName = "$baseName-run-$([System.Guid]::NewGuid().ToString('N').Substring(0, 8))"
    $envMap = Build-GmsServiceEnvironmentMap -Context $Context -ServiceName 'migrator'
    $tmpEnvFile = Write-GmsTransientEnvFile -WorkspaceRoot $EffectiveStateRoot -EnvMap $envMap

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

function Invoke-GmsPostgresQueryInternal {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][string]$Sql,
        [Parameter(Mandatory = $false)][int]$TimeoutMs = 20000
    )
    $Spec = $Context['Spec']
    $pgName = [string]$Spec['services']['postgres']['containerName']
    $DotEnvMap = if ($Context.ContainsKey('DotEnvMap') -and $Context['DotEnvMap']) { $Context['DotEnvMap'] } else { Read-GmsDotEnv -EnvFilePath ([string]$Context['EnvFilePath']) }
    $pgUser = ConvertFrom-GmsEnvValue -Key 'POSTGRES_USER' -DotEnvMap $DotEnvMap -DefaultValue 'postgres'
    $pgDb = ConvertFrom-GmsEnvValue -Key 'POSTGRES_DB' -DotEnvMap $DotEnvMap -DefaultValue 'gms'
    $pgPass = ConvertFrom-GmsEnvValue -Key 'POSTGRES_PASSWORD' -DotEnvMap $DotEnvMap -DefaultValue ''
    $dockerExec = if (-not [string]::IsNullOrWhiteSpace($script:VerifiedDockerBinary)) { $script:VerifiedDockerBinary } else { 'docker' }
    $envArg = @{}
    if (-not [string]::IsNullOrWhiteSpace($pgPass)) { $envArg['PGPASSWORD'] = $pgPass }
    return (Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('exec', '-i', $pgName, 'psql', '-h', '127.0.0.1', '-U', $pgUser, '-d', $pgDb, '-t', '-A', '-v', 'ON_ERROR_STOP=1') -Environment $envArg -StandardInput ($Sql + "`n") -TimeoutMs $TimeoutMs -RequireCompleteStandardInput)
}

function Test-GmsPostgresAdvisoryLockActive {
    param([Parameter(Mandatory = $true)][hashtable]$Context)
    $sql = "SELECT COUNT(*) FROM pg_locks WHERE locktype = 'advisory' AND granted = true;"
    $r = Invoke-GmsPostgresQueryInternal -Context $Context -Sql $sql -TimeoutMs 10000
    if ($r.ExitCode -ne 0) {
        return [PSCustomObject]@{ Active = $false; AdvisoryLockCount = -1; Error = $r.Stderr }
    }
    $cnt = 0
    [void][int]::TryParse($r.Stdout.Trim(), [ref]$cnt)
    return [PSCustomObject]@{ Active = ($cnt -gt 0); AdvisoryLockCount = $cnt; Error = '' }
}

function Get-GmsMigratorContainerRuntimeState {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $false)][string]$ContainerName = ''
    )
    $Spec = $Context['Spec']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }
    $proj = [string]$Spec['projectName']
    $baseName = [string]$Spec['services']['migrator']['containerName']

    $candidates = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($ContainerName)) {
        $candidates.Add($ContainerName)
    } else {
        $psByLabel = Invoke-GmsDockerCliResult -DockerArgs @('ps', '-a', '--filter', "label=com.gms.project=$proj", '--filter', 'label=com.gms.role=migrator', '--format', '{{.Names}}') -DockerExecutor $DockerExecutor -TimeoutMs 10000
        if ($psByLabel.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($psByLabel.Stdout)) {
            foreach ($n in ($psByLabel.Stdout -split "`r?`n")) {
                $t = $n.Trim()
                if ($t -and -not $candidates.Contains($t)) { $candidates.Add($t) }
            }
        }
        $psByName = Invoke-GmsDockerCliResult -DockerArgs @('ps', '-a', '--filter', "name=^/${baseName}-mig-", '--format', '{{.Names}}') -DockerExecutor $DockerExecutor -TimeoutMs 10000
        if ($psByName.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($psByName.Stdout)) {
            foreach ($n in ($psByName.Stdout -split "`r?`n")) {
                $t = $n.Trim()
                if ($t -and -not $candidates.Contains($t)) { $candidates.Add($t) }
            }
        }
    }

    $items = New-Object System.Collections.Generic.List[object]
    foreach ($cn in $candidates) {
        $ins = Invoke-GmsDockerCliResult -DockerArgs @('inspect', '--format', '{{.State.Status}}|{{.State.ExitCode}}|{{.State.OOMKilled}}|{{.State.FinishedAt}}|{{.Id}}|{{index .Config.Labels "com.gms.operation-id"}}', $cn) -DockerExecutor $DockerExecutor -TimeoutMs 10000
        if ($ins.ExitCode -eq 0 -and $ins.Stdout.Contains('|')) {
            $p = $ins.Stdout.Trim().Split('|')
            $exitInt = 0
            [void][int]::TryParse($p[1].Trim(), [ref]$exitInt)
            $oomBool = ($p[2].Trim() -eq 'true')
            $st = $p[0].Trim().ToLowerInvariant()
            $items.Add([PSCustomObject]@{
                ContainerName = $cn
                Status        = $st
                Running       = ($st -eq 'running')
                ExitCode      = $exitInt
                OOMKilled     = $oomBool
                FinishedAt    = $p[3].Trim()
                ContainerId   = $p[4].Trim()
                OperationId   = if ($p.Length -ge 6) { $p[5].Trim() } else { '' }
            })
        }
    }
    return $items.ToArray()
}

function Wait-GmsDockerCliResilientMigrator {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][string]$ContainerName,
        [Parameter(Mandatory = $true)][string]$OperationId,
        [Parameter(Mandatory = $false)][string]$TargetReleaseTag = '',
        [Parameter(Mandatory = $false)][int]$MonitorTimeoutSeconds = 600,
        [Parameter(Mandatory = $false)][int]$PollIntervalSeconds = 2,
        [Parameter(Mandatory = $false)][bool]$KeepContainerOnExit = $false
    )
    $Spec = $Context['Spec']
    $WorkspaceRoot = [string]$Context['WorkspaceRoot']
    $EffectiveStateRoot = if ($Context.ContainsKey('StateRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Context['StateRoot'])) {
        [string]$Context['StateRoot']
    } elseif ($Spec -and $Spec.Contains('stateRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Spec['stateRoot'])) {
        [string]$Spec['stateRoot']
    } else {
        $WorkspaceRoot
    }
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }
    $logDir = Join-Path (Get-GmsLockDirectory -WorkspaceRoot $EffectiveStateRoot) 'logs'
    if (-not (Test-Path -LiteralPath $logDir -PathType Container)) {
        New-Item -Path $logDir -ItemType Directory -Force | Out-Null
    }
    $logPath = Join-Path $logDir "migrator-${OperationId}.log"
    $deadline = (Get-Date).AddSeconds($MonitorTimeoutSeconds)

    while ($true) {
        $states = @(Get-GmsMigratorContainerRuntimeState -Context $Context -ContainerName $ContainerName)
        if ($states.Count -eq 0) {
            throw "CRITICAL MIGRATION STATE MISSING: Expected detached migrator container '$ContainerName' disappeared before inspection! Inspect PostgreSQL _prisma_migrations before proceeding."
        }
        $st = $states[0]
        $logSnap = Invoke-GmsDockerCliResult -DockerArgs @('logs', $ContainerName) -DockerExecutor $DockerExecutor -TimeoutMs 15000
        $combinedLog = ($logSnap.Stdout + $(if ($logSnap.Stderr) { "`n" + $logSnap.Stderr } else { '' })).Trim()
        if ($combinedLog) {
            [System.IO.File]::WriteAllText($logPath, (ConvertTo-GmsRedactedDiagnostic -Text $combinedLog), [System.Text.UTF8Encoding]::new($false))
        }

        if (-not $st.Running -and ($st.Status -in @('exited', 'dead'))) {
            $finalStatus = if ($st.ExitCode -eq 0 -and -not $st.OOMKilled) { 'COMPLETED' } else { 'FAILED' }
            [void](Write-GmsMigratorExecutionState -WorkspaceRoot $EffectiveStateRoot -MigratorState ([ordered]@{
                operationId      = $OperationId
                containerName    = $ContainerName
                containerId      = $st.ContainerId
                targetReleaseTag = $TargetReleaseTag
                status           = $finalStatus
                exitCode         = $st.ExitCode
                oomKilled        = $st.OOMKilled
                finishedAt       = $st.FinishedAt
                logFilePath      = $logPath
                containerRemoved = (-not $KeepContainerOnExit)
                updatedAtUtc     = (Get-Date).ToUniversalTime().ToString('o')
            }))
            if (-not $KeepContainerOnExit) {
                [void](Invoke-GmsDockerCliResult -DockerArgs @('rm', '-f', $ContainerName) -DockerExecutor $DockerExecutor -TimeoutMs 15000)
            }
            return [PSCustomObject]@{
                Status           = $finalStatus
                ContainerRunning = $false
                ExitCode         = $st.ExitCode
                OOMKilled        = $st.OOMKilled
                ContainerName    = $ContainerName
                ContainerId      = $st.ContainerId
                LogFilePath      = $logPath
                Logs             = $combinedLog
            }
        }

        if ((Get-Date) -ge $deadline) {
            # CRITICAL LIFECYCLE PROTECTION: NEVER kill a still-running migration container on monitor timeout!
            [void](Write-GmsMigratorExecutionState -WorkspaceRoot $EffectiveStateRoot -MigratorState ([ordered]@{
                operationId      = $OperationId
                containerName    = $ContainerName
                containerId      = $st.ContainerId
                targetReleaseTag = $TargetReleaseTag
                status           = 'MONITOR_TIMEOUT'
                exitCode         = $null
                oomKilled        = $false
                finishedAt       = ''
                logFilePath      = $logPath
                containerRemoved = $false
                updatedAtUtc     = (Get-Date).ToUniversalTime().ToString('o')
            }))
            return [PSCustomObject]@{
                Status           = 'RUNNING_TIMEOUT'
                ContainerRunning = $true
                ExitCode         = 125
                OOMKilled        = $false
                ContainerName    = $ContainerName
                ContainerId      = $st.ContainerId
                LogFilePath      = $logPath
                Logs             = $combinedLog
            }
        }

        Start-Sleep -Seconds $PollIntervalSeconds
    }
}

function Invoke-GmsDockerCliResilientMigrator {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][string[]]$CommandArgs,
        [Parameter(Mandatory = $true)][string]$OperationId,
        [Parameter(Mandatory = $false)][string]$TargetReleaseTag = '',
        [Parameter(Mandatory = $false)][int]$MonitorTimeoutSeconds = 600,
        [Parameter(Mandatory = $false)][int]$PollIntervalSeconds = 2
    )
    $Spec = $Context['Spec']
    $WorkspaceRoot = [string]$Context['WorkspaceRoot']
    $EffectiveStateRoot = if ($Context.ContainsKey('StateRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Context['StateRoot'])) {
        [string]$Context['StateRoot']
    } elseif ($Spec -and $Spec.Contains('stateRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Spec['stateRoot'])) {
        [string]$Spec['stateRoot']
    } else {
        $WorkspaceRoot
    }
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }
    $MigratorImage = if ($Context.ContainsKey('MigratorImage') -and $Context['MigratorImage']) { [string]$Context['MigratorImage'] } else { [string]$env:MIGRATOR_IMAGE }
    if ([string]::IsNullOrWhiteSpace($MigratorImage)) {
        throw "MigratorImage reference is required for DockerCli resilient migrator execution."
    }

    # Check active detached migrator containers FIRST (never launch duplicate migrator!)
    $activeContainers = @(Get-GmsMigratorContainerRuntimeState -Context $Context | Where-Object { $_.Running })
    if ($activeContainers.Count -gt 0) {
        $existing = $activeContainers[0]
        if ($existing.OperationId -eq $OperationId) {
            Write-Host "[GMS Migrator Lifecycle] Re-attaching to running migrator container '$($existing.ContainerName)' for Op '$OperationId'..." -ForegroundColor Yellow
            return (Wait-GmsDockerCliResilientMigrator -Context $Context -ContainerName $existing.ContainerName -OperationId $OperationId -TargetReleaseTag $TargetReleaseTag -MonitorTimeoutSeconds $MonitorTimeoutSeconds -PollIntervalSeconds $PollIntervalSeconds)
        }
        throw "CRITICAL MIGRATOR CONCURRENCY VIOLATION: Active migrator container '$($existing.ContainerName)' (Op='$($existing.OperationId)') is still running. Refusing to start a second migrator or kill the active migration."
    }

    $advLock = Test-GmsPostgresAdvisoryLockActive -Context $Context
    if ($advLock.Active) {
        throw "CRITICAL MIGRATOR CONCURRENCY VIOLATION: PostgreSQL holds $($advLock.AdvisoryLockCount) active advisory lock(s). Refusing to launch concurrent migration."
    }

    [void](Ensure-GmsDockerNetworks -Context $Context -NetworkKeys @('db-net'))

    $baseName = [string]$Spec['services']['migrator']['containerName']
    $runName = "$baseName-mig-$($OperationId.Substring(0, [Math]::Min(8, $OperationId.Length)))-$([System.Guid]::NewGuid().ToString('N').Substring(0, 6))"
    $envMap = Build-GmsServiceEnvironmentMap -Context $Context -ServiceName 'migrator'
    $tmpEnvFile = Write-GmsTransientEnvFile -WorkspaceRoot $EffectiveStateRoot -EnvMap $envMap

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
            -IsDetachedRun `
            -ExtraLabels @{ 'com.gms.role' = 'migrator'; 'com.gms.operation-id' = $OperationId }
        $fullArgs = $createRunArgs + $CommandArgs
        $launch = Invoke-GmsDockerCliResult -DockerArgs $fullArgs -DockerExecutor $DockerExecutor -TimeoutMs 30000
        if ($launch.ExitCode -ne 0) {
            throw "Failed launching detached migrator '$runName': $(ConvertTo-GmsRedactedDiagnostic -Text ($launch.Stderr + "`n" + $launch.Stdout))"
        }
        $cid = $launch.Stdout.Trim()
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
        if ($tmpEnvFile -and (Test-Path -LiteralPath $tmpEnvFile -PathType Leaf)) {
            Remove-Item -LiteralPath $tmpEnvFile -Force -ErrorAction SilentlyContinue
        }
    }

    return (Wait-GmsDockerCliResilientMigrator -Context $Context -ContainerName $runName -OperationId $OperationId -TargetReleaseTag $TargetReleaseTag -MonitorTimeoutSeconds $MonitorTimeoutSeconds -PollIntervalSeconds $PollIntervalSeconds)
}

function Get-GmsDatabaseMigrationState {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$ExpectedMigrationChecksums = $null
    )
    $tblRes = Invoke-GmsPostgresQueryInternal -Context $Context -Sql "SELECT CASE WHEN to_regclass('public.""_prisma_migrations""') IS NOT NULL THEN '1' ELSE '0' END;"
    if ($tblRes.ExitCode -ne 0 -or $tblRes.Stdout.Trim() -ne '1') {
        return [ordered]@{
            HasTable          = $false
            AppliedMigrations = @()
            Unfinished        = @()
            UnfinishedCount   = -1
            MatchesExpected   = $false
            ChecksumMismatches = @()
            MissingExpected   = @()
            UnexpectedApplied = @()
        }
    }

    $q = @"
SELECT migration_name || '|' || COALESCE(checksum, '') || '|' ||
       CASE WHEN finished_at IS NOT NULL THEN 'FINISHED'
            WHEN rolled_back_at IS NOT NULL THEN 'ROLLED_BACK'
            ELSE 'UNFINISHED' END
FROM "_prisma_migrations"
ORDER BY started_at ASC, migration_name ASC;
"@
    $r = Invoke-GmsPostgresQueryInternal -Context $Context -Sql $q
    if ($r.ExitCode -ne 0) {
        throw "Failed querying _prisma_migrations: $($r.Stderr)"
    }
    $appliedMap = @{}
    $unfinished = New-Object System.Collections.Generic.List[string]
    $appliedNames = New-Object System.Collections.Generic.List[string]
    foreach ($line in ($r.Stdout -split "`r?`n")) {
        $t = $line.Trim()
        if (-not $t -or -not $t.Contains('|')) { continue }
        $p = $t.Split('|')
        $mName = $p[0].Trim()
        $mSum = $p[1].Trim().ToLowerInvariant()
        $mState = $p[2].Trim()
        if ($mState -eq 'UNFINISHED') {
            $unfinished.Add($mName)
        } elseif ($mState -eq 'FINISHED') {
            $appliedNames.Add($mName)
            $appliedMap[$mName] = $mSum
        }
    }

    $missing = New-Object System.Collections.Generic.List[string]
    $unexpected = New-Object System.Collections.Generic.List[string]
    $mismatches = New-Object System.Collections.Generic.List[string]
    [bool]$matchesExpected = ($unfinished.Count -eq 0 -and $appliedNames.Count -gt 0)

    if ($null -ne $ExpectedMigrationChecksums -and $ExpectedMigrationChecksums.Count -gt 0) {
        foreach ($ek in ($ExpectedMigrationChecksums.Keys | Sort-Object)) {
            if (-not $appliedMap.ContainsKey($ek)) {
                $missing.Add($ek)
            } else {
                $expHash = ([string]$ExpectedMigrationChecksums[$ek]).ToLowerInvariant()
                if ($expHash -notmatch '^[a-f0-9]{64}$' -or $appliedMap[$ek] -ne $expHash) {
                    $mismatches.Add("$ek (expected=$expHash, actual=$($appliedMap[$ek]))")
                }
            }
        }
        foreach ($ak in $appliedNames) {
            if (-not $ExpectedMigrationChecksums.Contains($ak)) {
                $unexpected.Add($ak)
            }
        }
        $matchesExpected = ($unfinished.Count -eq 0 -and $missing.Count -eq 0 -and $unexpected.Count -eq 0 -and $mismatches.Count -eq 0)
    }

    return [ordered]@{
        HasTable           = $true
        AppliedCount       = $appliedNames.Count
        AppliedMigrations  = $appliedNames.ToArray()
        AppliedChecksums   = $appliedMap
        Unfinished         = $unfinished.ToArray()
        UnfinishedCount    = $unfinished.Count
        MissingExpected    = $missing.ToArray()
        UnexpectedApplied  = $unexpected.ToArray()
        ChecksumMismatches = $mismatches.ToArray()
        MatchesExpected    = $matchesExpected
    }
}

function Assert-GmsMigrationCompletionGate {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$ExpectedMigrationChecksums = $null,
        [Parameter(Mandatory = $false)][int]$MigratorExitCode = -1,
        [Parameter(Mandatory = $false)][bool]$MigratorOomKilled = $false,
        [Parameter(Mandatory = $false)][switch]$AllowMissingExitCodeForLegacySchemaOnly,
        [Parameter(Mandatory = $false)][switch]$RunMigratorInvariantScripts,
        [Parameter(Mandatory = $false)][switch]$VerifyCoreTablesAndConstraints,
        [Parameter(Mandatory = $false)][switch]$RequireDatabaseRoleGrants
    )
    [string]$verificationSource = 'MigratorExitCodeVerified'
    if ($MigratorOomKilled) {
        throw "CRITICAL MIGRATION GATE FAILURE: Migrator OOMKilled=$MigratorOomKilled. Migration NOT verified."
    }
    if ($MigratorExitCode -gt 0) {
        throw "CRITICAL MIGRATION GATE FAILURE: Migrator exit code was $MigratorExitCode. Migration NOT verified."
    }
    if ($MigratorExitCode -lt 0) {
        if (-not $AllowMissingExitCodeForLegacySchemaOnly) {
            throw "CRITICAL MIGRATION GATE FAILURE: Missing verified migrator exit code (MigratorExitCode=$MigratorExitCode). Refusing to fabricate exit code 0."
        }
        $verificationSource = 'LegacySchemaVerificationWithoutExitCode'
        Write-Warning "[GMS Migration Gate] Resuming without reliable migrator-state exit code; enforcing full schema, checksum, constraint, index, FK, role, and invariant verification (LEGACY_SCHEMA_VERIFICATION)."
    }

    $adv = Test-GmsPostgresAdvisoryLockActive -Context $Context
    if ($adv.Active) {
        throw "CRITICAL MIGRATION GATE FAILURE: PostgreSQL still holds $($adv.AdvisoryLockCount) active advisory lock(s)."
    }

    $migState = Get-GmsDatabaseMigrationState -Context $Context -ExpectedMigrationChecksums $ExpectedMigrationChecksums
    if (-not $migState.HasTable) {
        throw "CRITICAL MIGRATION GATE FAILURE: _prisma_migrations table missing in database."
    }
    if ($migState.UnfinishedCount -gt 0) {
        throw "CRITICAL MIGRATION GATE FAILURE: Detected $($migState.UnfinishedCount) unfinished migration(s): [$($migState.Unfinished -join ', ')]."
    }
    if ($migState.MissingExpected.Count -gt 0) {
        throw "CRITICAL MIGRATION GATE FAILURE: Missing expected migration(s): [$($migState.MissingExpected -join ', ')]."
    }
    if ($migState.UnexpectedApplied.Count -gt 0) {
        throw "CRITICAL MIGRATION GATE FAILURE: Unexpected forward migration(s) found in DB: [$($migState.UnexpectedApplied -join ', ')]."
    }
    if ($migState.ChecksumMismatches.Count -gt 0) {
        throw "CRITICAL MIGRATION GATE FAILURE: Migration checksum mismatch(es): [$($migState.ChecksumMismatches -join '; ')]."
    }
    if ($migState.AppliedCount -le 0) {
        throw "CRITICAL MIGRATION GATE FAILURE: Applied migration count is 0."
    }

    if ($VerifyCoreTablesAndConstraints) {
        $coreTables = @(
            'User', 'Transaction', 'WeighbridgeRecord', 'WarehouseProcess', 'QcVehicleCheck',
            'IncomingMaterialCheck', 'Attachment', 'FraudCheck', 'ActivityLog', 'AppSetting',
            'Announcement', 'SystemIssue', 'TransactionCorrection', 'TransactionCorrectionItem',
            'TransactionStatusHistory', 'UserWarehouseAccess', '_prisma_migrations'
        )
        $listSql = ($coreTables | ForEach-Object { "'$_'" }) -join ','
        $tblCheckSql = @"
SELECT expected_tbl
FROM unnest(ARRAY[$listSql]) AS expected_tbl
WHERE to_regclass('public."' || expected_tbl || '"') IS NULL;
"@
        $tblRes = Invoke-GmsPostgresQueryInternal -Context $Context -Sql $tblCheckSql
        if ($tblRes.ExitCode -ne 0) {
            throw "CRITICAL MIGRATION GATE FAILURE: Failed verifying schema tables: $($tblRes.Stderr)"
        }
        $missingTbls = @($tblRes.Stdout -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($missingTbls.Count -gt 0) {
            throw "CRITICAL MIGRATION GATE FAILURE: Missing required schema table(s): [$($missingTbls -join ', ')]."
        }

        $orphanSql = @"
SELECT COALESCE((
  (SELECT COUNT(*) FROM "WeighbridgeRecord" w LEFT JOIN "Transaction" t ON w."transactionId" = t.id WHERE t.id IS NULL) +
  (SELECT COUNT(*) FROM "WarehouseProcess" wp LEFT JOIN "Transaction" t ON wp."transactionId" = t.id WHERE t.id IS NULL) +
  (SELECT COUNT(*) FROM "QcVehicleCheck" qc LEFT JOIN "Transaction" t ON qc."transactionId" = t.id WHERE t.id IS NULL) +
  (SELECT COUNT(*) FROM "IncomingMaterialCheck" inc LEFT JOIN "Transaction" t ON inc."transactionId" = t.id WHERE t.id IS NULL) +
  (SELECT COUNT(*) FROM "Attachment" a LEFT JOIN "Transaction" t ON a."transactionId" = t.id WHERE t.id IS NULL) +
  (SELECT COUNT(*) FROM "TransactionStatusHistory" h LEFT JOIN "Transaction" t ON h."transactionId" = t.id WHERE t.id IS NULL) +
  (SELECT COUNT(*) FROM "UserWarehouseAccess" uwa LEFT JOIN "User" u ON uwa."userId" = u.id WHERE u.id IS NULL) +
  (SELECT COUNT(*) FROM "Transaction" t LEFT JOIN "User" u ON t."createdById" = u.id WHERE t."createdById" IS NOT NULL AND u.id IS NULL)
), 0);
"@
        $orpRes = Invoke-GmsPostgresQueryInternal -Context $Context -Sql $orphanSql
        if ($orpRes.ExitCode -ne 0) {
            throw "CRITICAL MIGRATION GATE FAILURE: Referential integrity query failed: $($orpRes.Stderr)"
        }
        $orphanCnt = 0
        [void][int]::TryParse($orpRes.Stdout.Trim(), [ref]$orphanCnt)
        if ($orphanCnt -gt 0) {
            throw "CRITICAL MIGRATION GATE FAILURE: Detected $orphanCnt referential integrity orphan row(s)."
        }

        $pkCheckSql = @"
SELECT COUNT(*) FROM pg_constraint con
JOIN pg_class rel ON rel.oid = con.conrelid
JOIN pg_namespace nsp ON nsp.oid = rel.relnamespace
WHERE nsp.nspname = 'public' AND rel.relname IN ($listSql) AND con.contype = 'p';
"@
        $pkRes = Invoke-GmsPostgresQueryInternal -Context $Context -Sql $pkCheckSql
        if ($pkRes.ExitCode -ne 0) {
            throw "CRITICAL MIGRATION GATE FAILURE: Failed verifying primary key constraints: $($pkRes.Stderr)"
        }
        $pkCnt = 0
        [void][int]::TryParse($pkRes.Stdout.Trim(), [ref]$pkCnt)
        if ($pkCnt -lt $coreTables.Count) {
            throw "CRITICAL MIGRATION GATE FAILURE: Expected >= $($coreTables.Count) primary key constraints across core tables, found $pkCnt."
        }

        # Verify critical physical columns, types, FKs, and unique indexes
        $colCheckSql = @"
WITH expected(tbl, col, dt_pattern) AS (
  VALUES
    ('User', 'id', 'text|character varying|uuid'),
    ('User', 'username', 'text|character varying'),
    ('User', 'password', 'text|character varying'),
    ('User', 'role', 'USER-DEFINED|text|character varying'),
    ('User', 'isActive', 'boolean'),
    ('Transaction', 'id', 'text|character varying|uuid'),
    ('Transaction', 'transactionNumber', 'text|character varying'),
    ('Transaction', 'status', 'USER-DEFINED|text|character varying'),
    ('Transaction', 'grossWeight', 'double precision|numeric|real'),
    ('Transaction', 'tareWeight', 'double precision|numeric|real'),
    ('Transaction', 'netWeight', 'double precision|numeric|real'),
    ('Transaction', 'isVoided', 'boolean'),
    ('Transaction', 'updatedAt', 'timestamp'),
    ('WeighbridgeRecord', 'id', 'text|character varying|uuid'),
    ('WeighbridgeRecord', 'transactionId', 'text|character varying|uuid'),
    ('WeighbridgeRecord', 'weight', 'double precision|numeric|real'),
    ('WeighbridgeRecord', 'type', 'USER-DEFINED|text|character varying'),
    ('Attachment', 'id', 'text|character varying|uuid'),
    ('Attachment', 'transactionId', 'text|character varying|uuid'),
    ('Attachment', 'size', 'integer|bigint'),
    ('Attachment', 'filePath', 'text|character varying'),
    ('ActivityLog', 'id', 'text|character varying|uuid'),
    ('ActivityLog', 'action', 'text|character varying'),
    ('ActivityLog', 'createdAt', 'timestamp'),
    ('AppSetting', 'key', 'text|character varying'),
    ('AppSetting', 'value', 'text|character varying')
)
SELECT e.tbl || '.' || e.col || ':' || COALESCE(c.data_type, 'MISSING')
FROM expected e
LEFT JOIN information_schema.columns c
  ON c.table_schema = 'public' AND c.table_name = e.tbl AND c.column_name = e.col
WHERE c.column_name IS NULL OR c.data_type !~* ('^(' || e.dt_pattern || ')');
"@
        $colRes = Invoke-GmsPostgresQueryInternal -Context $Context -Sql $colCheckSql
        if ($colRes.ExitCode -ne 0) {
            throw "CRITICAL MIGRATION GATE FAILURE: Failed verifying schema columns and types: $($colRes.Stderr)"
        }
        $badCols = @($colRes.Stdout -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($badCols.Count -gt 0) {
            throw "CRITICAL MIGRATION GATE FAILURE: Required column/type mismatch(es): [$($badCols -join ', ')]."
        }

        $fkCheckSql = @"
SELECT req_tbl
FROM unnest(ARRAY['WeighbridgeRecord','WarehouseProcess','QcVehicleCheck','IncomingMaterialCheck','Attachment','TransactionStatusHistory','UserWarehouseAccess']) AS req_tbl
WHERE NOT EXISTS (
  SELECT 1 FROM pg_constraint con
  JOIN pg_class rel ON rel.oid = con.conrelid
  JOIN pg_namespace nsp ON nsp.oid = rel.relnamespace
  WHERE nsp.nspname = 'public' AND rel.relname = req_tbl AND con.contype = 'f'
);
"@
        $fkRes = Invoke-GmsPostgresQueryInternal -Context $Context -Sql $fkCheckSql
        if ($fkRes.ExitCode -ne 0) {
            throw "CRITICAL MIGRATION GATE FAILURE: Failed verifying foreign keys: $($fkRes.Stderr)"
        }
        $missingFks = @($fkRes.Stdout -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($missingFks.Count -gt 0) {
            throw "CRITICAL MIGRATION GATE FAILURE: Missing foreign key constraint(s) on table(s): [$($missingFks -join ', ')]."
        }

        $idxCheckSql = @"
SELECT req_idx_tbl
FROM unnest(ARRAY['User','Transaction','AppSetting']) AS req_idx_tbl
WHERE NOT EXISTS (
  SELECT 1 FROM pg_index idx
  JOIN pg_class rel ON rel.oid = idx.indrelid
  JOIN pg_namespace nsp ON nsp.oid = rel.relnamespace
  WHERE nsp.nspname = 'public' AND rel.relname = req_idx_tbl AND idx.indisunique AND NOT idx.indisprimary
);
"@
        $idxRes = Invoke-GmsPostgresQueryInternal -Context $Context -Sql $idxCheckSql
        if ($idxRes.ExitCode -ne 0) {
            throw "CRITICAL MIGRATION GATE FAILURE: Failed verifying unique indexes: $($idxRes.Stderr)"
        }
        $missingIdx = @($idxRes.Stdout -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($missingIdx.Count -gt 0) {
            throw "CRITICAL MIGRATION GATE FAILURE: Missing unique index(es) on table(s): [$($missingIdx -join ', ')]."
        }
    }

    if ($RequireDatabaseRoleGrants) {
        $dot = if ($Context.ContainsKey('DotEnvMap') -and $null -ne $Context['DotEnvMap']) { $Context['DotEnvMap'] } else { @{} }
        $appUser = if ($dot.Contains('GMS_APP_USER') -and -not [string]::IsNullOrWhiteSpace([string]$dot['GMS_APP_USER'])) { [string]$dot['GMS_APP_USER'] } else { 'gms_app' }
        $ownerUser = if ($dot.Contains('GMS_OWNER_USER') -and -not [string]::IsNullOrWhiteSpace([string]$dot['GMS_OWNER_USER'])) { [string]$dot['GMS_OWNER_USER'] } else { 'gms_owner' }
        $bkpUser = if ($dot.Contains('GMS_BACKUP_USER') -and -not [string]::IsNullOrWhiteSpace([string]$dot['GMS_BACKUP_USER'])) { [string]$dot['GMS_BACKUP_USER'] } else { 'gms_backup' }
        $privSql = @"
SELECT
  (SELECT COUNT(*) FROM pg_roles WHERE rolname IN ('$appUser','$ownerUser','$bkpUser') AND NOT rolsuper AND rolcanlogin) || '|' ||
  has_table_privilege('$appUser', 'public."Transaction"', 'SELECT')::text || '|' ||
  has_table_privilege('$appUser', 'public."Transaction"', 'INSERT')::text || '|' ||
  has_table_privilege('$appUser', 'public."Transaction"', 'UPDATE')::text || '|' ||
  has_table_privilege('$bkpUser', 'public."Transaction"', 'SELECT')::text;
"@
        $privRes = Invoke-GmsPostgresQueryInternal -Context $Context -Sql $privSql
        if ($privRes.ExitCode -ne 0) {
            throw "CRITICAL MIGRATION GATE FAILURE: Database role grant check failed: $($privRes.Stderr)"
        }
        $pParts = $privRes.Stdout.Trim().Split('|')
        if ($pParts.Count -lt 5 -or [int]$pParts[0] -lt 3 -or $pParts[1] -notmatch '^(t|true)$' -or $pParts[2] -notmatch '^(t|true)$' -or $pParts[3] -notmatch '^(t|true)$' -or $pParts[4] -notmatch '^(t|true)$') {
            throw "CRITICAL MIGRATION GATE FAILURE: Database least-privilege roles or table grants incomplete (raw=$($privRes.Stdout.Trim()))."
        }
    }

    if ($RunMigratorInvariantScripts) {
        $useComposeMig = ($Context.ContainsKey('RuntimeMode') -and $Context['RuntimeMode'] -eq 'Compose' -and (Get-Command Invoke-GmsComposeMigrator -ErrorAction SilentlyContinue))
        $invOut = if ($useComposeMig) {
            Invoke-GmsComposeMigrator -Context $Context -CommandArgs @('node', 'scripts/verify-migration-invariants.js')
        } else {
            Invoke-GmsDockerCliMigrator -Context $Context -CommandArgs @('node', 'scripts/verify-migration-invariants.js')
        }
        if ($LASTEXITCODE -ne 0) {
            throw "CRITICAL MIGRATION GATE FAILURE: verify-migration-invariants.js failed (Exit=$LASTEXITCODE): $($invOut | Out-String)"
        }
        $audOut = if ($useComposeMig) {
            Invoke-GmsComposeMigrator -Context $Context -CommandArgs @('node', 'scripts/enforce-audit-immutability.js')
        } else {
            Invoke-GmsDockerCliMigrator -Context $Context -CommandArgs @('node', 'scripts/enforce-audit-immutability.js')
        }
        if ($LASTEXITCODE -ne 0) {
            throw "CRITICAL MIGRATION GATE FAILURE: enforce-audit-immutability.js failed (Exit=$LASTEXITCODE): $($audOut | Out-String)"
        }
    }

    $migState['VerificationSource'] = $verificationSource
    return $migState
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
        [Parameter(Mandatory = $false)][string]$EnvFilePath = '',
        [Parameter(Mandatory = $false)][int]$HealthTimeoutSec = 0
    )
    $Spec = $Context['Spec']
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }
    $svc = $Spec['services'][$ServiceName]
    $cname = [string]$svc['containerName']
    $nets = @($svc['networks'])
    $primaryNetKey = [string]$nets[0]
    $gitSha = if ($Context.ContainsKey('GitSha')) { [string]$Context['GitSha'] } else { '' }
    $origRestartPolicy = if ($svc.Contains('restartPolicy') -and $svc['restartPolicy']) { [string]$svc['restartPolicy'] } else { 'unless-stopped' }

    # P0-09: Verify replacement arguments and image BEFORE altering existing container!
    $createArgs = New-GmsDockerContainerArgs `
        -Spec $Spec `
        -ServiceName $ServiceName `
        -ImageRef $ImageRef `
        -PrimaryNetworkKey $primaryNetKey `
        -EnvFilePath $EnvFilePath `
        -GitSha $gitSha

    $imgCheck = Invoke-GmsDockerCliRaw -Args @('image', 'inspect', $ImageRef) -DockerExecutor $DockerExecutor -SuppressStderr
    if ($LASTEXITCODE -ne 0) {
        throw "Replacement aborted before touching '$cname': target image '$ImageRef' not present locally ($($imgCheck | Out-String))."
    }

    $stagedPrevName = ''
    $existing = (Invoke-GmsDockerCliRaw -Args @('ps', '-a', '-q', '-f', "name=^/${cname}$") -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
    if (-not [string]::IsNullOrWhiteSpace($existing)) {
        [void](Assert-GmsContainerOwnership -Context $Context -ContainerName $cname)
        $stagedPrevName = "${cname}-prev-$([System.Guid]::NewGuid().ToString('N').Substring(0, 6))"
        [void](Invoke-GmsDockerCliRaw -Args @('update', '--restart=no', $cname) -DockerExecutor $DockerExecutor -SuppressStderr)
        [void](Invoke-GmsDockerCliRaw -Args @('stop', '-t', '15', $cname) -DockerExecutor $DockerExecutor -SuppressStderr)
        $renOut = Invoke-GmsDockerCliRaw -Args @('rename', $cname, $stagedPrevName) -DockerExecutor $DockerExecutor
        if ($LASTEXITCODE -ne 0) {
            throw "Failed staging fallback rename '$cname' -> '$stagedPrevName': $($renOut | Out-String)"
        }
    }

    $newStartedHealthy = $false
    try {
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

        if ($HealthTimeoutSec -gt 0) {
            [void](Wait-GmsDockerCliContainerHealthy -ContainerName $cname -TimeoutSeconds $HealthTimeoutSec -AllowRunningWithoutHealthcheck:($ServiceName -ne 'backend') -DockerExecutor $DockerExecutor)
        }
        $newStartedHealthy = $true
        return $true
    } finally {
        if ($stagedPrevName) {
            if ($newStartedHealthy) {
                [void](Invoke-GmsDockerCliRaw -Args @('rm', '-f', $stagedPrevName) -DockerExecutor $DockerExecutor -SuppressStderr)
            } else {
                # Deterministic rollback to stopped previous container if create/connect/start/health failed!
                Write-Host "  [WARN] Replacement '$cname' failed; restoring fallback container '$stagedPrevName'..." -ForegroundColor Yellow
                [void](Invoke-GmsDockerCliRaw -Args @('rm', '-f', $cname) -DockerExecutor $DockerExecutor -SuppressStderr)
                [void](Invoke-GmsDockerCliRaw -Args @('rename', $stagedPrevName, $cname) -DockerExecutor $DockerExecutor -SuppressStderr)
                [void](Invoke-GmsDockerCliRaw -Args @('update', "--restart=$origRestartPolicy", $cname) -DockerExecutor $DockerExecutor -SuppressStderr)
                [void](Invoke-GmsDockerCliRaw -Args @('start', $cname) -DockerExecutor $DockerExecutor -SuppressStderr)
            }
        }
    }
}

function Deploy-GmsDockerCliServices {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context
    )
    $Spec = $Context['Spec']
    $WorkspaceRoot = [string]$Context['WorkspaceRoot']
    $EffectiveStateRoot = if ($Context.ContainsKey('StateRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Context['StateRoot'])) {
        [string]$Context['StateRoot']
    } elseif ($Spec -and $Spec.Contains('stateRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Spec['stateRoot'])) {
        [string]$Spec['stateRoot']
    } else {
        $WorkspaceRoot
    }
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }

    $BackendImage = if ($Context.ContainsKey('BackendImage') -and $Context['BackendImage']) { [string]$Context['BackendImage'] } else { [string]$env:BACKEND_IMAGE }
    $FrontendImage = if ($Context.ContainsKey('FrontendImage') -and $Context['FrontendImage']) { [string]$Context['FrontendImage'] } else { [string]$env:FRONTEND_IMAGE }
    if ([string]::IsNullOrWhiteSpace($BackendImage) -or [string]::IsNullOrWhiteSpace($FrontendImage)) {
        throw "BackendImage and FrontendImage are required for DockerCli service deployment."
    }
    $Context['BackendImage'] = $BackendImage
    $Context['FrontendImage'] = $FrontendImage

    [void](Ensure-GmsDockerNetworks -Context $Context -NetworkKeys @('db-net'))
    [void](Assert-GmsDockerCliPreMutationReady -Context $Context -CheckImages)

    # CRITICAL POSTGRES PROTECTION: Existing running postgres container & volume are NEVER removed/recreated.
    $pgState = Assert-GmsPostgresProtected -Spec $Spec -DockerExecutor $DockerExecutor
    $pgName = [string]$Spec['services']['postgres']['containerName']
    if (-not $pgState.Present) {
        $allowCreatePg = [bool]($Context.ContainsKey('AllowCreateMissingPostgres') -and $Context['AllowCreateMissingPostgres'])
        if (-not $allowCreatePg) {
            throw "CRITICAL POSTGRES PROTECTION: Container '$pgName' is missing. Implicit creation of database container is disabled during normal deployment."
        }
        $pgEnvMap = Build-GmsServiceEnvironmentMap -Context $Context -ServiceName 'postgres'
        $tmpPgEnv = Write-GmsTransientEnvFile -WorkspaceRoot $EffectiveStateRoot -EnvMap $pgEnvMap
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

    # Deploy backend (with transient ACL-protected env-file & staged fallback container)
    $beEnvMap = Build-GmsServiceEnvironmentMap -Context $Context -ServiceName 'backend'
    $tmpBeEnv = Write-GmsTransientEnvFile -WorkspaceRoot $EffectiveStateRoot -EnvMap $beEnvMap
    $beName = [string]$Spec['services']['backend']['containerName']
    try {
        [void](Recreate-GmsDockerCliServiceContainer -Context $Context -ServiceName 'backend' -ImageRef $BackendImage -EnvFilePath $tmpBeEnv -HealthTimeoutSec 120)
    } finally {
        Remove-Item -LiteralPath $tmpBeEnv -Force -ErrorAction SilentlyContinue
    }

    # Deploy frontend (staged fallback container; zero host port when Nginx owns 8080/443)
    [void](Recreate-GmsDockerCliServiceContainer -Context $Context -ServiceName 'frontend' -ImageRef $FrontendImage -HealthTimeoutSec 60)

    # Preserve or deploy nginx-proxy cleanly
    if ([bool]$Spec['gateway']['requireNginx'] -and $Spec['services'].Contains('nginx-proxy')) {
        $ngSpec = $Spec['services']['nginx-proxy']
        $ngName = [string]$ngSpec['containerName']
        $preserveNginx = ($Spec['gateway'].Contains('preserveExistingNginx') -and [bool]$Spec['gateway']['preserveExistingNginx']) -or ($ngSpec.Contains('preserveExisting') -and [bool]$ngSpec['preserveExisting'])
        $ngId = (Invoke-GmsDockerCliRaw -Args @('ps', '-a', '-q', '-f', "name=^/${ngName}$") -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
        if ($preserveNginx) {
            if ([string]::IsNullOrWhiteSpace($ngId)) {
                throw "CRITICAL GATEWAY VIOLATION (P0-01): preserveExistingNginx=true, but Nginx container '$ngName' does not exist."
            }
            $ngStatus = (Invoke-GmsDockerCliRaw -Args @('inspect', '--format', '{{.State.Status}}', $ngName) -DockerExecutor $DockerExecutor -SuppressStderr | Out-String).Trim()
            if ($ngStatus -ne 'running') {
                Write-Host "[GMS DockerCli] Starting preserved existing Nginx container '$ngName'..." -ForegroundColor Cyan
                $sOut = Invoke-GmsDockerCliRaw -Args @('start', $ngName) -DockerExecutor $DockerExecutor
                if ($LASTEXITCODE -ne 0) { throw "Failed starting preserved Nginx '$ngName': $($sOut | Out-String)" }
            }
            [void](Wait-GmsDockerCliContainerHealthy -ContainerName $ngName -TimeoutSeconds 45 -AllowRunningWithoutHealthcheck -DockerExecutor $DockerExecutor)
            Write-Host "[GMS DockerCli] Reloading preserved Nginx '$ngName' for updated upstream DNS..." -ForegroundColor Cyan
            $reloadOut = Invoke-GmsDockerCliRaw -Args @('exec', $ngName, 'nginx', '-s', 'reload') -DockerExecutor $DockerExecutor
            if ($LASTEXITCODE -ne 0) {
                throw "Failed controlled nginx -s reload on preserved Nginx '$ngName': $($reloadOut | Out-String)"
            }
        } else {
            $ngImg = if ($env:NGINX_IMAGE) { [string]$env:NGINX_IMAGE } else { [string]$ngSpec['image'] }
            [void](Recreate-GmsDockerCliServiceContainer -Context $Context -ServiceName 'nginx-proxy' -ImageRef $ngImg -HealthTimeoutSec 60)
        }
    }

    # Verify backend & postgres remain unexposed on host and bidirectional mounts remain intact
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

    # Verify Nginx DNS resolution & upstream connectivity AFTER container replacement!
    $gatewayMode = [string]$Spec['gateway']['mode']
    if ($RequireNginx -and $Spec['services'].Contains('nginx-proxy')) {
        $ngName = [string]$Spec['services']['nginx-proxy']['containerName']
        [void](Wait-GmsDockerCliContainerHealthy -ContainerName $ngName -TimeoutSeconds 45 -AllowRunningWithoutHealthcheck -DockerExecutor $DockerExecutor)
        $dnsOut = Invoke-GmsDockerCliRaw -Args @('exec', $ngName, 'sh', '-c', 'getent hosts backend >/dev/null 2>&1 && getent hosts frontend >/dev/null 2>&1 && wget -qO- http://backend:3001/api/health >/dev/null && wget -qO- http://frontend:80/ >/dev/null') -DockerExecutor $DockerExecutor
        if ($LASTEXITCODE -ne 0) {
            throw "CRITICAL PROXY DNS/UPSTREAM ERROR: '$ngName' failed internal resolution or reachability to backend:3001/frontend:80: $($dnsOut | Out-String)"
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
            # Verify HTTP gateway port (default 8080) endpoints (/health if Nginx gateway, /, /api/health)
            $pathsToCheck = if ($RequireNginx) { @('/health', '/', '/api/health') } else { @('/', '/api/health') }
            foreach ($p in $pathsToCheck) {
                $url = "http://127.0.0.1:${httpPort}${p}"
                try {
                    $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 10
                    if ([int]$resp.StatusCode -ne 200) { throw "HTTP $url returned $($resp.StatusCode)" }
                } catch {
                    throw "HTTP gateway probe '$url' failed: $($_.Exception.Message)"
                }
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

function Invoke-GmsRecoverySmokeAuthBootstrap {
    <#
    .SYNOPSIS
        Obtains an official recovery smoke access token from the immutable previous release
        backend image inside an isolated, db-net-only, non-exposed ephemeral container
        without mounting /app/maintenance or weakening operational maintenance protection.
    #>
    param(
        [Parameter(Mandatory = $true)][hashtable]$Context,
        [Parameter(Mandatory = $true)][string]$BackendImageRef,
        [Parameter(Mandatory = $true)][string]$SmokeOperatorUser,
        [Parameter(Mandatory = $true)][string]$SmokeOperatorPassword,
        [Parameter(Mandatory = $false)][int]$StartupTimeoutSeconds = 45
    )

    $Spec = $Context['Spec']
    $WorkspaceRoot = [string]$Context['WorkspaceRoot']
    $EffectiveStateRoot = if ($Context.ContainsKey('StateRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Context['StateRoot'])) {
        [string]$Context['StateRoot']
    } elseif ($Spec -and $Spec.Contains('stateRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Spec['stateRoot'])) {
        [string]$Spec['stateRoot']
    } else {
        $WorkspaceRoot
    }
    $DockerExecutor = if ($Context.ContainsKey('DockerExecutor')) { $Context['DockerExecutor'] } else { $null }
    $maintDir = Get-GmsLockDirectory -WorkspaceRoot $EffectiveStateRoot
    $maintActive = Join-Path -Path $maintDir -ChildPath 'active'
    $maintFlag = Join-Path -Path $EffectiveStateRoot -ChildPath 'maintenance.flag'

    if (-not ((Test-Path -LiteralPath $maintActive) -or (Test-Path -LiteralPath $maintFlag))) {
        throw "CRITICAL SECURITY VIOLATION: Recovery auth bootstrap is strictly prohibited when operational maintenance freeze is not active."
    }
    if ([string]::IsNullOrWhiteSpace($SmokeOperatorUser) -or [string]::IsNullOrWhiteSpace($SmokeOperatorPassword)) {
        throw "CRITICAL AUTH BOOTSTRAP FAILURE: Explicit non-empty SMOKE_OPERATOR_USER and SMOKE_OPERATOR_PASSWORD are required."
    }
    if ([string]::IsNullOrWhiteSpace($BackendImageRef)) {
        throw "CRITICAL AUTH BOOTSTRAP FAILURE: Previous stable BackendImageRef is required."
    }

    $imgCheck = Invoke-GmsDockerCliResult -DockerArgs @('image', 'inspect', '--format', '{{.Id}}', $BackendImageRef) -DockerExecutor $DockerExecutor -TimeoutMs 15000
    if ($imgCheck.ExitCode -ne 0 -or $imgCheck.Stdout.Trim() -notmatch '^sha256:[a-fA-F0-9]{64}$') {
        throw "CRITICAL AUTH BOOTSTRAP FAILURE: Verified immutable backend image '$BackendImageRef' is missing locally."
    }

    [void](Ensure-GmsDockerNetworks -Context $Context -NetworkKeys @('db-net'))

    $beSvc = $Spec['services']['backend']
    $beBaseName = [string]$beSvc['containerName']
    $dbNetName = [string]$Spec['networks']['db-net']['name']
    $authContainerName = "$beBaseName-recovery-auth-$([System.Guid]::NewGuid().ToString('N').Substring(0, 8))"

    $envMap = Build-GmsServiceEnvironmentMap -Context $Context -ServiceName 'backend'
    $envMap['UPLOAD_DIR'] = '/tmp'
    $tmpEnvFile = Write-GmsTransientEnvFile -WorkspaceRoot $EffectiveStateRoot -EnvMap $envMap

    $dockerExec = if (-not [string]::IsNullOrWhiteSpace($script:VerifiedDockerBinary)) { $script:VerifiedDockerBinary } else { 'docker' }

    try {
        $runArgs = New-Object System.Collections.Generic.List[string]
        $runArgs.Add('run')
        $runArgs.Add('-d')
        $runArgs.Add('--pull=never')
        $runArgs.Add('--name'); $runArgs.Add($authContainerName)
        $runArgs.Add('--network'); $runArgs.Add($dbNetName)
        $runArgs.Add('--restart'); $runArgs.Add('no')
        if ($beSvc.Contains('user') -and -not [string]::IsNullOrWhiteSpace([string]$beSvc['user'])) {
            $runArgs.Add('--user'); $runArgs.Add([string]$beSvc['user'])
        }
        if ($beSvc.Contains('securityOpt') -and $beSvc['securityOpt']) {
            foreach ($so in $beSvc['securityOpt']) { $runArgs.Add('--security-opt'); $runArgs.Add([string]$so) }
        }
        if ($beSvc.Contains('capDrop') -and $beSvc['capDrop']) {
            foreach ($cd in $beSvc['capDrop']) { $runArgs.Add('--cap-drop'); $runArgs.Add([string]$cd) }
        }
        $runArgs.Add('--env-file'); $runArgs.Add($tmpEnvFile)
        $runArgs.Add('--label'); $runArgs.Add('com.gms.managed=true')
        $runArgs.Add('--label'); $runArgs.Add('com.gms.service=recovery-auth')
        $runArgs.Add('--label'); $runArgs.Add("com.gms.project=$([string]$Spec['projectName'])")
        $runArgs.Add('--label'); $runArgs.Add('com.gms.runtimeMode=DockerCli')
        if ($beSvc.Contains('labels') -and $beSvc['labels']) {
            foreach ($lk in $beSvc['labels'].Keys) {
                $runArgs.Add('--label'); $runArgs.Add("$lk=$($beSvc['labels'][$lk])")
            }
        }
        $runArgs.Add($BackendImageRef)
        if ($beSvc.Contains('command') -and $beSvc['command']) {
            foreach ($cmdArg in @($beSvc['command'])) { $runArgs.Add([string]$cmdArg) }
        }

        $launchRes = Invoke-GmsDockerCliResult -DockerArgs $runArgs.ToArray() -DockerExecutor $DockerExecutor -TimeoutMs 30000
        if ($launchRes.ExitCode -ne 0) {
            throw "Failed starting isolated recovery auth container '$authContainerName': $(ConvertTo-GmsRedactedDiagnostic -Text $launchRes.Stderr)"
        }

        $deadline = (Get-Date).AddSeconds($StartupTimeoutSeconds)
        [bool]$listenerReady = $false
        while ((Get-Date) -lt $deadline) {
            $stateRes = Invoke-GmsDockerCliResult -DockerArgs @('inspect', '--format', '{{.State.Status}}', $authContainerName) -DockerExecutor $DockerExecutor -TimeoutMs 10000
            $cState = $stateRes.Stdout.Trim()
            if ($cState -in @('exited', 'dead')) {
                $logTail = (Invoke-GmsDockerCliResult -DockerArgs @('logs', '--tail', '25', $authContainerName) -DockerExecutor $DockerExecutor -TimeoutMs 10000)
                throw "Isolated recovery auth container terminated prematurely (state=$cState): $(ConvertTo-GmsRedactedDiagnostic -Text ($logTail.Stdout + "`n" + $logTail.Stderr))"
            }
            $probeRes = Invoke-GmsDockerCliResult -DockerArgs @(
                'exec', $authContainerName, 'node', '-e',
                "require('http').get('http://127.0.0.1:3001/api/health/liveness',(r)=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))"
            ) -DockerExecutor $DockerExecutor -TimeoutMs 5000
            if ($probeRes.ExitCode -eq 0) {
                $listenerReady = $true
                break
            }
            Start-Sleep -Milliseconds 750
        }
        if (-not $listenerReady) {
            throw "Isolated recovery auth container '$authContainerName' failed to become ready within ${StartupTimeoutSeconds}s."
        }

        $loginJs = "let b='';process.stdin.setEncoding('utf8');process.stdin.on('data',c=>b+=c);process.stdin.on('end',()=>{const h=require('http');const q=h.request({hostname:'127.0.0.1',port:3001,path:'/api/auth/login',method:'POST',headers:{'Content-Type':'application/json','Content-Length':Buffer.byteLength(b)}},(r)=>{let o='';r.setEncoding('utf8');r.on('data',d=>o+=d);r.on('end',()=>{if(r.statusCode!==200){let code='';try{const e=JSON.parse(o);code=e&&e.code?String(e.code):'';}catch{}process.stderr.write('RECOVERY_AUTH_HTTP_'+r.statusCode+(code?':'+code:''));process.exit(2);}try{const j=JSON.parse(o);const t=j&&j.data&&j.data.accessToken;const role=j&&j.data&&j.data.user&&j.data.user.role;if(!j.success||typeof t!=='string'||!t){process.stderr.write('RECOVERY_AUTH_INVALID_RESPONSE');process.exit(3);}process.stdout.write(JSON.stringify({accessToken:t,role:role||''}));process.exit(0);}catch(e){process.stderr.write('RECOVERY_AUTH_PARSE_ERR');process.exit(4);}});});q.on('error',()=>{process.stderr.write('RECOVERY_AUTH_CONN_ERR');process.exit(5);});q.write(b);q.end();});"
        $loginPayload = (@{ identifier = $SmokeOperatorUser.Trim(); password = $SmokeOperatorPassword } | ConvertTo-Json -Compress) + "`n"

        $authRes = Invoke-GmsNativeProcess -FilePath $dockerExec -ArgumentList @('exec', '-i', $authContainerName, 'node', '-e', $loginJs) -StandardInput $loginPayload -TimeoutMs 25000 -RequireCompleteStandardInput
        if ($authRes.ExitCode -ne 0 -or -not [string]::IsNullOrWhiteSpace($authRes.StdinError)) {
            throw "Official recovery login against isolated 8050dc6 auth container failed (Exit=$($authRes.ExitCode)): $(ConvertTo-GmsRedactedDiagnostic -Text $authRes.Stderr)"
        }

        $authOut = $authRes.Stdout.Trim() | ConvertFrom-Json
        $tok = if ($authOut -and $authOut.PSObject.Properties['accessToken']) { [string]$authOut.accessToken } else { '' }
        $role = if ($authOut -and $authOut.PSObject.Properties['role']) { [string]$authOut.role } else { '' }
        $jwtCheck = Test-GmsJwtTokenStructure -Token $tok -MinRemainingSeconds 60
        if (-not $jwtCheck.Valid) {
            throw "Recovery auth bootstrap received invalid JWT token ($($jwtCheck.Reason))."
        }

        return [PSCustomObject]@{
            AccessToken   = $tok
            Role          = $role
            ExpiresAtUtc  = $jwtCheck.ExpiresAtUtc
            ContainerName = $authContainerName
        }
    } finally {
        [void](Invoke-GmsDockerCliResult -DockerArgs @('rm', '-f', $authContainerName) -DockerExecutor $DockerExecutor -TimeoutMs 15000)
        if ($tmpEnvFile -and (Test-Path -LiteralPath $tmpEnvFile -PathType Leaf)) {
            Remove-Item -LiteralPath $tmpEnvFile -Force -ErrorAction SilentlyContinue
        }
    }
}

Export-ModuleMember -Function @(
    'Set-GmsVerifiedDockerBinary',
    'ConvertTo-GmsUriComponent',
    'Invoke-GmsDockerCliResult',
    'Invoke-GmsDockerCliRaw',
    'Build-GmsServiceEnvironmentMap',
    'Write-GmsTransientEnvFile',
    'Ensure-GmsDockerNetworks',
    'Assert-GmsContainerOwnership',
    'Assert-GmsDockerCliPreMutationReady',
    'Assert-GmsDockerCliPreflight',
    'Get-GmsDockerCliServiceContainerIds',
    'Stop-GmsDockerCliWriters',
    'New-GmsDockerContainerArgs',
    'Invoke-GmsDockerCliMigrator',
    'Test-GmsPostgresAdvisoryLockActive',
    'Get-GmsMigratorContainerRuntimeState',
    'Wait-GmsDockerCliResilientMigrator',
    'Invoke-GmsDockerCliResilientMigrator',
    'Get-GmsDatabaseMigrationState',
    'Assert-GmsMigrationCompletionGate',
    'Wait-GmsDockerCliContainerHealthy',
    'Recreate-GmsDockerCliServiceContainer',
    'Deploy-GmsDockerCliServices',
    'Test-GmsDockerCliHealth',
    'Invoke-GmsRecoverySmokeAuthBootstrap'
)

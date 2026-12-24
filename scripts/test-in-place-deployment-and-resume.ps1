#Requires -Version 5.1
<#
.SYNOPSIS
    Controlled In-Place Production Deployment, Migration Completion Gate,
    Forward-Resume, 13-Checkpoint Failure Injection, and Exact 637fe02 Baseline Rehearsal.
#>
param(
    [Parameter(Mandatory = $false)]
    [string]$EvidencePath = '',
    [Parameter(Mandatory = $false)]
    [switch]$SkipPartA
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$rdBinDir = 'C:\Program Files\Rancher Desktop\resources\resources\win32\bin'
if (-not (Get-Command docker -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $rdBinDir -PathType Container)) {
    $env:PATH = "$rdBinDir$([System.IO.Path]::PathSeparator)$env:PATH"
}

Import-Module (Join-Path $RepoRoot 'scripts\runtime\Gms.Runtime.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $RepoRoot 'scripts\runtime\Gms.Runtime.DockerCli.psm1') -Force -DisableNameChecking

if ([string]::IsNullOrWhiteSpace($EvidencePath)) {
    $EvidencePath = Join-Path $RepoRoot 'artifacts\local-qualification\in-place-deployment-evidence.json'
}
$evDir = Split-Path -Parent $EvidencePath
if (-not (Test-Path -LiteralPath $evDir -PathType Container)) {
    New-Item -Path $evDir -ItemType Directory -Force | Out-Null
}

# Host & isolation gate
if ($env:COMPUTERNAME -ne 'PLANT03') {
    throw "CRITICAL HOST GUARD: Must run on PLANT03 (detected $($env:COMPUTERNAME))."
}
if (-not [string]::IsNullOrWhiteSpace($env:DOCKER_HOST) -or -not [string]::IsNullOrWhiteSpace($env:DOCKER_CONTEXT)) {
    throw "CRITICAL HOST GUARD: DOCKER_HOST or DOCKER_CONTEXT override detected."
}
$ctxOut = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('context', 'show') -TimeoutMs 10000).Stdout.Trim()
if ($ctxOut -ne 'default') {
    throw "CRITICAL HOST GUARD: Docker context must be 'default' (detected '$ctxOut')."
}

$Pg15Img    = 'postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d'
$NginxImg   = 'nginx@sha256:97d490c12ba55b4946b01546d1c3ed324e8d41ab1c9fcb2a616aa470620e5b46'
$LegacySha  = '8050dc63c1ac0396f872a5ed9632d64198ecb0cc'
$LegacyBeDig  = 'sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c'
$LegacyFeDig  = 'sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525'
$LegacyMigDig = 'sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb'
$LegacyBe     = "ghcr.io/rahmatauliya10/gms-backend@$LegacyBeDig"
$LegacyFe     = "ghcr.io/rahmatauliya10/gms-frontend@$LegacyFeDig"
$LegacyMig    = "ghcr.io/rahmatauliya10/gms-backend-migrator@$LegacyMigDig"

$TargetSha  = 'f56a1dd69571b7ee7adbeccc26b56161acb623d7'
$TargetBeDig  = 'sha256:09a74340329577976572651f6130c31f34c620139f502ce7381aa97e4c6d3243'
$TargetFeDig  = 'sha256:3c511e7d26018044b12867b126f145e677ef8fb25620c1bfd873f90a9003048c'
$TargetMigDig = 'sha256:eda1915f2c4fb921b07c8e1bac5bde53f50173efa4abbb6bd1f176898499fd06'
$TargetBe     = "ghcr.io/rahmatauliya10/gms-backend@$TargetBeDig"
$TargetFe     = "ghcr.io/rahmatauliya10/gms-frontend@$TargetFeDig"
$TargetMig    = "ghcr.io/rahmatauliya10/gms-backend-migrator@$TargetMigDig"

$Prod637Sha = '637fe0251430ee40a056cf7dc3f00078c71a4c40'
$Prod637BeDig  = 'sha256:2fbcb98b5ee705cbd8172e56f97604d52bccaa36ec1e1b3a73f2d1bb307775dd'
$Prod637FeDig  = 'sha256:86e3cd916e26912e7ad4a58fa21d0e20d86f11cb6b69101b83dbdfbad77f9bd6'
$Prod637MigDig = 'sha256:10579c0fae26d417b02d56f234fdeb6b16a5062144c700015adb7baf89f89458'
$Prod637Be     = "ghcr.io/rahmatauliya10/gms-backend@$Prod637BeDig"
$Prod637Fe     = "ghcr.io/rahmatauliya10/gms-frontend@$Prod637FeDig"
$Prod637Mig    = "ghcr.io/rahmatauliya10/gms-backend-migrator@$Prod637MigDig"

foreach ($imgRef in @($Pg15Img, $NginxImg, $LegacyBe, $LegacyFe, $LegacyMig, $TargetBe, $TargetFe, $TargetMig, $Prod637Be, $Prod637Fe, $Prod637Mig)) {
    $ins = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('image', 'inspect', '--format', '{{.Id}}', $imgRef) -TimeoutMs 10000
    if ($ins.ExitCode -ne 0) {
        throw "Missing required local image digest (no auto-pull permitted): $imgRef"
    }
}

$RunId = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$StgRoot = Join-Path ([System.IO.Path]::GetTempPath()) "gms_inplace_$RunId"
$ReleaseWs = Join-Path $StgRoot "release_ws"
$StgProj = "gms_inp_$RunId"
$DbNet = "${StgProj}_db-net"
$ProxyNet = "${StgProj}_proxy-net"
$PgVol = "${StgProj}_pgdata"
$AuditVol = "${StgProj}_audit_logs"
$PgContainer = "${StgProj}-postgres"
$BeContainer = "${StgProj}-backend"
$FeContainer = "${StgProj}-frontend"
$MigContainer = "${StgProj}-migrator"
$NginxContainer = "${StgProj}-nginx"
$EnvId = 'GMS-DRILL-INPLACE-01'
$InstallUuid = [Guid]::NewGuid().ToString()

$tcpL = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$tcpL.Start(); $HttpPort = [int]$tcpL.LocalEndpoint.Port; $tcpL.Stop()

$PgUser = 'postgres'
$PgPass = "PgPass_$RunId"
$OwnerPass = "OwnerPass_$RunId"
$AppPass = "AppPass_$RunId"
$BackupPass = "BkpPass_$RunId"
$RestorePass = "RstPass_$RunId"
$JwtAcc = "JwtAcc_${RunId}_32CharsSecretKeyValue01"
$JwtRef = "JwtRef_${RunId}_32CharsSecretKeyValue02"
$BkpSig = "BkpSig_${RunId}_32CharsSecretKeyValue03"
$SecUser = 'sec_inplace'
$SecPass = "SecOp_${RunId}!23"
$StgEnvFile = Join-Path $StgRoot 'backend\.env'
$StgSpecPath = Join-Path $StgRoot 'deploy\runtime\gms-inplace.runtime.json'

$Cases = [System.Collections.Generic.List[object]]::new()
function Add-Case {
    param([string]$Name, [bool]$Passed, [string]$Detail)
    $Cases.Add([PSCustomObject]@{ name = $Name; passed = $Passed; detail = $Detail })
    $tag = if ($Passed) { 'PASS' } else { 'FAIL' }
    Write-Host "  [$tag] $Name :: $Detail" -ForegroundColor $(if ($Passed) { 'Green' } else { 'Red' })
    if (-not $Passed) { throw "Case failed: $Name ($Detail)" }
}

function Exec-Pg {
    param([string]$Sql, [string]$Db = 'gms_inp')
    $r = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $PgContainer, 'psql', '-h', '127.0.0.1', '-U', $PgUser, '-d', $Db, '-t', '-A', '-v', 'ON_ERROR_STOP=1') -StandardInput ($Sql + "`n") -TimeoutMs 30000 -RequireCompleteStandardInput
    if ($r.ExitCode -ne 0) { throw "SQL failed on $PgContainer/$Db`: $($r.Stderr)`n$($r.Stdout)" }
    return $r.Stdout.Trim()
}

$PrevEnv = @{
    GMS_ISOLATED_DRILL_ENVIRONMENT = $env:GMS_ISOLATED_DRILL_ENVIRONMENT
    GMS_RELEASE_COMMIT_SHA         = $env:GMS_RELEASE_COMMIT_SHA
    PROD_API_URL                   = $env:PROD_API_URL
    PROD_FRONTEND_URL              = $env:PROD_FRONTEND_URL
    CORS_ORIGIN                    = $env:CORS_ORIGIN
    SMOKE_ACCESS_TOKEN             = $env:SMOKE_ACCESS_TOKEN
    GMS_FAULT_INJECTION_PHASE      = $env:GMS_FAULT_INJECTION_PHASE
}

function Cleanup-Stack {
    param([string]$Prefix, [string]$Net1, [string]$Net2, [string[]]$Vols)
    $cList = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('ps', '-a', '--filter', "name=$Prefix", '--format', '{{.Names}}') -TimeoutMs 30000
    if ($cList.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($cList.Stdout)) {
        foreach ($cn in ($cList.Stdout -split "`r?`n")) {
            $t = $cn.Trim()
            if ($t) { [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', '-v', $t) -TimeoutMs 30000) }
        }
    }
    foreach ($v in $Vols) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'rm', '-f', $v) -TimeoutMs 30000)
    }
    foreach ($n in @($Net1, $Net2)) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'rm', $n) -TimeoutMs 30000)
    }
}

try {
    foreach ($d in @('backend', 'maintenance', 'uploads', 'backups\local', 'backups\nas', 'deploy\runtime', 'deploy\releases', 'deploy\nginx\conf.d', 'artifacts\release-proof\attestations')) {
        New-Item -Path (Join-Path $StgRoot $d) -ItemType Directory -Force | Out-Null
    }

    # Build .env and runtime spec
    @(
        "PORT=3001"
        "NODE_ENV=production"
        "POSTGRES_USER=$PgUser"
        "POSTGRES_PASSWORD=$PgPass"
        "POSTGRES_DB=gms_inp"
        "GMS_OWNER_USER=gms_owner"
        "GMS_OWNER_PASSWORD=$OwnerPass"
        "GMS_APP_USER=gms_app"
        "GMS_APP_PASSWORD=$AppPass"
        "GMS_BACKUP_USER=gms_backup"
        "GMS_BACKUP_PASSWORD=$BackupPass"
        "GMS_RESTORE_USER=restore_operator"
        "GMS_RESTORE_PASSWORD=$RestorePass"
        "JWT_ACCESS_SECRET=$JwtAcc"
        "JWT_REFRESH_SECRET=$JwtRef"
        "JWT_ACCESS_EXPIRES_IN=15m"
        "JWT_REFRESH_EXPIRES_IN=7d"
        "BACKUP_SIGNATURE_SECRET=$BkpSig"
        "CORS_ORIGIN=http://127.0.0.1:$HttpPort"
        "COOKIE_SECURE=false"
        "SAME_SITE=Lax"
        "UPLOAD_DIR=/app/uploads"
        "LOCAL_BACKUP_DIR=/app/backups/local"
        "OFFSITE_BACKUP_DIR=/app/backups/nas"
        "NAS_MOUNT_PATH=$(Join-Path $StgRoot 'backups\nas')"
        "GMS_ENVIRONMENT_ID=$EnvId"
        "GMS_INSTALLATION_UUID=$InstallUuid"
    ) | Set-Content -Path $StgEnvFile -Encoding UTF8

    $specObj = [ordered]@{
        schemaVersion = '1.0.0'
        environmentId = $EnvId
        projectName = $StgProj
        stateRoot = $StgRoot
        envFile = $StgEnvFile
        gateway = [ordered]@{
            mode = 'nginx-proxy-existing-http-8080'
            httpPort = $HttpPort
            httpsPort = $null
            requireNginx = $true
            preserveExistingNginx = $true
            internalBackendPort = 3001
            exposeBackendPortToHost = $false
            exposePostgresPortToHost = $false
        }
        networks = [ordered]@{
            'db-net' = [ordered]@{ name = $DbNet; driver = 'bridge'; internal = $true }
            'proxy-net' = [ordered]@{ name = $ProxyNet; driver = 'bridge'; internal = $false }
        }
        volumes = [ordered]@{
            pgdata = [ordered]@{ type = 'volume'; source = $PgVol; external = $true; protected = $true }
            audit_logs = [ordered]@{ type = 'volume'; source = $AuditVol; external = $true; protected = $true }
            uploads = [ordered]@{ type = 'bind'; source = (Join-Path $StgRoot 'uploads'); external = $false; protected = $true }
            maintenance = [ordered]@{ type = 'bind'; source = (Join-Path $StgRoot 'maintenance'); external = $false; protected = $true }
            backups_local_backend = [ordered]@{ type = 'bind'; source = (Join-Path $StgRoot 'backups\local'); external = $false; protected = $true }
            backups_local_migrator = [ordered]@{ type = 'bind'; source = (Join-Path $StgRoot 'backups\local'); external = $false; protected = $true }
            backups_nas = [ordered]@{ type = 'bind'; source = (Join-Path $StgRoot 'backups\nas'); external = $false; protected = $true }
            nginx_conf = [ordered]@{ type = 'bind'; source = (Join-Path $StgRoot 'deploy\nginx\conf.d'); external = $false; protected = $false }
        }
        services = [ordered]@{
            postgres = [ordered]@{
                containerName = $PgContainer
                image = $Pg15Img
                networks = @('db-net')
                ports = @()
                mounts = @(@{ volumeKey = 'pgdata'; target = '/var/lib/postgresql/data'; readOnly = $false })
                restartPolicy = 'unless-stopped'
                protected = $true
            }
            migrator = [ordered]@{
                containerName = $MigContainer
                repository = 'ghcr.io/rahmatauliya10/gms-backend-migrator'
                networks = @('db-net')
                ports = @()
                mounts = @(
                    @{ volumeKey = 'uploads'; target = '/app/uploads'; readOnly = $true },
                    @{ volumeKey = 'backups_local_migrator'; target = '/app/backups/local'; readOnly = $false },
                    @{ volumeKey = 'backups_nas'; target = '/app/backups/nas'; readOnly = $false }
                )
                restartPolicy = 'no'
                user = 'node'
                securityOpt = @('no-new-privileges:true')
                capDrop = @('ALL')
                environment = [ordered]@{ NODE_ENV = 'production'; UPLOAD_DIR = '/app/uploads'; LOCAL_BACKUP_DIR = '/app/backups/local'; OFFSITE_BACKUP_DIR = '/app/backups/nas' }
                forbiddenEnvKeys = @('JWT_ACCESS_SECRET', 'JWT_REFRESH_SECRET')
            }
            backend = [ordered]@{
                containerName = $BeContainer
                repository = 'ghcr.io/rahmatauliya10/gms-backend'
                networks = @('proxy-net', 'db-net')
                networkAliases = [ordered]@{ 'proxy-net' = 'backend'; 'db-net' = 'backend' }
                ports = @()
                mounts = @(
                    @{ volumeKey = 'uploads'; target = '/app/uploads'; readOnly = $false },
                    @{ volumeKey = 'maintenance'; target = '/app/maintenance'; readOnly = $false },
                    @{ volumeKey = 'backups_local_backend'; target = '/app/backups/local'; readOnly = $false },
                    @{ volumeKey = 'audit_logs'; target = '/app/logs'; readOnly = $false },
                    @{ volumeKey = 'backups_nas'; target = '/app/backups/nas'; readOnly = $false }
                )
                restartPolicy = 'no'
                user = 'node'
                securityOpt = @('no-new-privileges:true')
                capDrop = @('ALL')
                logging = [ordered]@{ driver = 'json-file'; maxSize = '10m'; maxFile = '3' }
                healthcheck = [ordered]@{
                    test = @('CMD-SHELL', "node -e `"require('http').get('http://127.0.0.1:3001/api/health/liveness',(r)=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))`"")
                    intervalSec = 2; timeoutSec = 3; retries = 15; startPeriodSec = 5
                }
                environment = [ordered]@{ PORT = '3001'; NODE_ENV = 'production'; COOKIE_SECURE = 'false'; SAME_SITE = 'Lax'; UPLOAD_DIR = '/app/uploads'; LOCAL_BACKUP_DIR = '/app/backups/local'; OFFSITE_BACKUP_DIR = '/app/backups/nas' }
            }
            frontend = [ordered]@{
                containerName = $FeContainer
                repository = 'ghcr.io/rahmatauliya10/gms-frontend'
                networks = @('proxy-net')
                networkAliases = [ordered]@{ 'proxy-net' = 'frontend' }
                ports = @()
                mounts = @()
                restartPolicy = 'no'
                securityOpt = @('no-new-privileges:true')
                capDrop = @('ALL')
                capAdd = @('NET_BIND_SERVICE', 'CHOWN', 'SETUID', 'SETGID')
                logging = [ordered]@{ driver = 'json-file'; maxSize = '10m'; maxFile = '3' }
                healthcheck = [ordered]@{ test = @('CMD-SHELL', 'wget -qO- http://127.0.0.1:80/ >/dev/null 2>&1 || exit 1'); intervalSec = 2; timeoutSec = 3; retries = 10; startPeriodSec = 2 }
            }
            'nginx-proxy' = [ordered]@{
                containerName = $NginxContainer
                image = $NginxImg
                networks = @('proxy-net')
                networkAliases = [ordered]@{ 'proxy-net' = 'nginx-proxy' }
                ports = @("127.0.0.1:${HttpPort}:80")
                mounts = @(@{ volumeKey = 'nginx_conf'; target = '/etc/nginx/conf.d'; readOnly = $true })
                restartPolicy = 'no'
                preserveExisting = $true
                securityOpt = @('no-new-privileges:true')
                capDrop = @('ALL')
                capAdd = @('NET_BIND_SERVICE', 'CHOWN', 'SETUID', 'SETGID')
                logging = [ordered]@{ driver = 'json-file'; maxSize = '10m'; maxFile = '3' }
                healthcheck = [ordered]@{ test = @('CMD-SHELL', 'wget -qO- http://127.0.0.1:80/ >/dev/null 2>&1 || exit 1'); intervalSec = 5; timeoutSec = 3; retries = 5; startPeriodSec = 2 }
            }
        }
    }
    Set-Content -Path $StgSpecPath -Value ($specObj | ConvertTo-Json -Depth 12) -Encoding UTF8
    $StgSpecSha = (Get-FileHash -LiteralPath $StgSpecPath -Algorithm SHA256).Hash.ToLowerInvariant()

    # Build target release workspace + real checksums + real f56a1dd6 attestations
    $stgProofDir = Join-Path $ReleaseWs 'artifacts\release-proof'
    $stgAttDir = Join-Path $stgProofDir 'attestations'
    New-Item -Path $stgAttDir -ItemType Directory -Force | Out-Null
    & (Join-Path $PSScriptRoot 'generate-release-checksums.ps1') -ArtifactsDir $stgProofDir -GitCommitSha $TargetSha -StrictMissingTargets | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed generating release checksums for in-place drill." }

    foreach ($line in (Get-Content -LiteralPath (Join-Path $stgProofDir 'RELEASE_CHECKSUMS.sha256') -Encoding UTF8)) {
        if ($line -match '^\s*[a-fA-F0-9]{64}\s+\*?(.+?)\s*$') {
            $relP = $Matches[1].Replace('/', [System.IO.Path]::DirectorySeparatorChar)
            $dstF = Join-Path $ReleaseWs $relP
            $dstD = Split-Path -Parent $dstF
            if (-not (Test-Path -LiteralPath $dstD -PathType Container)) { New-Item -Path $dstD -ItemType Directory -Force | Out-Null }
            Copy-Item -LiteralPath (Join-Path $RepoRoot $relP) -Destination $dstF -Force
        }
    }
    foreach ($extraD in @('scripts', 'deploy', 'backend\scripts')) {
        $sd = Join-Path $RepoRoot $extraD
        if (Test-Path -LiteralPath $sd) {
            $dd = Join-Path $ReleaseWs $extraD
            if (-not (Test-Path -LiteralPath $dd)) { New-Item -Path $dd -ItemType Directory -Force | Out-Null }
            Copy-Item -Path (Join-Path $sd '*') -Destination $dd -Recurse -Force
        }
    }
    $localFixAtt = Join-Path $PSScriptRoot 'fixtures\attestations'
    Copy-Item -LiteralPath (Join-Path $localFixAtt 'f56a1dd6-backend.attestation.jsonl') -Destination (Join-Path $stgAttDir 'backend.attestation.jsonl') -Force
    Copy-Item -LiteralPath (Join-Path $localFixAtt 'f56a1dd6-frontend.attestation.jsonl') -Destination (Join-Path $stgAttDir 'frontend.attestation.jsonl') -Force
    Copy-Item -LiteralPath (Join-Path $localFixAtt 'f56a1dd6-migrator.attestation.jsonl') -Destination (Join-Path $stgAttDir 'migrator.attestation.jsonl') -Force

    function Get-MigImageHashes {
        param([string]$Img)
        $js = "const fs=require('fs'),p=require('path'),c=require('crypto');const d='/app/prisma/migrations';for(const n of fs.readdirSync(d).sort()){const f=p.join(d,n,'migration.sql');if(fs.existsSync(f)){console.log(n+'|'+c.createHash('sha256').update(fs.readFileSync(f)).digest('hex'));}}"
        $res = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '--rm', '--pull=never', '--network', 'none', '--entrypoint', 'node', $Img, '-e', $js) -TimeoutMs 25000
        if ($res.ExitCode -ne 0) { throw "Failed reading migration hashes from $Img`: $($res.Stderr)" }
        $map = [ordered]@{}
        foreach ($ln in ($res.Stdout -split "`r?`n")) {
            if ($ln.Contains('|')) { $p = $ln.Split('|'); $map[$p[0].Trim()] = $p[1].Trim().ToLowerInvariant() }
        }
        return $map
    }
    $legacyHashMap = Get-MigImageHashes -Img $LegacyMig
    $targetHashMap = Get-MigImageHashes -Img $TargetMig
    $prod637HashMap = Get-MigImageHashes -Img $Prod637Mig

    $allMigInv = @()
    foreach ($mk in ($targetHashMap.Keys | Sort-Object)) {
        $allMigInv += [ordered]@{ migration_name = $mk; checksum = $targetHashMap[$mk] }
    }
    $targetManifestPath = Join-Path $StgRoot 'deploy\target_f56a1dd6.json'
    [ordered]@{
        manifestType = 'PRODUCTION_RELEASE'
        deploymentReferencePolicy = 'IMMUTABLE_DIGEST_ONLY'
        timestamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        release = $TargetSha; gitSha = $TargetSha; sourceHeadSha = $TargetSha; sourceSha = $TargetSha; ciPassedSha = $TargetSha; buildSha = $TargetSha; releaseSha = $TargetSha; manifestSha = $TargetSha
        migrationChecksumsVerified = $true
        provenance = [ordered]@{
            sourceShaEqualsTestedSha = $true
            testedShaEqualsBuiltSha  = $true
            builtShaEqualsReleaseSha = $true
        }
        migrationInventory = $allMigInv
        migrations = ($allMigInv | ForEach-Object { $_.migration_name })
        backend = [ordered]@{ image = 'ghcr.io/rahmatauliya10/gms-backend'; digest = $TargetBeDig }
        frontend = [ordered]@{ image = 'ghcr.io/rahmatauliya10/gms-frontend'; digest = $TargetFeDig }
        migrator = [ordered]@{ image = 'ghcr.io/rahmatauliya10/gms-backend-migrator'; digest = $TargetMigDig }
        previousRelease = [ordered]@{ tag = $LegacySha; backend = [ordered]@{ digest = $LegacyBeDig }; frontend = [ordered]@{ digest = $LegacyFeDig }; migrator = [ordered]@{ digest = $LegacyMigDig } }
    } | ConvertTo-Json -Depth 8 | Set-Content -Path $targetManifestPath -Encoding UTF8

    # Create networks, volumes, PG15, Nginx, and seed historical 8050dc6 (20 migs + 545/21/0)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'create', '--driver', 'bridge', '--internal', $DbNet) -TimeoutMs 15000)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'create', '--driver', 'bridge', $ProxyNet) -TimeoutMs 15000)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'create', $PgVol) -TimeoutMs 15000)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'create', $AuditVol) -TimeoutMs 15000)

    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '-d', '--pull=never', '--restart=no', '--name', $PgContainer, '--network', $DbNet, '--network-alias', 'postgres', '-v', "${PgVol}:/var/lib/postgresql/data", '-e', "POSTGRES_USER=$PgUser", '-e', "POSTGRES_PASSWORD=$PgPass", '-e', 'POSTGRES_DB=gms_inp', $Pg15Img) -TimeoutMs 30000)
    for ($i = 0; $i -lt 45; $i++) {
        $chk = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$PgPass", $PgContainer, 'psql', '-h', '127.0.0.1', '-U', $PgUser, '-d', 'gms_inp', '-t', '-A', '-c', 'SELECT 1;') -TimeoutMs 5000
        if ($chk.ExitCode -eq 0 -and $chk.Stdout.Trim() -eq '1') { break }
        Start-Sleep -Seconds 1
    }

    # Apply exact 20 migrations from 8050dc6 BEFORE reconciling least-privilege ownership/grants
    $mig8050Out = Invoke-GmsNativeProcess -FilePath 'git' -ArgumentList @('ls-tree', '-r', '--name-only', $LegacySha, '--', 'backend/prisma/migrations') -TimeoutMs 15000
    $mDirs = @($mig8050Out.Stdout -split "`r?`n" | Where-Object { $_ -match 'migration\.sql$' } | Sort-Object)
    [void](Exec-Pg -Sql 'CREATE TABLE IF NOT EXISTS "_prisma_migrations" ("id" VARCHAR(36) PRIMARY KEY, "checksum" VARCHAR(64) NOT NULL, "finished_at" TIMESTAMPTZ, "migration_name" VARCHAR(255) NOT NULL, "logs" TEXT, "rolled_back_at" TIMESTAMPTZ, "started_at" TIMESTAMPTZ NOT NULL DEFAULT now(), "applied_steps_count" INTEGER NOT NULL DEFAULT 1);')
    foreach ($rp in $mDirs) {
        $mName = ($rp -split '/')[3]
        $sqlBody = (git show "${LegacySha}:$rp" | Out-String)
        $shaHex = if ($legacyHashMap.Contains($mName)) { $legacyHashMap[$mName] } else { [BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash([System.Text.Encoding]::UTF8.GetBytes($sqlBody))).Replace('-', '').ToLowerInvariant() }
        [void](Exec-Pg -Sql ($sqlBody + "`nINSERT INTO `"_prisma_migrations`" (id, checksum, finished_at, migration_name, applied_steps_count) VALUES ('$([Guid]::NewGuid().ToString())', '$shaHex', now(), '$mName', 1);"))
    }
    & (Join-Path $PSScriptRoot 'reconcile-production-db-roles.ps1') -Container $PgContainer -Database 'gms_inp' -PostgresUser $PgUser -PostgresPassword $PgPass -OwnerUser 'gms_owner' -OwnerPassword $OwnerPass -AppUser 'gms_app' -AppPassword $AppPass -BackupUser 'gms_backup' -BackupPassword $BackupPass -RestoreUser 'restore_operator' -RestorePassword $RestorePass | Out-Null

    # Nginx reverse proxy on 127.0.0.1:$HttpPort
    $ngConf = Join-Path $StgRoot 'deploy\nginx\conf.d\default.conf'
@"
server {
    listen 80;
    resolver 127.0.0.11 valid=5s ipv6=off;
    location /api/ {
        set `$be backend;
        proxy_pass http://`$be:3001;
        proxy_set_header Host `$host;
        proxy_set_header Origin http://127.0.0.1:$HttpPort;
    }
    location / {
        set `$fe frontend;
        proxy_pass http://`$fe:80;
    }
}
"@ | Set-Content -Path $ngConf -Encoding ASCII
    $ngBind = (Join-Path $StgRoot 'deploy\nginx\conf.d') + ':/etc/nginx/conf.d:ro'
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '-d', '--pull=never', '--restart=no', '--name', $NginxContainer, '--network', $ProxyNet, '-p', "127.0.0.1:${HttpPort}:80", '-v', $ngBind, $NginxImg) -TimeoutMs 30000)

    # Seed 21 synthetic users (1 SECURITY + 20 operators) & 545 synthetic transactions & metadata
    $tmpHashRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '--rm', '--pull=never', '--network', 'none', '--entrypoint', 'node', $LegacyBe, '-e', "require('argon2').hash('$SecPass',{type:require('argon2').argon2id}).then(h=>console.log(h))") -TimeoutMs 20000
    $secHash = $tmpHashRes.Stdout.Trim()
    $seedSql = New-Object System.Text.StringBuilder
    [void]$seedSql.AppendLine(@"
INSERT INTO "AppSetting" (id, key, value, "createdAt", "updatedAt") VALUES
  ('set-env', 'GMS_ENVIRONMENT_ID', '$EnvId', NOW(), NOW()),
  ('set-uuid', 'GMS_INSTALLATION_UUID', '$InstallUuid', NOW(), NOW()),
  ('set-rst', 'GMS_RESTORE_ALLOWED', 'FALSE', NOW(), NOW())
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, "updatedAt" = NOW();
INSERT INTO "User" (id, username, email, password, name, role, "isActive", "isDeleted", "mustChangePassword", "createdAt", "updatedAt")
VALUES ('usr-sec-01', '$SecUser', '$SecUser@gms.local', '$secHash', 'InPlace Security', 'SECURITY', true, false, false, NOW(), NOW())
ON CONFLICT (id) DO NOTHING;
"@)
    for ($ui = 2; $ui -le 21; $ui++) {
        [void]$seedSql.AppendLine("INSERT INTO `"User`" (id, username, email, password, name, role, `"isActive`", `"isDeleted`", `"mustChangePassword`", `"createdAt`", `"updatedAt`") VALUES ('usr-op-$ui', 'opuser$ui', 'op$ui@gms.local', '$secHash', 'Op $ui', 'SECURITY', true, false, false, NOW(), NOW()) ON CONFLICT (id) DO NOTHING;")
    }
    for ($ti = 1; $ti -le 545; $ti++) {
        [void]$seedSql.AppendLine("INSERT INTO `"Transaction`" (id, `"transactionNumber`", `"plateNumber`", `"driverName`", `"driverPhone`", `"vendorName`", `"vehicleType`", `"processType`", `"cargoType`", `"cargoSubType`", `"cargoProcessType`", status, `"grossWeight`", `"tareWeight`", `"netWeight`", `"createdById`", `"createdAt`", `"updatedAt`") VALUES ('tx-$ti', 'TX-INP-$ti', 'B$ti', 'Driver $ti', '081100$ti', 'Vendor $ti', 'Truck', 'GBB', 'Coal', 'Raw', 'INBOUND', 'COMPLETED', 15000, 5000, 10000, 'usr-sec-01', NOW(), NOW()) ON CONFLICT (id) DO NOTHING;")
    }
    [void](Exec-Pg -Sql $seedSql.ToString())

    # Boot baseline 8050dc6 backend & frontend online!
    $dotMap = Read-GmsDotEnv -EnvFilePath $StgEnvFile
    $loadedSpec = Import-GmsRuntimeSpecification -SpecPath $StgSpecPath -WorkspaceRoot $StgRoot -EnvMap $dotMap
    $baseCtx = @{ RuntimeMode = 'DockerCli'; WorkspaceRoot = $StgRoot; StateRoot = $StgRoot; ProjectName = $StgProj; EnvFilePath = $StgEnvFile; Spec = $loadedSpec; DotEnvMap = $dotMap; BackendImage = $LegacyBe; FrontendImage = $LegacyFe; MigratorImage = $LegacyMig; GitSha = $LegacySha }
    [void](Deploy-GmsDockerCliServices -Context $baseCtx)
    [void](Set-GmsActiveReleasePointer -StateRoot $StgRoot -ReleaseTag $LegacySha -GitSha $LegacySha -RuntimeMode DockerCli -BackendDigest $LegacyBeDig -FrontendDigest $LegacyFeDig -MigratorDigest $LegacyMigDig -RuntimeSpecPath $StgSpecPath)

    $env:GMS_ISOLATED_DRILL_ENVIRONMENT = 'TRUE'
    $env:GMS_RELEASE_COMMIT_SHA = $TargetSha
    $env:PROD_API_URL = "http://127.0.0.1:$HttpPort"
    $env:PROD_FRONTEND_URL = "http://127.0.0.1:$HttpPort"
    $env:CORS_ORIGIN = "http://127.0.0.1:$HttpPort"

    $UpdateEntry = Join-Path $ReleaseWs 'scripts\Update-GMS.ps1'
    $CommonArgs = @{
        RuntimeMode = 'DockerCli'; RuntimeSpecPath = $StgSpecPath; ExpectedRuntimeSpecSha256 = $StgSpecSha
        EnvFilePath = $StgEnvFile; ProjectName = $StgProj; StateRoot = $StgRoot
        TargetReleaseTag = $TargetSha; TargetManifestPath = $targetManifestPath
        ChecksumsPath = (Join-Path $stgProofDir 'RELEASE_CHECKSUMS.sha256')
        ProvenanceManifestPath = (Join-Path $stgProofDir 'release_manifest_provenance.json')
        AttestationEvidenceDir = $stgAttDir
        BackendDigest = $TargetBeDig; FrontendDigest = $TargetFeDig; MigratorDigest = $TargetMigDig
        PreviousReleaseTag = $LegacySha; PreviousBackendDigest = $LegacyBeDig; PreviousFrontendDigest = $LegacyFeDig; PreviousMigratorDigest = $LegacyMigDig
        SmokeOperatorUser = $SecUser; SmokeOperatorPassword = $SecPass
    }

    function Run-Update {
        param([string]$Act, [string]$Fault = '', [switch]$StripReleaseProof)
        $p = @{} + $CommonArgs
        $p['Action'] = $Act
        if ($Act -eq 'Status' -or $StripReleaseProof) {
            foreach ($rmk in @('ExpectedRuntimeSpecSha256', 'ChecksumsPath', 'ProvenanceManifestPath', 'AttestationEvidenceDir')) { [void]$p.Remove($rmk) }
        }
        if ($Act -in @('Commit', 'Deploy', 'Resume', 'Prepare') -and $Fault) {
            $env:GMS_FAULT_INJECTION_PHASE = $Fault
        } else {
            Remove-Item Env:GMS_FAULT_INJECTION_PHASE -ErrorAction SilentlyContinue
        }
        $argL = @('-NoProfile', '-File', $UpdateEntry)
        foreach ($k in $p.Keys) {
            if ($p[$k] -is [bool]) { if ($p[$k]) { $argL += "-$k" } } else { $argL += @("-$k", [string]$p[$k]) }
        }
        $res = Invoke-GmsNativeProcess -FilePath ((Get-Process -Id $PID).Path) -ArgumentList $argL -WorkingDirectory $StgRoot -TimeoutMs 900000
        Remove-Item Env:GMS_FAULT_INJECTION_PHASE -ErrorAction SilentlyContinue
        return $res
    }

    if (-not $SkipPartA) {
    # --- 1. FI DURING_PREPARATION (Prod remains online!) ---
    $rPrepFail = Run-Update -Act Prepare -Fault DURING_PREPARATION
    $httpOnline = try { [int](Invoke-WebRequest -Uri "http://127.0.0.1:$HttpPort/api/health/liveness" -UseBasicParsing -TimeoutSec 5).StatusCode } catch { 0 }
    $maintExists = (Test-Path -LiteralPath (Join-Path $StgRoot 'maintenance\active'))
    $actPtr = Get-Content -LiteralPath (Join-Path $StgRoot 'state\active-release.json') -Raw | ConvertFrom-Json
    Add-Case -Name 'FI-01: Prepare failure leaves production 100% online & unmutated' -Passed ($rPrepFail.ExitCode -ne 0 -and ($rPrepFail.Stderr -match 'INJECTED_FAULT_DURING_PREPARATION') -and $httpOnline -eq 200 -and -not $maintExists -and $actPtr.gitSha -eq $LegacySha) -Detail "exit=$($rPrepFail.ExitCode), http=$httpOnline, maint=$maintExists, err=$($rPrepFail.Stderr)"

    # --- 2. Online Prepare Success ---
    $rPrepOk = Run-Update -Act Prepare
    $prepFile = Join-Path $StgRoot 'maintenance\deploy-prepared.json'
    $maintAfterPrep = (Test-Path -LiteralPath (Join-Path $StgRoot 'maintenance\active'))
    $migsAfterPrep = [int](Exec-Pg -Sql 'SELECT COUNT(*) FROM "_prisma_migrations" WHERE finished_at IS NOT NULL;')
    Add-Case -Name 'Online Prepare succeeds with isolated DB rehearsal & zero maintenance' -Passed ($rPrepOk.ExitCode -eq 0 -and (Test-Path $prepFile) -and -not $maintAfterPrep -and $migsAfterPrep -eq 20) -Detail "exit=$($rPrepOk.ExitCode), migs=$migsAfterPrep, maint=$maintAfterPrep, err=$($rPrepOk.Stderr) :: out=$((($rPrepOk.Stdout -split "`r?`n") | Select-Object -Last 6) -join ' | ')"

    # --- 3. FI DURING_FINAL_BACKUP (post-freeze, pre-migration) ---
    $rBkpFail = Run-Update -Act Commit -Fault DURING_FINAL_BACKUP
    $l2 = Get-GmsRuntimeLedger -WorkspaceRoot $StgRoot
    $stBkp = Run-Update -Act Status
    $stObj2 = $null; try { $stObj2 = ($stBkp.Stdout | ConvertFrom-Json) } catch {}
    $l2MigStarted = ($null -ne $l2 -and $l2.PSObject.Properties['migrationStarted'] -and [bool]$l2.migrationStarted)
    $st2Scen = if ($stObj2 -and $stObj2.PSObject.Properties['recoveryDecision'] -and $stObj2.recoveryDecision) { [string]$stObj2.recoveryDecision.Scenario } else { 'NONE' }
    Add-Case -Name 'FI-02: Failure during final backup holds maintenance (no DB restore, ResumePreMigration)' -Passed ($rBkpFail.ExitCode -ne 0 -and $null -ne $l2 -and -not $l2MigStarted -and $st2Scen -eq 'POST_FREEZE_PRE_MIGRATION') -Detail "exit=$($rBkpFail.ExitCode), hasL2=$($null -ne $l2), migStart=$l2MigStarted, scenario=$st2Scen, stExit=$($stBkp.ExitCode), stErr=$($stBkp.Stderr), stOut=$($stBkp.Stdout)"
    Remove-Item -LiteralPath (Join-Path $StgRoot 'maintenance\runtime-ledger.json'), (Join-Path $StgRoot 'maintenance\active'), (Join-Path $StgRoot 'maintenance.flag') -Force -ErrorAction SilentlyContinue

    # --- 4. FI BEFORE_MIGRATION ---
    $rPreMig = Run-Update -Act Commit -Fault BEFORE_MIGRATION
    $l3 = Get-GmsRuntimeLedger -WorkspaceRoot $StgRoot
    $l3BkpVer = ($null -ne $l3 -and $l3.PSObject.Properties['deploymentCheckpoints'] -and $l3.deploymentCheckpoints -and [bool]$l3.deploymentCheckpoints.BACKUP_VERIFIED)
    $l3MigStart = ($null -ne $l3 -and $l3.PSObject.Properties['migrationStarted'] -and [bool]$l3.migrationStarted)
    Add-Case -Name 'FI-03: Failure before migration records BACKUP_VERIFIED=true, MIGRATION_STARTED=false' -Passed ($rPreMig.ExitCode -ne 0 -and $l3BkpVer -and -not $l3MigStart) -Detail "bkpVer=$l3BkpVer, err=$($rPreMig.Stderr)"
    Remove-Item -LiteralPath (Join-Path $StgRoot 'maintenance\runtime-ledger.json'), (Join-Path $StgRoot 'maintenance\active'), (Join-Path $StgRoot 'maintenance.flag') -Force -ErrorAction SilentlyContinue

    # --- 5. FI MIGRATION_MONITOR_TIMEOUT + Running Container Detection + No Double Migrator + Resume ---
    $rTimeout = Run-Update -Act Commit -Fault MIGRATION_MONITOR_TIMEOUT
    $l4 = Get-GmsRuntimeLedger -WorkspaceRoot $StgRoot
    $migSt4 = Get-GmsMigratorExecutionState -WorkspaceRoot $StgRoot
    $runInspect = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.State.Running}}', [string]$migSt4.containerName) -TimeoutMs 10000
    $stMigRun = (Run-Update -Act Status).Stdout | ConvertFrom-Json
    $rDoubleMig = Run-Update -Act Deploy
    $rResMig = Run-Update -Act Resume
    $migsPostRes = [int](Exec-Pg -Sql 'SELECT COUNT(*) FROM "_prisma_migrations" WHERE finished_at IS NOT NULL;')
    Add-Case -Name 'FI-04: Monitor timeout keeps running migrator alive, blocks 2nd deploy, Resume finishes cleanly' -Passed ($rTimeout.ExitCode -eq 125 -and $runInspect.Stdout.Trim() -eq 'true' -and $rDoubleMig.ExitCode -ne 0 -and $stMigRun.recoveryDecision.Scenario -eq 'MIGRATION_STILL_RUNNING' -and $rResMig.ExitCode -eq 0 -and $migsPostRes -eq 30) -Detail "timeoutExit=$($rTimeout.ExitCode), running=$($runInspect.Stdout.Trim()), migScen=$($stMigRun.recoveryDecision.Scenario), doubleExit=$($rDoubleMig.ExitCode), resumeExit=$($rResMig.ExitCode), migs=$migsPostRes, resErr=$($rResMig.Stderr)"

    # Now verify 545 tx intact and test post-migration forward resume chain (FI-05..FI-12 -> Traffic -> FI-13)!
    # Reset DB to 20 migrations + re-run Prepare -> step through FI-05..FI-12 cleanly!
    [void](Exec-Pg -Sql 'DROP SCHEMA public CASCADE; CREATE SCHEMA public;')
    [void](Exec-Pg -Sql 'CREATE TABLE IF NOT EXISTS "_prisma_migrations" ("id" VARCHAR(36) PRIMARY KEY, "checksum" VARCHAR(64) NOT NULL, "finished_at" TIMESTAMPTZ, "migration_name" VARCHAR(255) NOT NULL, "logs" TEXT, "rolled_back_at" TIMESTAMPTZ, "started_at" TIMESTAMPTZ NOT NULL DEFAULT now(), "applied_steps_count" INTEGER NOT NULL DEFAULT 1);')
    foreach ($rp in $mDirs) {
        $mName = ($rp -split '/')[3]
        $sqlBody = (git show "${LegacySha}:$rp" | Out-String)
        $shaHex = if ($legacyHashMap.Contains($mName)) { $legacyHashMap[$mName] } else { [BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash([System.Text.Encoding]::UTF8.GetBytes($sqlBody))).Replace('-', '').ToLowerInvariant() }
        [void](Exec-Pg -Sql ($sqlBody + "`nINSERT INTO `"_prisma_migrations`" (id, checksum, finished_at, migration_name, applied_steps_count) VALUES ('$([Guid]::NewGuid().ToString())', '$shaHex', now(), '$mName', 1);"))
    }
    & (Join-Path $PSScriptRoot 'reconcile-production-db-roles.ps1') -Container $PgContainer -Database 'gms_inp' -PostgresUser $PgUser -PostgresPassword $PgPass -OwnerUser 'gms_owner' -OwnerPassword $OwnerPass -AppUser 'gms_app' -AppPassword $AppPass -BackupUser 'gms_backup' -BackupPassword $BackupPass -RestoreUser 'restore_operator' -RestorePassword $RestorePass | Out-Null
    [void](Exec-Pg -Sql $seedSql.ToString())
    Remove-Item -LiteralPath (Join-Path $StgRoot 'maintenance\runtime-ledger.json'), (Join-Path $StgRoot 'maintenance\deploy-prepared.json'), (Join-Path $StgRoot 'maintenance\migrator-state.json') -Force -ErrorAction SilentlyContinue
    [void](Deploy-GmsDockerCliServices -Context $baseCtx)
    $rPrep2 = Run-Update -Act Prepare
    if ($rPrep2.ExitCode -ne 0) { throw "Second Prepare failed: $($rPrep2.Stderr)" }

    # FI-05: After migration exit
    $f5 = Run-Update -Act Commit -Fault AFTER_MIGRATION_EXIT
    $l5 = Get-GmsRuntimeLedger -WorkspaceRoot $StgRoot
    Add-Case -Name 'FI-05: Halt right after migration exit (MIGRATION_COMPLETED=true, MIGRATION_VERIFIED=false, 0 DB restore)' -Passed ($f5.ExitCode -ne 0 -and $l5.deploymentCheckpoints.MIGRATION_COMPLETED -and -not $l5.deploymentCheckpoints.MIGRATION_VERIFIED) -Detail "migComp=$($l5.deploymentCheckpoints.MIGRATION_COMPLETED)"

    # FI-06: Resume passes gate -> halts AFTER_MIGRATION_VERIFIED
    $f6 = Run-Update -Act Resume -Fault AFTER_MIGRATION_VERIFIED
    $l6 = Get-GmsRuntimeLedger -WorkspaceRoot $StgRoot
    Add-Case -Name 'FI-06: Resume verifies Migration Gate (MIGRATION_VERIFIED=true) before halting prior to backend' -Passed ($f6.ExitCode -ne 0 -and $l6.deploymentCheckpoints.MIGRATION_VERIFIED -and -not $l6.deploymentCheckpoints.BACKEND_HEALTHY) -Detail "migVer=$($l6.deploymentCheckpoints.MIGRATION_VERIFIED)"

    # FI-07..12 chained forward-resume checkpoints (zero repeated migration, zero DB restore!)
    foreach ($pair in @(
        @{ Id = 'FI-07'; Fault = 'BEFORE_BACKEND_STARTUP'; CheckProp = 'MIGRATION_VERIFIED' },
        @{ Id = 'FI-08'; Fault = 'DURING_BACKEND_STARTUP'; CheckProp = 'MIGRATION_VERIFIED' },
        @{ Id = 'FI-09'; Fault = 'DURING_AUTH';            CheckProp = 'BACKEND_HEALTHY' },
        @{ Id = 'FI-10'; Fault = 'DURING_SMOKE';           CheckProp = 'AUTH_VERIFIED' },
        @{ Id = 'FI-11'; Fault = 'DURING_METADATA_FINALIZATION'; CheckProp = 'SMOKE_VERIFIED' },
        @{ Id = 'FI-12'; Fault = 'BEFORE_MAINTENANCE_RELEASE';   CheckProp = 'RELEASE_METADATA_COMMITTED' }
    )) {
        $fr = Run-Update -Act Resume -Fault $pair.Fault
        $lr = Get-GmsRuntimeLedger -WorkspaceRoot $StgRoot
        $cpVal = [bool]$lr.deploymentCheckpoints.($pair.CheckProp)
        $maintKept = (Test-Path -LiteralPath (Join-Path $StgRoot 'maintenance\active'))
        $lrNotes = if ($lr -and $lr.PSObject.Properties['notes']) { [string]$lr.notes } else { '' }
        $frTail = (($fr.Stdout -split "`r?`n" | Select-Object -Last 8) -join ' | ')
        Add-Case -Name "$($pair.Id): Interruption at $($pair.Fault) preserves $($pair.CheckProp)=true & maintenance (0 DB restore)" -Passed ($fr.ExitCode -ne 0 -and $cpVal -and $maintKept -and -not $lr.deploymentCheckpoints.TRAFFIC_OPENED) -Detail "prop=$($pair.CheckProp):$cpVal, exit=$($fr.ExitCode), notes=$lrNotes, err=$($fr.Stderr), tail=$frTail"
    }

    # Final Forward-Resume completes cutover cleanly!
    $fFinal = Run-Update -Act Resume
    $lFinal = Get-GmsRuntimeLedger -WorkspaceRoot $StgRoot
    $txAfterResume = [int](Exec-Pg -Sql 'SELECT COUNT(*) FROM "Transaction";')
    $maintAfterFin = (Test-Path -LiteralPath (Join-Path $StgRoot 'maintenance\active'))
    Add-Case -Name 'Final Forward-Resume completes metadata, clears maintenance & records TRAFFIC_OPENED (545 tx preserved)' -Passed ($fFinal.ExitCode -eq 0 -and $lFinal.deploymentCheckpoints.TRAFFIC_OPENED -and $txAfterResume -eq 545 -and -not $maintAfterFin) -Detail "exit=$($fFinal.ExitCode), tx=$txAfterResume, timings=$((ConvertTo-Json $lFinal.timingsMs -Compress))"

    # FI-13: Failure AFTER operational traffic resumed -> live tx added + existing tx updated -> pre-deploy DB restore PROHIBITED!
    [void](Exec-Pg -Sql "INSERT INTO `"Transaction`" (id, `"transactionNumber`", `"plateNumber`", `"driverName`", `"driverPhone`", `"vendorName`", `"vehicleType`", `"processType`", `"cargoType`", `"cargoSubType`", `"cargoProcessType`", status, `"grossWeight`", `"tareWeight`", `"netWeight`", `"createdById`", `"createdAt`", `"updatedAt`") VALUES ('tx-post-traffic-1', 'TX-LIVE-546', 'B9999LIVE', 'Live Driver', '081999', 'Live Vendor', 'Truck', 'GBB', 'Coal', 'Raw', 'INBOUND', 'COMPLETED', 15000, 5000, 10000, 'usr-sec-01', NOW(), NOW()) ON CONFLICT (id) DO NOTHING;")
    $decPost = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $StgRoot -Ledger $lFinal -CurrentLiveTxCount 546
    $txPost546 = [int](Exec-Pg -Sql 'SELECT COUNT(*) FROM "Transaction";')
    Add-Case -Name 'FI-13: Post-traffic failure prohibits pre-deploy DB restore & preserves new transaction (546)' -Passed ($decPost.Scenario -eq 'POST_TRAFFIC_FAILURE' -and $decPost.ProhibitAutoDbRestore -and $txPost546 -eq 546) -Detail "scenario=$($decPost.Scenario), tx=$txPost546"
    [void](Exec-Pg -Sql 'DELETE FROM "Transaction" WHERE id = ''tx-post-traffic-1'';')
    # Also prove same-count UPDATE/cancellation on existing Transaction triggers POST_TRAFFIC_FAILURE via postDeployDbWatermark!
    $wmBeforeUpd = $lFinal.postDeployDbWatermark
    Start-Sleep -Milliseconds 1100
    [void](Exec-Pg -Sql 'UPDATE "Transaction" SET remarks = ''post-traffic-edit'', "updatedAt" = NOW() WHERE id = ''tx-1'';')
    $lFinalCtx = @{ RuntimeMode = 'DockerCli'; WorkspaceRoot = $StgRoot; StateRoot = $StgRoot; ProjectName = $StgProj; EnvFilePath = $StgEnvFile; Spec = $loadedSpec; DotEnvMap = $dotMap }
    $wmNowAfterUpd = [ordered]@{
        transactionCount = [int](Exec-Pg -Sql 'SELECT COUNT(*) FROM "Transaction";')
        maxTransactionUpdatedAt = (Exec-Pg -Sql 'SELECT COALESCE(MAX("updatedAt")::text, '''') FROM "Transaction";')
        statusHistoryCount = [int](Exec-Pg -Sql 'SELECT COUNT(*) FROM "TransactionStatusHistory";')
        attachmentCount = [int](Exec-Pg -Sql 'SELECT COUNT(*) FROM "Attachment";')
        maxAttachmentCreatedAt = (Exec-Pg -Sql 'SELECT COALESCE(MAX("createdAt")::text, '''') FROM "Attachment";')
        activityLogCount = [int](Exec-Pg -Sql 'SELECT COUNT(*) FROM "ActivityLog";')
        maxActivityLogCreatedAt = (Exec-Pg -Sql 'SELECT COALESCE(MAX("createdAt")::text, '''') FROM "ActivityLog";')
    }
    $decUpdPost = Resolve-GmsDeploymentRecoveryDecision -WorkspaceRoot $StgRoot -Ledger $lFinal -CurrentLiveTxCount 545 -CurrentLiveDbWatermark $wmNowAfterUpd
    Add-Case -Name 'FI-13b: Same-count existing Transaction UPDATE triggers POST_TRAFFIC_FAILURE via DB watermark' -Passed ($decUpdPost.Scenario -eq 'POST_TRAFFIC_FAILURE' -and $decUpdPost.ProhibitAutoDbRestore) -Detail "scenario=$($decUpdPost.Scenario), baseTs=$($wmBeforeUpd.maxTransactionUpdatedAt), curTs=$($wmNowAfterUpd.maxTransactionUpdatedAt)"

    # Measure UNINTERRUPTED single Prepare -> Commit maintenance wall-clock duration separately from FI steps (and verify non-zero Attachment)!
    [void](Exec-Pg -Sql 'DROP SCHEMA public CASCADE; CREATE SCHEMA public;')
    [void](Exec-Pg -Sql 'CREATE TABLE IF NOT EXISTS "_prisma_migrations" ("id" VARCHAR(36) PRIMARY KEY, "checksum" VARCHAR(64) NOT NULL, "finished_at" TIMESTAMPTZ, "migration_name" VARCHAR(255) NOT NULL, "logs" TEXT, "rolled_back_at" TIMESTAMPTZ, "started_at" TIMESTAMPTZ NOT NULL DEFAULT now(), "applied_steps_count" INTEGER NOT NULL DEFAULT 1);')
    foreach ($rp in $mDirs) {
        $mName = ($rp -split '/')[3]
        $sqlBody = (git show "${LegacySha}:$rp" | Out-String)
        $shaHex = if ($legacyHashMap.Contains($mName)) { $legacyHashMap[$mName] } else { [BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash([System.Text.Encoding]::UTF8.GetBytes($sqlBody))).Replace('-', '').ToLowerInvariant() }
        [void](Exec-Pg -Sql ($sqlBody + "`nINSERT INTO `"_prisma_migrations`" (id, checksum, finished_at, migration_name, applied_steps_count) VALUES ('$([Guid]::NewGuid().ToString())', '$shaHex', now(), '$mName', 1);"))
    }
    & (Join-Path $PSScriptRoot 'reconcile-production-db-roles.ps1') -Container $PgContainer -Database 'gms_inp' -PostgresUser $PgUser -PostgresPassword $PgPass -OwnerUser 'gms_owner' -OwnerPassword $OwnerPass -AppUser 'gms_app' -AppPassword $AppPass -BackupUser 'gms_backup' -BackupPassword $BackupPass -RestoreUser 'restore_operator' -RestorePassword $RestorePass | Out-Null
    [void](Exec-Pg -Sql $seedSql.ToString())
    $attPathClean = Join-Path $StgRoot 'uploads\slip.pdf'
    [System.IO.File]::WriteAllText($attPathClean, 'dummy-pdf')
    $attBytesClean = [System.IO.File]::ReadAllBytes($attPathClean)
    $attShaClean = [BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($attBytesClean)).Replace('-', '').ToLowerInvariant()
    [void](Exec-Pg -Sql "INSERT INTO `"Attachment`" (id, `"attachmentLineageId`", `"transactionId`", module, `"attachmentType`", `"originalName`", `"fileName`", `"filePath`", `"mimeType`", size, sha256, `"uploadedById`", `"createdAt`") VALUES ('att-clean-1', '11111111-1111-4111-8111-111111111111', 'tx-1', 'WEIGHBRIDGE', 'DOCUMENT', 'slip.pdf', 'slip.pdf', 'slip.pdf', 'application/pdf', $($attBytesClean.Length), '$attShaClean', 'usr-sec-01', NOW());")
    Remove-Item -LiteralPath (Join-Path $StgRoot 'maintenance\runtime-ledger.json'), (Join-Path $StgRoot 'maintenance\deploy-prepared.json'), (Join-Path $StgRoot 'maintenance\migrator-state.json'), (Join-Path $StgRoot 'maintenance\active'), (Join-Path $StgRoot 'maintenance.flag') -Force -ErrorAction SilentlyContinue
    [void](Deploy-GmsDockerCliServices -Context $baseCtx)
    $rPrepClean = Run-Update -Act Prepare
    $swCommitWall = [System.Diagnostics.Stopwatch]::StartNew()
    $rCommitClean = Run-Update -Act Commit
    $swCommitWall.Stop()
    $lClean = Get-GmsRuntimeLedger -WorkspaceRoot $StgRoot
    $attCntClean = [int](Exec-Pg -Sql 'SELECT COUNT(*) FROM "Attachment";')
    $wallCommitMs = [int]$swCommitWall.ElapsedMilliseconds
    $reportedMaintMs = if ($lClean -and $lClean.timingsMs.PSObject.Properties['totalMaintenanceMs']) { [int]$lClean.timingsMs.totalMaintenanceMs } else { 0 }
    Add-Case -Name 'Uninterrupted Prepare -> Commit cutover measures exact maintenance wall-clock duration & preserves Attachment' -Passed ($rPrepClean.ExitCode -eq 0 -and $rCommitClean.ExitCode -eq 0 -and $lClean.deploymentCheckpoints.TRAFFIC_OPENED -and $reportedMaintMs -gt 0 -and $attCntClean -eq 1) -Detail "commitWallMs=$wallCommitMs, ledgerMaintMs=$reportedMaintMs, att=$attCntClean, timings=$((ConvertTo-Json $lClean.timingsMs -Compress))"
    $uninterruptedTimingsOut = if ($lClean -and $lClean.PSObject.Properties['timingsMs']) { $lClean.timingsMs } else { $null }
    $uninterruptedWallOut = $wallCommitMs
    [void](Exec-Pg -Sql 'DELETE FROM "Attachment" WHERE id = ''att-clean-1'';')
    } else {
        $uninterruptedTimingsOut = $null
        $uninterruptedWallOut = 0
        $ctx637Mig = @{} + $baseCtx
        $ctx637Mig['MigratorImage'] = $Prod637Mig
        $migRes30 = Invoke-GmsDockerCliMigrator -Context $ctx637Mig -CommandArgs @('node', '/app/node_modules/prisma/build/index.js', 'migrate', 'deploy')
        if ($LASTEXITCODE -ne 0) { throw "Quick 30-mig seed failed: $($migRes30 | Out-String)" }
        $lFinal = $null
    }

    $rbManSafePath = if ($lFinal -and $lFinal.PSObject.Properties['rollbackManifestPath']) { [string]$lFinal.rollbackManifestPath } else { '' }
    $rbManSafeSha  = if ($lFinal -and $lFinal.PSObject.Properties['rollbackManifestSha256']) { [string]$lFinal.rollbackManifestSha256 } else { '' }
    $snapSafePath  = if ($lFinal -and $lFinal.PSObject.Properties['snapshotPath']) { [string]$lFinal.snapshotPath } else { '' }

    # Part B: Exact 637fe0251430ee40a056cf7dc3f00078c71a4c40 Baseline Incident Reproduction & Forward Resume
    # Simulate exact 637fe02 incident: all 30 migrations completed cleanly, ledger=FAILED (without deploymentCheckpoints), backend stopped, maintenance active!
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('stop', '-t', '5', $BeContainer) -TimeoutMs 15000)
    Set-Content -Path (Join-Path $StgRoot 'maintenance\active') -Value 'MAINTENANCE_ACTIVE_INCIDENT_637FE02' -Encoding UTF8
    Set-Content -Path (Join-Path $StgRoot 'maintenance.flag') -Value 'MAINTENANCE_ACTIVE_INCIDENT_637FE02' -Encoding UTF8
    # Write legacy-shaped 637fe02 runtime-ledger (phase=FAILED, migrationStarted=true, target=637fe02, NO deploymentCheckpoints property)
    $legacy637Path = Join-Path $StgRoot 'maintenance\runtime-ledger.json'
    [ordered]@{
        schemaVersion = '2.0.0'
        operationId = "inc-637fe02-$RunId"
        operation = 'Deploy'
        phase = 'FAILED'
        previousReleaseSha = $LegacySha
        targetReleaseTag = $Prod637Sha
        previousDigests = [ordered]@{ backend = $LegacyBeDig; frontend = $LegacyFeDig; migrator = $LegacyMigDig }
        targetDigests = [ordered]@{ backend = $Prod637BeDig; frontend = $Prod637FeDig; migrator = $Prod637MigDig }
        runtimeMode = 'DockerCli'
        runtimeSpecPath = $StgSpecPath
        runtimeSpecSha256 = $StgSpecSha
        rollbackManifestPath = $rbManSafePath
        rollbackManifestSha256 = $rbManSafeSha
        mutationStarted = $true
        migrationStarted = $true
        dbInstallationUuid = $InstallUuid
        updatedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
    } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $legacy637Path -Encoding UTF8

    $prod637MigInv = @()
    foreach ($mk in ($prod637HashMap.Keys | Sort-Object)) {
        $prod637MigInv += [ordered]@{ migration_name = $mk; checksum = $prod637HashMap[$mk] }
    }
    $prod637ManifestPath = Join-Path $StgRoot 'deploy\target_637fe02.json'
    [ordered]@{
        manifestType = 'PRODUCTION_RELEASE'
        deploymentReferencePolicy = 'IMMUTABLE_DIGEST_ONLY'
        timestamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        release = $Prod637Sha; gitSha = $Prod637Sha; sourceHeadSha = $Prod637Sha; sourceSha = $Prod637Sha; ciPassedSha = $Prod637Sha; buildSha = $Prod637Sha; releaseSha = $Prod637Sha; manifestSha = $Prod637Sha
        migrationChecksumsVerified = $true
        provenance = [ordered]@{ sourceShaEqualsTestedSha = $true; testedShaEqualsBuiltSha = $true; builtShaEqualsReleaseSha = $true }
        migrationInventory = $prod637MigInv
        migrations = ($prod637MigInv | ForEach-Object { $_.migration_name })
        backend = [ordered]@{ image = 'ghcr.io/rahmatauliya10/gms-backend'; digest = $Prod637BeDig }
        frontend = [ordered]@{ image = 'ghcr.io/rahmatauliya10/gms-frontend'; digest = $Prod637FeDig }
        migrator = [ordered]@{ image = 'ghcr.io/rahmatauliya10/gms-backend-migrator'; digest = $Prod637MigDig }
        previousRelease = [ordered]@{ tag = $LegacySha; backend = [ordered]@{ digest = $LegacyBeDig }; frontend = [ordered]@{ digest = $LegacyFeDig }; migrator = [ordered]@{ digest = $LegacyMigDig } }
    } | ConvertTo-Json -Depth 8 | Set-Content -Path $prod637ManifestPath -Encoding UTF8

    # Generate checksums & provenance for exact 637fe02 + verify LIVE Sigstore attestations during Resume (Section 3D + Section 4)
    $stg637ProofDir = Join-Path $ReleaseWs 'artifacts\release-proof-637'
    New-Item -Path $stg637ProofDir -ItemType Directory -Force | Out-Null
    & (Join-Path $PSScriptRoot 'generate-release-checksums.ps1') -ArtifactsDir $stg637ProofDir -GitCommitSha $Prod637Sha -StrictMissingTargets | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed generating 637fe02 release checksums." }
    $CommonArgs['ChecksumsPath'] = (Join-Path $stg637ProofDir 'RELEASE_CHECKSUMS.sha256')
    $CommonArgs['ProvenanceManifestPath'] = (Join-Path $stg637ProofDir 'release_manifest_provenance.json')
    [void]$CommonArgs.Remove('AttestationEvidenceDir')
    $CommonArgs['TargetReleaseTag'] = $Prod637Sha
    $CommonArgs['TargetManifestPath'] = $prod637ManifestPath
    $CommonArgs['BackendDigest'] = $Prod637BeDig
    $CommonArgs['FrontendDigest'] = $Prod637FeDig
    $CommonArgs['MigratorDigest'] = $Prod637MigDig
    $env:GMS_RELEASE_COMMIT_SHA = $Prod637Sha
    $st637 = (Run-Update -Act Status).Stdout | ConvertFrom-Json
    # Negative 3D: Resume fails closed when checksum/release integrity is stripped
    $resNoProof = Run-Update -Act Resume -StripReleaseProof
    $res637 = Run-Update -Act Resume
    $l637 = Get-GmsRuntimeLedger -WorkspaceRoot $StgRoot
    $act637 = Get-Content -LiteralPath (Join-Path $StgRoot 'state\active-release.json') -Raw | ConvertFrom-Json
    $tx637 = [int](Exec-Pg -Sql 'SELECT COUNT(*) FROM "Transaction";')
    $http637 = try { [int](Invoke-WebRequest -Uri "http://127.0.0.1:$HttpPort/api/health/liveness" -UseBasicParsing -TimeoutSec 5).StatusCode } catch { 0 }
    $l637Notes = if ($l637 -and $l637.PSObject.Properties['notes']) { [string]$l637.notes } else { '' }
    $l637VerMode = if ($l637 -and $l637.PSObject.Properties['migrationVerificationMode']) { [string]$l637.migrationVerificationMode } else { '' }
    Add-Case -Name 'Exact 637fe02 baseline incident recovered via Status -> Attested Forward Resume (0 DB restore, LegacySchemaVerification, 545 tx)' -Passed ($resNoProof.ExitCode -ne 0 -and $st637.recoveryDecision.RecommendedAction -eq 'ForwardResume' -and $res637.ExitCode -eq 0 -and $act637.gitSha -eq $Prod637Sha -and $tx637 -eq 545 -and $http637 -eq 200 -and $l637VerMode -eq 'LegacySchemaVerificationWithoutExitCode') -Detail "noProofExit=$($resNoProof.ExitCode), rec=$($st637.recoveryDecision.RecommendedAction), resumeExit=$($res637.ExitCode), verMode=$l637VerMode, activeSha=$($act637.gitSha), http=$http637, notes=$l637Notes, err=$($res637.Stderr)"

    # Abrupt child-process termination simulation (Stop-Process -Force on Resume while active before AUTH_VERIFIED, then re-Resume completes)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('stop', '-t', '3', $BeContainer) -TimeoutMs 15000)
    Set-Content -Path (Join-Path $StgRoot 'maintenance\active') -Value 'MAINTENANCE_ACTIVE_KILL_TEST' -Encoding UTF8
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $StgRoot -Operation 'Commit' -Phase 'FAILED' -OperationId "kill-$RunId" -PreviousReleaseSha $LegacySha -TargetReleaseTag $Prod637Sha -RuntimeMode 'DockerCli' -PreviousDigests @{ backend = $LegacyBeDig; frontend = $LegacyFeDig; migrator = $LegacyMigDig } -TargetDigests @{ backend = $Prod637BeDig; frontend = $Prod637FeDig; migrator = $Prod637MigDig } -RuntimeSpecPath $StgSpecPath -RollbackManifestPath $rbManSafePath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $InstallUuid -DeploymentCheckpoints @{ MAINTENANCE_ACTIVE = $true; WRITERS_DRAINED = $true; BACKUP_VERIFIED = $true; MIGRATION_STARTED = $true; MIGRATION_COMPLETED = $true; MIGRATION_VERIFIED = $true })
    $killArgL = @('-NoProfile', '-File', $UpdateEntry, '-Action', 'Resume')
    foreach ($k in $CommonArgs.Keys) {
        if ($CommonArgs[$k] -is [bool]) { if ($CommonArgs[$k]) { $killArgL += "-$k" } } else { $killArgL += @("-$k", [string]$CommonArgs[$k]) }
    }
    $selfPsExe = (Get-Process -Id $PID).Path
    $childProc = Start-Process -FilePath $selfPsExe -ArgumentList $killArgL -WorkingDirectory $StgRoot -PassThru -WindowStyle Hidden
    $sawBackendSwitch = $false
    for ($kw = 0; $kw -lt 1200; $kw++) {
        $lk = $null; try { $lk = Get-GmsRuntimeLedger -WorkspaceRoot $StgRoot } catch {}
        if ($lk -and $lk.operationId -eq "kill-$RunId" -and $lk.deploymentCheckpoints.BACKEND_HEALTHY -and -not $lk.deploymentCheckpoints.TRAFFIC_OPENED) { $sawBackendSwitch = $true; break }
        if ($childProc.HasExited) { break }
        Start-Sleep -Milliseconds 250
    }
    $childExitedEarly = $childProc.HasExited
    $childEarlyExitCode = if ($childExitedEarly) { $childProc.ExitCode } else { $null }
    if (-not $childProc.HasExited) { Stop-Process -Id $childProc.Id -Force -ErrorAction SilentlyContinue }
    try { [void]$childProc.WaitForExit(5000) } catch {}
    $stKill = (Run-Update -Act Status).Stdout | ConvertFrom-Json
    $resAfterKill = Run-Update -Act Resume
    $lAfterKill = Get-GmsRuntimeLedger -WorkspaceRoot $StgRoot
    $txAfterKill = [int](Exec-Pg -Sql 'SELECT COUNT(*) FROM "Transaction";')
    $lAkNotes = if ($lAfterKill -and $lAfterKill.PSObject.Properties['notes']) { [string]$lAfterKill.notes } else { '' }
    Add-Case -Name 'Abrupt orchestrator termination (Stop-Process -Force) resumes safely via Status -> ForwardResume (545 tx)' -Passed ($sawBackendSwitch -and $stKill.recoveryDecision.RecommendedAction -eq 'ForwardResume' -and $resAfterKill.ExitCode -eq 0 -and $lAfterKill.deploymentCheckpoints.TRAFFIC_OPENED -and $txAfterKill -eq 545) -Detail "sawBe=$sawBackendSwitch, childExitedEarly=$childExitedEarly, earlyExit=$childEarlyExitCode, rec=$($stKill.recoveryDecision.RecommendedAction), resExit=$($resAfterKill.ExitCode), tx=$txAfterKill, notes=$lAkNotes, out=$((($resAfterKill.Stdout -split "`r?`n") | Select-Object -Last 6) -join ' | ')"
    [void](Exec-Pg -Sql "INSERT INTO `"_prisma_migrations`" (id, checksum, finished_at, migration_name, applied_steps_count) VALUES ('bad-mig-1', '0000', NULL, '20269999999999_unfinished_test', 0);")
    Set-Content -Path (Join-Path $StgRoot 'maintenance\active') -Value 'MAINTENANCE_ACTIVE_UNFIN' -Encoding UTF8
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $StgRoot -Operation 'Commit' -Phase 'FAILED' -OperationId "unfin-$RunId" -PreviousReleaseSha $LegacySha -TargetReleaseTag $Prod637Sha -RuntimeMode 'DockerCli' -TargetDigests @{ backend = $Prod637BeDig; frontend = $Prod637FeDig; migrator = $Prod637MigDig } -RuntimeSpecPath $StgSpecPath -MutationStarted $true -MigrationStarted $true -DbInstallationUuid $InstallUuid)
    $resUnfin = Run-Update -Act Resume
    Add-Case -Name 'Unfinished _prisma_migrations fails closed in Resume (no auto-resolve)' -Passed ($resUnfin.ExitCode -ne 0) -Detail "exit=$($resUnfin.ExitCode)"

    $timingsOutFinal = if ($null -ne $uninterruptedTimingsOut) { $uninterruptedTimingsOut } elseif ($lFinal -and $lFinal.PSObject.Properties['timingsMs']) { $lFinal.timingsMs } else { [ordered]@{} }
    $evOut = [ordered]@{
        timestampUtc                 = (Get-Date).ToUniversalTime().ToString('o')
        runId                        = $RunId
        status                       = 'PASSED'
        totalCases                   = $Cases.Count
        passedCases                  = @($Cases | Where-Object { $_.passed }).Count
        uninterruptedCommitWallMs    = $uninterruptedWallOut
        timingsMs                    = $timingsOutFinal
        cases                        = $Cases
    }
    $evOut | ConvertTo-Json -Depth 10 | Set-Content -Path $EvidencePath -Encoding UTF8
    Write-Host "`nALL $($Cases.Count) Controlled In-Place Deployment & Failure-Injection checks PASSED!" -ForegroundColor Green
    exit 0
}
finally {
    foreach ($k in $PrevEnv.Keys) {
        if ($null -eq $PrevEnv[$k]) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue } else { Set-Item "Env:$k" $PrevEnv[$k] }
    }
    Cleanup-Stack -Prefix $StgProj -Net1 $DbNet -Net2 $ProxyNet -Vols @($PgVol, $AuditVol)
    if (Test-Path -LiteralPath $StgRoot) { Remove-Item -LiteralPath $StgRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

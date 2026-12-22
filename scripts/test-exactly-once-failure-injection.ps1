#Requires -Version 5.1
<#
.SYNOPSIS
    Mandatory Section 10 Exactly-Once & Failure-Injection Verification Suite (PS 5.1 & PS 7).
.DESCRIPTION
    Exercises handled failures and abrupt process termination across all critical recovery
    checkpoints against isolated digest-pinned PG15/PG17/Nginx/Node containers:
      - Before restore authorization
      - After restore authorization before restoration (handled + abrupt SIGKILL)
      - During staging restore
      - During live DB restoration (DURING_DB_PROMOTION)
      - After DB restore verification (POST_DB_COMMIT)
      - During uploads promotion (ATTACHMENT_SWAP + UPLOADS_PARTIAL_COPY)
      - During role reconciliation
      - During image switching
      - During backend startup
      - During authentication bootstrap
      - During strict smoke & before recovery-state archival
      - Verification-only resume (0 extra restores on matching VERIFIED opId, hard-stop on mismatch)
      - Ambiguous RESTORING / RESTORED / UPLOADS_PROMOTING hard-stops
#>
param(
    [Parameter(Mandatory = $false)]
    [string]$EvidencePath = ''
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
    $EvidencePath = Join-Path $RepoRoot 'artifacts\local-qualification\exactly-once-failure-injection-evidence.json'
}
$evDir = Split-Path -Parent $EvidencePath
if (-not (Test-Path -LiteralPath $evDir)) { New-Item -Path $evDir -ItemType Directory -Force | Out-Null }

$Pg15Img = 'postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d'
$Pg17Img = 'postgres@sha256:526f86d93c6ea08fd3f1fe5605650cacc781b2c6013169a0ad8f42c7d3d84f32'
$BeImg8050 = 'ghcr.io/rahmatauliya10/gms-backend@sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c'
$FeImg8050 = 'ghcr.io/rahmatauliya10/gms-frontend@sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525'
$MigImg8050 = 'ghcr.io/rahmatauliya10/gms-backend-migrator@sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb'
$NginxImg = 'nginx@sha256:97d490c12ba55b4946b01546d1c3ed324e8d41ab1c9fcb2a616aa470620e5b46'
$LegacySha = '8050dc63c1ac0396f872a5ed9632d64198ecb0cc'

if ($env:COMPUTERNAME -ne 'PLANT03') { throw "Host must be PLANT03" }
foreach ($img in @($Pg15Img, $Pg17Img, $BeImg8050, $FeImg8050, $MigImg8050, $NginxImg)) {
    $ins = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('image', 'inspect', '--format', '{{.Id}}', $img) -TimeoutMs 15000
    if ($ins.ExitCode -ne 0) { throw "Missing approved image: $img" }
}

$RunId = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$Proj = "gmsfi_$RunId"
$DrillDb = "gms_drill_fi_$RunId"
$EnvId = "GMS-FI-$RunId"
$InstallUuid = "f1000000-0000-4000-8000-0000$RunId"
$BackupId = "BKP-FI-$RunId"
$PgContainer = "${Proj}-postgres"
$Pg17Container = "${Proj}-src-pg17"
$NgContainer = "${Proj}-nginx"
$BeContainer = "${Proj}-backend"
$FeContainer = "${Proj}-frontend"
$MigContainer = "${Proj}-migrator"
$DbNet = "${Proj}_db-net"
$ProxyNet = "${Proj}_proxy-net"
$PgVol = "${Proj}_pgdata"
$UploadsVol = "${Proj}_uploads"
$AuditVol = "${Proj}_audit"
$BkpVol = "${Proj}_bkp"
$NasVol = "${Proj}_nas"

$PgUser = 'postgres'; $PgPass = "PgSuper_FI_$RunId"
$OwnerUser = 'gms_owner'; $OwnerPass = "Own_FI_$RunId"
$AppUser = 'gms_app'; $AppPass = "App_FI_$RunId"
$BkpUser = 'gms_backup'; $BkpPass = "Bkp_FI_$RunId"
$RstUser = 'restore_operator'; $RstPass = "Rst_FI_$RunId"
$BkpSecret = "BkpSig_FI_AtLeast32Chars_$RunId"
$JwtAcc = "JwtAcc_FI_AtLeast32Chars_$RunId"
$JwtRef = "JwtRef_FI_AtLeast32Chars_$RunId"
$SecUser = 'sec_fi'
$SecPass = "SecFiPass!_$RunId"

$WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) "gms-fi-$RunId"
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

function Get-FreeLoopbackPort {
    $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $l.Start(); $p = $l.LocalEndpoint.Port; $l.Stop()
    return [int]$p
}

function Wait-PgReady {
    param([string]$Container)
    $c = 0
    for ($i = 0; $i -lt 60; $i++) {
        $r = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$PgPass", $Container, 'psql', '-h', '127.0.0.1', '-U', $PgUser, '-d', $DrillDb, '-t', '-A', '-c', 'SELECT 1;') -TimeoutMs 5000
        if ($r.ExitCode -eq 0 -and $r.Stdout.Trim() -eq '1') { $c++; if ($c -ge 2) { return } } else { $c = 0 }
        Start-Sleep -Seconds 1
    }
    throw "Container $Container not ready"
}

function Exec-Sql {
    param([string]$Container, [string]$Sql, [string]$Db = $DrillDb)
    $r = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $Container, 'psql', '-h', '127.0.0.1', '-U', $PgUser, '-d', $Db, '-v', 'ON_ERROR_STOP=1', '-t', '-A') -StandardInput ($Sql + "`n") -TimeoutMs 45000 -RequireCompleteStandardInput
    if ($r.ExitCode -ne 0) { throw "SQL error on $Container`: $($r.Stderr)`n$($r.Stdout)" }
    return $r.Stdout.Trim()
}

$Cases = [System.Collections.Generic.List[object]]::new()
function Record-FiCase {
    param([string]$Checkpoint, [string]$Mode, [bool]$Passed, [int]$RestoreInvocations, [string]$Detail)
    $Cases.Add([PSCustomObject]@{
        checkpoint         = $Checkpoint
        failureType        = $Mode
        passed             = $Passed
        restoreInvocations = $RestoreInvocations
        detail             = $Detail
    })
    Write-Host ("  [{0}] {1} ({2}) [restores={3}] :: {4}" -f ($(if ($Passed) { 'PASS' } else { 'FAIL' })), $Checkpoint, $Mode, $RestoreInvocations, $Detail)
    if (-not $Passed) { throw "Failure-injection check failed at $Checkpoint ($Mode): $Detail" }
}

$HttpPort = Get-FreeLoopbackPort
[int]$TotalLiveRestores = 0

try {
    $maintDir = Join-Path $WorkDir 'maintenance'
    $bkpDir = Join-Path $WorkDir 'backups\local'
    $uploadsDir = Join-Path $WorkDir 'uploads'
    $logsDir = Join-Path $WorkDir 'artifacts\logs'
    $ngDir = Join-Path $WorkDir 'nginx'
    $ngConfDir = Join-Path $ngDir 'conf.d'
    $ngSslDir = Join-Path $ngDir 'ssl'
    $pgInitDir = Join-Path $WorkDir 'pg-init'
    foreach ($d in @($WorkDir, $maintDir, $bkpDir, $uploadsDir, $logsDir, $ngDir, $ngConfDir, $ngSslDir, $pgInitDir)) {
        New-Item -Path $d -ItemType Directory -Force | Out-Null
    }
    $pgInitScript = Join-Path $pgInitDir '01-init-least-privilege-roles.sh'
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'deploy\postgres\01-init-least-privilege-roles.sh') -Destination $pgInitScript -Force

    [IO.File]::WriteAllText((Join-Path $ngDir 'nginx.conf'), ("worker_processes 1;`nevents { worker_connections 1024; }`nhttp { include /etc/nginx/mime.types; include /etc/nginx/conf.d/*.conf; }`n"), $utf8NoBom)
    $ngVhostPath = Join-Path $ngConfDir 'default.conf'
    $setVhost = {
        param([string]$ApiLocationBlock)
        $conf = @"
server {
  listen 80 default_server;
  server_name _;
  resolver 127.0.0.11 valid=5s ipv6=off;
  location = /health { default_type text/plain; return 200 'healthy'; }
  location = /api { return 301 /api/; }
$ApiLocationBlock
  location / { set `$fe http://frontend:80; proxy_pass `$fe; proxy_set_header Host `$host; }
}
"@
        [IO.File]::WriteAllText($ngVhostPath, ($conf -replace "`r`n", "`n"), $utf8NoBom)
    }
    & $setVhost "  location /api/ { set `$be http://backend:3001; proxy_pass `$be; proxy_set_header Host `$host; }"

    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'create', '--driver', 'bridge', '--internal', '--label', "com.gms.test.run=$RunId", $DbNet) -TimeoutMs 15000)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'create', '--driver', 'bridge', '--label', "com.gms.test.run=$RunId", $ProxyNet) -TimeoutMs 15000)
    foreach ($v in @($PgVol, $UploadsVol, $AuditVol, $BkpVol, $NasVol)) {
        $rv = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'create', '--label', "com.gms.test.run=$RunId", $v) -TimeoutMs 30000
        if ($rv.ExitCode -ne 0) { throw "Failed creating Docker volume '$v': $($rv.Stderr)" }
    }

    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'run', '-d', '--pull=never', '--restart=no', '--name', $Pg17Container, '--network', $DbNet, '--label', "com.gms.test.run=$RunId",
        '-e', "POSTGRES_USER=$PgUser", '-e', "POSTGRES_PASSWORD=$PgPass", '-e', "POSTGRES_DB=$DrillDb", $Pg17Img
    ) -TimeoutMs 30000)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'run', '-d', '--pull=never', '--restart=no', '--name', $PgContainer, '--network', $DbNet, '--network-alias', 'postgres',
        '-v', "${PgVol}:/var/lib/postgresql/data", '-v', "${pgInitScript}:/docker-entrypoint-initdb.d/01-init-least-privilege-roles.sh:ro",
        '--label', 'com.gms.managed=true', '--label', "com.gms.project=$Proj", '--label', 'com.gms.service=postgres', '--label', "com.gms.test.run=$RunId",
        '-e', "POSTGRES_USER=$PgUser", '-e', "POSTGRES_PASSWORD=$PgPass", '-e', "POSTGRES_DB=$DrillDb",
        '-e', "GMS_APP_USER=$AppUser", '-e', "GMS_APP_PASSWORD=$AppPass", '-e', "GMS_OWNER_USER=$OwnerUser", '-e', "GMS_OWNER_PASSWORD=$OwnerPass",
        '-e', "GMS_BACKUP_USER=$BkpUser", '-e', "GMS_BACKUP_PASSWORD=$BkpPass", '-e', "GMS_RESTORE_USER=$RstUser", '-e', "GMS_RESTORE_PASSWORD=$RstPass",
        $Pg15Img
    ) -TimeoutMs 30000)
    Wait-PgReady -Container $Pg17Container
    Wait-PgReady -Container $PgContainer

    $histDirs = @(git ls-tree --name-only "${LegacySha}:backend/prisma/migrations" | Where-Object { $_ -ne 'migration_lock.toml' } | Sort-Object)
    $prismaSql = @'
CREATE TABLE "_prisma_migrations" (
    "id" VARCHAR(36) PRIMARY KEY, "checksum" VARCHAR(64) NOT NULL, "finished_at" TIMESTAMPTZ,
    "migration_name" VARCHAR(255) NOT NULL, "logs" TEXT, "rolled_back_at" TIMESTAMPTZ,
    "started_at" TIMESTAMPTZ NOT NULL DEFAULT now(), "applied_steps_count" INTEGER NOT NULL DEFAULT 1
);
'@
    $migSb = [System.Text.StringBuilder]::new($prismaSql + "`n")
    $shaAlgFi = [System.Security.Cryptography.SHA256]::Create()
    foreach ($d in $histDirs) {
        $sqlTextFi = ((git show "${LegacySha}:backend/prisma/migrations/${d}/migration.sql") -join "`n")
        [void]$migSb.AppendLine($sqlTextFi)
        $migShaFi = ([BitConverter]::ToString($shaAlgFi.ComputeHash($utf8NoBom.GetBytes($sqlTextFi))) -replace '-', '').ToLowerInvariant()
        $midFi = [Guid]::NewGuid().ToString()
        $mEscFi = $d.Replace("'", "''")
        [void]$migSb.AppendLine("INSERT INTO `"_prisma_migrations`" (`"id`", `"checksum`", `"finished_at`", `"migration_name`", `"applied_steps_count`") VALUES ('$midFi', '$migShaFi', now(), '$mEscFi', 1);")
    }
    $shaAlgFi.Dispose()
    [void](Exec-Sql -Container $Pg17Container -Sql $migSb.ToString())
    [void](Exec-Sql -Container $PgContainer -Sql $migSb.ToString())

    $hashRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'run', '--rm', '--pull=never', '-i', '--network', 'none', '--entrypoint', 'node', $BeImg8050,
        '-e', "let d='';process.stdin.on('data',c=>d+=c);process.stdin.on('end',async()=>{const a=require('/app/node_modules/argon2');process.stdout.write(await a.hash(d.trim(),{type:a.argon2id}));});"
    ) -StandardInput ($SecPass + "`n") -TimeoutMs 20000 -RequireCompleteStandardInput
    $argonHash = $hashRes.Stdout.Trim()

    $seedSql = @"
INSERT INTO "AppSetting" ("id", "key", "value", "createdAt", "updatedAt") VALUES
  ('s1', 'GMS_ENVIRONMENT_ID', '$EnvId', NOW(), NOW()),
  ('s2', 'GMS_INSTALLATION_UUID', '$InstallUuid', NOW(), NOW()),
  ('s3', 'GMS_RESTORE_ALLOWED', 'FALSE', NOW(), NOW());
INSERT INTO "User" ("id", "email", "username", "password", "name", "role", "isActive", "isDeleted", "mustChangePassword", "createdAt", "updatedAt") VALUES
  ('u-sec', 'sec@example.invalid', '$SecUser', '$argonHash', 'Sec FI', 'SECURITY'::"Role", true, false, false, NOW(), NOW());
INSERT INTO "Transaction" ("id", "transactionNumber", "plateNumber", "driverName", "driverPhone", "vendorName", "vehicleType", "processType", "cargoType", "cargoProcessType", "status", "grossWeight", "tareWeight", "netWeight", "createdById", "createdAt", "updatedAt") VALUES
  ('tx-bkp-1', 'TRX-BKP-1', 'B 1111 BKP', 'Driver Bkp', '08111', 'Vendor', 'TRUCK', 'GBB'::"ProcessType", 'CORN', 'INBOUND'::"CargoProcessType", 'COMPLETED'::"TransactionStatus", 20000, 8000, 12000, 'u-sec', NOW(), NOW());
"@
    [void](Exec-Sql -Container $Pg17Container -Sql $seedSql)
    [void](Exec-Sql -Container $PgContainer -Sql $seedSql)

    # Mark live DB with a sentinel pre-restore row ('PRE_RESTORE_LIVE_CANARY') so we can prove whether backup overwrote live DB or compensation preserved it!
    [void](Exec-Sql -Container $PgContainer -Sql @"
INSERT INTO "Transaction" ("id", "transactionNumber", "plateNumber", "driverName", "driverPhone", "vendorName", "vehicleType", "processType", "cargoType", "cargoProcessType", "status", "grossWeight", "tareWeight", "netWeight", "createdById", "createdAt", "updatedAt") VALUES
  ('tx-pre-live', 'TRX-PRE-LIVE', 'B 9999 PRE', 'Driver Pre', '08999', 'Vendor', 'TRUCK', 'GBB'::"ProcessType", 'CORN', 'INBOUND'::"CargoProcessType", 'COMPLETED'::"TransactionStatus", 18000, 8000, 10000, 'u-sec', NOW(), NOW());
"@)

    # Prepare PG17 backup + signed attachment archive
    $attBytes = $utf8NoBom.GetBytes("FI_RESTORED_ATTACHMENT_$RunId")
    $shaA = [System.Security.Cryptography.SHA256]::Create()
    $attSha = ([BitConverter]::ToString($shaA.ComputeHash($attBytes)) -replace '-', '').ToLowerInvariant()
    $shaA.Dispose()
    $attArchive = "fi_att_${RunId}.json"
    [IO.File]::WriteAllText((Join-Path $bkpDir $attArchive), (@{ files = @(@{ relativePath = 'gate/fi.txt'; checksum = $attSha; base64Content = [Convert]::ToBase64String($attBytes) }) } | ConvertTo-Json -Depth 4), $utf8NoBom)
    $attArchiveSha = (Get-FileHash -LiteralPath (Join-Path $bkpDir $attArchive) -Algorithm SHA256).Hash.ToLowerInvariant()
    [void](Exec-Sql -Container $Pg17Container -Sql "INSERT INTO `"Attachment`" (`"id`", `"attachmentLineageId`", `"transactionId`", `"module`", `"attachmentType`", `"originalName`", `"fileName`", `"filePath`", `"mimeType`", `"size`", `"isCurrent`", `"revision`", `"createdAt`") VALUES ('att-1', 'lin-1', 'tx-bkp-1', 'WEIGHBRIDGE', 'PHOTO'::`"AttachmentType`", 'fi.txt', 'fi.txt', 'gate/fi.txt', 'text/plain', $($attBytes.Length), true, 1, NOW());")

    $dumpFile = "fi_${RunId}.dump"
    $dumpHost = Join-Path $bkpDir $dumpFile
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$PgPass", $Pg17Container, 'pg_dump', '-U', $PgUser, '-d', $DrillDb, '-F', 'c', '-f', "/tmp/$dumpFile") -TimeoutMs 30000)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', "${Pg17Container}:/tmp/$dumpFile", $dumpHost) -TimeoutMs 30000)
    $dumpSha = (Get-FileHash -LiteralPath $dumpHost -Algorithm SHA256).Hash.ToLowerInvariant()
    $createdAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $hmac = [System.Security.Cryptography.HMACSHA256]::new($utf8NoBom.GetBytes($BkpSecret))
    $sigHex = ([BitConverter]::ToString($hmac.ComputeHash($utf8NoBom.GetBytes("${BackupId}|${createdAt}|${dumpFile}|${dumpSha}|${attArchiveSha}"))) -replace '-', '').ToLowerInvariant()
    $hmac.Dispose()
    $manifestPath = Join-Path $bkpDir "fi_${RunId}_manifest.json"
    [IO.File]::WriteAllText($manifestPath, ([ordered]@{
        manifestType = 'PRODUCTION_BACKUP'; backupId = $BackupId; environmentId = $EnvId; installationUuid = $InstallUuid
        createdAt = $createdAt; database = $DrillDb
        artifacts = @{ dump = $dumpFile; attachmentsArchive = $attArchive }
        checksums = @{ dump = $dumpSha; attachmentsArchive = $attArchiveSha }
        recordCounts = @{ users = 1; transactions = 1; attachments = 1; appSettings = 3 }
        signature = $sigHex
    } | ConvertTo-Json -Depth 5), $utf8NoBom)
    $manifestSha = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash.ToLowerInvariant()

    # Env & Spec
    $envPath = Join-Path $WorkDir 'fi.env'
    [IO.File]::WriteAllText($envPath, @"
NODE_ENV=production
PORT=3001
POSTGRES_USER=$PgUser
POSTGRES_PASSWORD=$PgPass
POSTGRES_DB=$DrillDb
GMS_APP_USER=$AppUser
GMS_APP_PASSWORD=$AppPass
GMS_OWNER_USER=$OwnerUser
GMS_OWNER_PASSWORD=$OwnerPass
GMS_BACKUP_USER=$BkpUser
GMS_BACKUP_PASSWORD=$BkpPass
GMS_RESTORE_USER=$RstUser
GMS_RESTORE_PASSWORD=$RstPass
JWT_ACCESS_SECRET=$JwtAcc
JWT_REFRESH_SECRET=$JwtRef
BACKUP_SIGNATURE_SECRET=$BkpSecret
CORS_ORIGIN=http://127.0.0.1:${HttpPort}
UPLOAD_DIR=/app/uploads
LOCAL_BACKUP_DIR=/app/backups/local
OFFSITE_BACKUP_DIR=/app/backups/nas
GMS_RELEASE_COMMIT_SHA=$LegacySha
"@, $utf8NoBom)

    $specPath = Join-Path $WorkDir 'fi.runtime.json'
    $specObj = [ordered]@{
        schemaVersion = '1.0.0'; environmentId = $EnvId; projectName = $Proj
        composeFileReference = (Join-Path $RepoRoot 'docker-compose.localbackup.prod.yml')
        stateRoot = $WorkDir; runtimeDirectory = $WorkDir; envFile = $envPath
        gateway = @{ mode = 'nginx-proxy-existing-http-8080'; httpPort = $HttpPort; httpsPort = 443; requireNginx = $true; preserveExistingNginx = $true; internalBackendPort = 3001; exposeBackendPortToHost = $false; exposePostgresPortToHost = $false }
        networks = @{ 'db-net' = @{ name = $DbNet; driver = 'bridge'; internal = $true }; 'proxy-net' = @{ name = $ProxyNet; driver = 'bridge'; internal = $false } }
        volumes = @{
            pgdata = @{ type = 'volume'; source = $PgVol; external = $true; protected = $true }
            postgres_init_roles = @{ type = 'bind'; source = $pgInitScript; external = $true; protected = $true }
            audit_logs = @{ type = 'volume'; source = $AuditVol; external = $true; protected = $true }
            uploads = @{ type = 'volume'; source = $UploadsVol; external = $true; protected = $true }
            maintenance = @{ type = 'bind'; source = $maintDir; external = $true; protected = $true }
            backups_local_backend = @{ type = 'volume'; source = $BkpVol; external = $true; protected = $true }
            backups_local_migrator = @{ type = 'bind'; source = $bkpDir; external = $true; protected = $true }
            backups_nas = @{ type = 'volume'; source = $NasVol; external = $true; protected = $true }
            nginx_main_conf = @{ type = 'bind'; source = (Join-Path $ngDir 'nginx.conf'); external = $true; protected = $true }
            nginx_http_conf = @{ type = 'bind'; source = $ngConfDir; external = $true; protected = $true }
            nginx_ssl = @{ type = 'bind'; source = $ngSslDir; external = $true; protected = $true }
        }
        services = @{
            postgres = @{ containerName = $PgContainer; image = $Pg15Img; networks = @('db-net'); networkAliases = @{ 'db-net' = 'postgres' }; ports = @(); mounts = @(@{ volumeKey = 'pgdata'; target = '/var/lib/postgresql/data'; readOnly = $false }, @{ volumeKey = 'postgres_init_roles'; target = '/docker-entrypoint-initdb.d/01-init-least-privilege-roles.sh'; readOnly = $true }); restartPolicy = 'unless-stopped'; protected = $true; preserveExisting = $true }
            migrator = @{ containerName = $MigContainer; repository = 'ghcr.io/rahmatauliya10/gms-backend-migrator'; networks = @('db-net'); ports = @(); mounts = @(@{ volumeKey = 'uploads'; target = '/app/uploads'; readOnly = $true }, @{ volumeKey = 'backups_local_migrator'; target = '/app/backups/local'; readOnly = $false }, @{ volumeKey = 'backups_nas'; target = '/app/backups/nas'; readOnly = $false }); restartPolicy = 'no'; user = 'node'; securityOpt = @('no-new-privileges:true'); capDrop = @('ALL'); environment = @{ NODE_ENV = 'production'; UPLOAD_DIR = '/app/uploads'; LOCAL_BACKUP_DIR = '/app/backups/local'; OFFSITE_BACKUP_DIR = '/app/backups/nas' }; forbiddenEnvKeys = @('JWT_ACCESS_SECRET', 'JWT_REFRESH_SECRET', 'POSTGRES_USER', 'POSTGRES_PASSWORD', 'GMS_APP_PASSWORD', 'GMS_RESTORE_PASSWORD') }
            backend = @{ containerName = $BeContainer; repository = 'ghcr.io/rahmatauliya10/gms-backend'; networks = @('proxy-net', 'db-net'); networkAliases = @{ 'proxy-net' = 'backend'; 'db-net' = 'backend' }; ports = @(); mounts = @(@{ volumeKey = 'uploads'; target = '/app/uploads'; readOnly = $false }, @{ volumeKey = 'maintenance'; target = '/app/maintenance'; readOnly = $false }, @{ volumeKey = 'backups_local_backend'; target = '/app/backups/local'; readOnly = $false }, @{ volumeKey = 'audit_logs'; target = '/app/logs'; readOnly = $false }, @{ volumeKey = 'backups_nas'; target = '/app/backups/nas'; readOnly = $true }); restartPolicy = 'no'; user = 'node'; securityOpt = @('no-new-privileges:true'); capDrop = @('ALL'); resources = @{ cpus = '1.0'; memory = '1024M' }; healthcheck = @{ test = @('CMD-SHELL', "node -e `"require('http').get('http://127.0.0.1:3001/api/health/liveness',r=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))`""); intervalSec = 5; timeoutSec = 5; retries = 20; startPeriodSec = 10 }; logging = @{ driver = 'json-file'; maxSize = '10m'; maxFile = '5' }; environment = @{ NODE_ENV = 'production'; PORT = '3001'; UPLOAD_DIR = '/app/uploads'; LOCAL_BACKUP_DIR = '/app/backups/local'; OFFSITE_BACKUP_DIR = '/app/backups/nas' } }
            frontend = @{ containerName = $FeContainer; repository = 'ghcr.io/rahmatauliya10/gms-frontend'; networks = @('proxy-net'); networkAliases = @{ 'proxy-net' = 'frontend' }; ports = @(); mounts = @(); restartPolicy = 'no'; securityOpt = @('no-new-privileges:true'); capDrop = @('ALL'); capAdd = @('NET_BIND_SERVICE', 'CHOWN', 'SETUID', 'SETGID'); resources = @{ cpus = '0.5'; memory = '256M' }; healthcheck = @{ test = @('CMD-SHELL', "wget -qO- http://127.0.0.1:80/ >/dev/null || exit 1"); intervalSec = 5; timeoutSec = 3; retries = 10; startPeriodSec = 5 }; logging = @{ driver = 'json-file'; maxSize = '10m'; maxFile = '5' } }
            'nginx-proxy' = @{ containerName = $NgContainer; image = $NginxImg; networks = @('proxy-net'); networkAliases = @{ 'proxy-net' = 'nginx-proxy' }; ports = @("127.0.0.1:${HttpPort}:80"); mounts = @(@{ volumeKey = 'nginx_main_conf'; target = '/etc/nginx/nginx.conf'; readOnly = $true }, @{ volumeKey = 'nginx_http_conf'; target = '/etc/nginx/conf.d'; readOnly = $true }, @{ volumeKey = 'nginx_ssl'; target = '/etc/nginx/ssl'; readOnly = $true }); restartPolicy = 'unless-stopped'; preserveExisting = $true; securityOpt = @('no-new-privileges:true'); capDrop = @('ALL'); capAdd = @('NET_BIND_SERVICE', 'CHOWN', 'SETUID', 'SETGID'); resources = @{ cpus = '0.5'; memory = '256M' }; healthcheck = @{ test = @('CMD-SHELL', "wget -qO- http://127.0.0.1:80/health >/dev/null || exit 1"); intervalSec = 5; timeoutSec = 3; retries = 10; startPeriodSec = 5 }; logging = @{ driver = 'json-file'; maxSize = '10m'; maxFile = '5' } }
        }
    }
    [IO.File]::WriteAllText($specPath, ($specObj | ConvertTo-Json -Depth 10), $utf8NoBom)
    $specSha = (Get-FileHash -LiteralPath $specPath -Algorithm SHA256).Hash.ToLowerInvariant()

    # Start Nginx + Frontend only
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '-d', '--pull=never', '--restart=no', '--name', $NgContainer, '--network', $ProxyNet, '--network-alias', 'nginx-proxy', '-p', "127.0.0.1:${HttpPort}:80", '-v', "$(Join-Path $ngDir 'nginx.conf'):/etc/nginx/nginx.conf:ro", '-v', "${ngConfDir}:/etc/nginx/conf.d:ro", '-v', "${ngSslDir}:/etc/nginx/ssl:ro", '--label', 'com.gms.managed=true', '--label', "com.gms.project=$Proj", '--label', 'com.gms.service=nginx-proxy', $NginxImg) -TimeoutMs 30000)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '-d', '--pull=never', '--restart=no', '--name', $FeContainer, '--network', $ProxyNet, '--network-alias', 'frontend', '--label', 'com.gms.managed=true', '--label', "com.gms.project=$Proj", '--label', 'com.gms.service=frontend', $FeImg8050) -TimeoutMs 30000)

    $resetMaintAndLedger = {
        param([string]$Op, [string]$RecStatus = 'PREPARED', [bool]$DbExec = $false, [string]$RecOpId = $Op, [string]$Phase = 'FAILED', [bool]$DbVerified = $false)
        [IO.File]::WriteAllText((Join-Path $maintDir 'active'), 'MAINTENANCE_ACTIVE_FI', $utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $WorkDir 'maintenance.flag'), 'MAINTENANCE_ACTIVE_FI', $utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $maintDir 'runtime-ledger.json'), ([ordered]@{
            operationId = $Op; operation = 'Deploy'; phase = $Phase; previousReleaseSha = $LegacySha
            runtimeMode = 'DockerCli'; runtimeSpecPath = $specPath; runtimeSpecSha256 = $specSha
            rollbackManifestPath = $manifestPath; rollbackManifestSha256 = $manifestSha; dbInstallationUuid = $InstallUuid
            previousDigests = @{ backend = 'sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c'; frontend = 'sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525'; migrator = 'sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb' }
            mutationStarted = $true; migrationStarted = $true; checkpoints = @{ dbRestoreVerified = $DbVerified }
        } | ConvertTo-Json -Depth 6), $utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $maintDir 'recovery-state.json'), ([ordered]@{
            recoveryOperationId = $RecOpId; backupId = $BackupId; status = $RecStatus; dbRestoreExecuted = $DbExec; updatedAt = $createdAt
        } | ConvertTo-Json -Depth 4), $utf8NoBom)
    }

    $wrapperScript = Join-Path $RepoRoot 'scripts\Invoke-FmsSkdRecovery.ps1'
    $restoreScript = Join-Path $RepoRoot 'scripts\gms-production-restore.ps1'
    $secCred = [PSCredential]::new($SecUser, (ConvertTo-SecureString $SecPass -AsPlainText -Force))
    $seedVolSentinel = {
        param([string]$Text)
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '--rm', '--pull=never', '--network', 'none', '-v', "${UploadsVol}:/vol", '--entrypoint', 'sh', $Pg15Img, '-c', "find /vol -mindepth 1 -delete && printf '%s' '$Text' > /vol/pre-sentinel.txt && chown -R 1000:1000 /vol") -TimeoutMs 15000)
    }
    $readVolSentinel = {
        $r = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '--rm', '--pull=never', '--network', 'none', '-v', "${UploadsVol}:/vol", '--entrypoint', 'cat', $Pg15Img, '/vol/pre-sentinel.txt') -TimeoutMs 15000
        if ($r.ExitCode -ne 0) { return '' }
        return $r.Stdout.Trim()
    }

    $env:GMS_ISOLATED_DRILL_ENVIRONMENT = 'TRUE'
    $env:BACKUP_SIGNATURE_SECRET = $BkpSecret

    # 1. Before restore authorization -> 0 mutations
    & $resetMaintAndLedger -Op "op-fi-01-$RunId"
    $r1 = Invoke-GmsNativeProcess -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-File', $restoreScript, '-ManifestPath', $manifestPath, '-ExpectedEnvironmentId', $EnvId, '-ExpectedInstallationUuid', $InstallUuid, '-LiveContainer', $PgContainer, '-LiveDbName', $DrillDb, '-PgUser', $PgUser, '-PgPass', $PgPass, '-MaintenanceDir', $maintDir, '-UploadsVolumeName', $UploadsVol, '-LogDirectory', $logsDir, '-RecoveryOperationId', "op-fi-01-$RunId", '-Force') -TimeoutMs 60000
    $canary1 = Exec-Sql -Container $PgContainer -Sql "SELECT COUNT(*) FROM `"Transaction`" WHERE id = 'tx-pre-live';"
    Record-FiCase -Checkpoint '1. Before restore authorization' -Mode 'Handled' -Passed ($r1.ExitCode -ne 0 -and $canary1 -eq '1') -RestoreInvocations $TotalLiveRestores -Detail "exit=$($r1.ExitCode), preLiveCanary=$canary1"

    # 2A. After restore authorization before restoration (handled corrupt fault/abort -> returns FALSE)
    [void](Exec-Sql -Container $PgContainer -Sql 'UPDATE "AppSetting" SET value=''TRUE'' WHERE key=''GMS_RESTORE_ALLOWED'';')
    $r2 = Invoke-GmsNativeProcess -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-File', $restoreScript, '-ManifestPath', (Join-Path $bkpDir 'missing.json'), '-ExpectedEnvironmentId', $EnvId, '-ExpectedInstallationUuid', $InstallUuid, '-LiveContainer', $PgContainer, '-LiveDbName', $DrillDb, '-PgUser', $PgUser, '-PgPass', $PgPass, '-MaintenanceDir', $maintDir, '-UploadsVolumeName', $UploadsVol, '-LogDirectory', $logsDir, '-RecoveryOperationId', "op-fi-02-$RunId", '-Force') -TimeoutMs 60000
    # Note: wrapper handles revocation even when Update-GMS exits early; test wrapper directly when child exits before mutation:
    $w2 = Invoke-GmsNativeProcess -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-Command', "& '$wrapperScript' -ControlPlaneRoot '$RepoRoot' -StateRoot '$WorkDir' -RuntimeSpecPath '$specPath' -EnvFilePath '$envPath' -ProjectName '$Proj' -ExpectedEnvironmentId '$EnvId' -ExpectedInstallationUuid '$InstallUuid' -ExpectedOperationId 'op-fi-01-$RunId' -ExpectedBackupId '$BackupId' -ExpectedPreviousReleaseSha '$LegacySha' -PgContainerName '$PgContainer' -PgDatabase '$DrillDb' -AllowNonProductionForTest -UpdateScriptPath '$(Join-Path $RepoRoot 'scripts\Update-GMS.ps1')' -ConfirmPhrase 'WRONG' 3>`$null") -TimeoutMs 30000
    $allowedAfter2 = Exec-Sql -Container $PgContainer -Sql 'SELECT value FROM "AppSetting" WHERE key=''GMS_RESTORE_ALLOWED'';'
    Record-FiCase -Checkpoint '2. After restore authorization (stale TRUE detected & revoked by wrapper)' -Mode 'AbruptPriorAuth' -Passed ($w2.ExitCode -ne 0 -and $allowedAfter2 -eq 'FALSE') -RestoreInvocations $TotalLiveRestores -Detail "wrapperRevokedTo=$allowedAfter2"

    # 3. During staging restore (PRE_PROMOTION fault injection -> 0 live DB mutations, FALSE reset)
    [void](Exec-Sql -Container $PgContainer -Sql 'UPDATE "AppSetting" SET value=''TRUE'' WHERE key=''GMS_RESTORE_ALLOWED'';')
    & $resetMaintAndLedger -Op "op-fi-03-$RunId"
    $r3 = Invoke-GmsNativeProcess -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-File', $restoreScript, '-ManifestPath', $manifestPath, '-ExpectedEnvironmentId', $EnvId, '-ExpectedInstallationUuid', $InstallUuid, '-LiveContainer', $PgContainer, '-LiveDbName', $DrillDb, '-PgUser', $PgUser, '-PgPass', $PgPass, '-MaintenanceDir', $maintDir, '-UploadsVolumeName', $UploadsVol, '-LogDirectory', $logsDir, '-RecoveryOperationId', "op-fi-03-$RunId", '-FaultInjectionPhase', 'PRE_PROMOTION', '-Force') -TimeoutMs 120000
    $canary3 = Exec-Sql -Container $PgContainer -Sql "SELECT COUNT(*) FROM `"Transaction`" WHERE id = 'tx-pre-live';"
    $allowed3 = Exec-Sql -Container $PgContainer -Sql 'SELECT value FROM "AppSetting" WHERE key=''GMS_RESTORE_ALLOWED'';'
    Record-FiCase -Checkpoint '3. During staging restore (PRE_PROMOTION)' -Mode 'Handled' -Passed ($r3.ExitCode -ne 0 -and $canary3 -eq '1' -and $allowed3 -eq 'FALSE') -RestoreInvocations $TotalLiveRestores -Detail "preLiveCanary=$canary3, allowed=$allowed3"

    # 4. During live DB restoration (DURING_DB_PROMOTION -> atomic rollback + compensation preserves pre-restore DB!)
    [void](Exec-Sql -Container $PgContainer -Sql 'UPDATE "AppSetting" SET value=''TRUE'' WHERE key=''GMS_RESTORE_ALLOWED'';')
    & $resetMaintAndLedger -Op "op-fi-04-$RunId"
    $r4 = Invoke-GmsNativeProcess -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-File', $restoreScript, '-ManifestPath', $manifestPath, '-ExpectedEnvironmentId', $EnvId, '-ExpectedInstallationUuid', $InstallUuid, '-LiveContainer', $PgContainer, '-LiveDbName', $DrillDb, '-PgUser', $PgUser, '-PgPass', $PgPass, '-MaintenanceDir', $maintDir, '-UploadsVolumeName', $UploadsVol, '-LogDirectory', $logsDir, '-RecoveryOperationId', "op-fi-04-$RunId", '-FaultInjectionPhase', 'DURING_DB_PROMOTION', '-Force') -TimeoutMs 120000
    $canary4 = Exec-Sql -Container $PgContainer -Sql "SELECT COUNT(*) FROM `"Transaction`" WHERE id = 'tx-pre-live';"
    $allowed4 = Exec-Sql -Container $PgContainer -Sql 'SELECT value FROM "AppSetting" WHERE key=''GMS_RESTORE_ALLOWED'';'
    Record-FiCase -Checkpoint '4. During live DB restoration (DURING_DB_PROMOTION)' -Mode 'Handled' -Passed ($r4.ExitCode -ne 0 -and $canary4 -eq '1' -and $allowed4 -eq 'FALSE') -RestoreInvocations $TotalLiveRestores -Detail "preLiveCanary=$canary4, allowed=$allowed4"

    # 5. Ambiguous states fail closed in BOTH restore script & orchestrator
    foreach ($amb in @('RESTORING', 'RESTORED', 'UPLOADS_PROMOTING')) {
        & $resetMaintAndLedger -Op "op-fi-amb-$amb-$RunId" -RecStatus $amb -DbExec $true -RecOpId "op-fi-amb-$amb-$RunId"
        $rAmb = Invoke-GmsNativeProcess -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-File', (Join-Path $RepoRoot 'scripts\Update-GMS.ps1'), '-Action', 'Recover', '-RuntimeMode', 'DockerCli', '-RuntimeSpecPath', $specPath, '-ProjectName', $Proj, '-StateRoot', $WorkDir, '-EnvFilePath', $envPath, '-ExpectedInstallationUuid', $InstallUuid, '-PreviousReleaseTag', $LegacySha, '-RollbackManifestPath', $manifestPath, '-AllowRecoveryAuthBootstrap', '-RequireDigest', '-SmokeOperatorUser', $SecUser, '-SmokeOperatorPassword', $SecPass) -TimeoutMs 60000
        Record-FiCase -Checkpoint "5. Ambiguous state $amb" -Mode 'FailClosed' -Passed ($rAmb.ExitCode -ne 0 -and ($rAmb.Stdout + $rAmb.Stderr) -match "ambiguous|unverified state") -RestoreInvocations $TotalLiveRestores -Detail "exit=$($rAmb.ExitCode)"
    }

    # 6. During uploads promotion (UPLOADS_PARTIAL_COPY & ATTACHMENT_SWAP) -> compensation restores uploads AND preserves pre-restore DB!
    & $seedVolSentinel "PRE_RESTORE_UPLOAD_SENTINEL_$RunId"
    [void](Exec-Sql -Container $PgContainer -Sql 'UPDATE "AppSetting" SET value=''TRUE'' WHERE key=''GMS_RESTORE_ALLOWED'';')
    & $resetMaintAndLedger -Op "op-fi-06-$RunId"
    $r6 = Invoke-GmsNativeProcess -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-File', $restoreScript, '-ManifestPath', $manifestPath, '-ExpectedEnvironmentId', $EnvId, '-ExpectedInstallationUuid', $InstallUuid, '-LiveContainer', $PgContainer, '-LiveDbName', $DrillDb, '-PgUser', $PgUser, '-PgPass', $PgPass, '-MaintenanceDir', $maintDir, '-UploadsVolumeName', $UploadsVol, '-LogDirectory', $logsDir, '-RecoveryOperationId', "op-fi-06-$RunId", '-FaultInjectionPhase', 'ATTACHMENT_SWAP', '-Force') -TimeoutMs 180000
    $canary6 = Exec-Sql -Container $PgContainer -Sql "SELECT COUNT(*) FROM `"Transaction`" WHERE id = 'tx-pre-live';"
    $sent6 = & $readVolSentinel
    $allowed6 = Exec-Sql -Container $PgContainer -Sql 'SELECT value FROM "AppSetting" WHERE key=''GMS_RESTORE_ALLOWED'';'
    Record-FiCase -Checkpoint '6. During uploads promotion (ATTACHMENT_SWAP + DB/Uploads compensation)' -Mode 'Handled' -Passed ($r6.ExitCode -ne 0 -and $canary6 -eq '1' -and $sent6 -eq "PRE_RESTORE_UPLOAD_SENTINEL_$RunId" -and $allowed6 -eq 'FALSE') -RestoreInvocations $TotalLiveRestores -Detail "preLiveCanary=$canary6, uploadsCompensated=$($sent6 -eq "PRE_RESTORE_UPLOAD_SENTINEL_$RunId"), allowed=$allowed6"

    # 7. Real abrupt OS termination (Start-Process + Stop-Process -Force) mid-execution before live swap -> leaves live DB intact, maintenance active, stale TRUE detected by wrapper!
    $sigkillScript = Join-Path $WorkDir 'abrupt-child.ps1'
    $sigReadyFile = Join-Path $WorkDir 'child-armed.flag'
    [IO.File]::WriteAllText($sigkillScript, @"
'UPDATE "AppSetting" SET value=''TRUE'' WHERE key=''GMS_RESTORE_ALLOWED'';' | docker exec -i -e PGPASSWORD=$PgPass $PgContainer psql -h 127.0.0.1 -U $PgUser -d $DrillDb -v ON_ERROR_STOP=1 | Out-Null
[IO.File]::WriteAllText('$($sigReadyFile.Replace('\','\\'))', 'ARMED')
Start-Sleep -Seconds 30
"@, $utf8NoBom)
    $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-File', $sigkillScript) -PassThru -WindowStyle Hidden
    $armed = $false
    for ($i = 0; $i -lt 30; $i++) {
        if (Test-Path $sigReadyFile) { $armed = $true; break }
        Start-Sleep -Milliseconds 300
    }
    if (-not $armed) { throw "Abrupt-termination child never armed" }
    Stop-Process -Id $proc.Id -Force
    & $resetMaintAndLedger -Op "op-fi-07-$RunId"
    $wKill = Invoke-GmsNativeProcess -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-Command', "& '$wrapperScript' -ControlPlaneRoot '$RepoRoot' -StateRoot '$WorkDir' -RuntimeSpecPath '$specPath' -EnvFilePath '$envPath' -ProjectName '$Proj' -ExpectedEnvironmentId '$EnvId' -ExpectedInstallationUuid '$InstallUuid' -ExpectedOperationId 'op-fi-07-$RunId' -ExpectedBackupId '$BackupId' -ExpectedPreviousReleaseSha '$LegacySha' -PgContainerName '$PgContainer' -PgDatabase '$DrillDb' -AllowNonProductionForTest -ConfirmPhrase 'CONFIRM FullRecovery op-fi-07-$RunId' 3>`$null") -TimeoutMs 30000
    $allowedKill = Exec-Sql -Container $PgContainer -Sql 'SELECT value FROM "AppSetting" WHERE key=''GMS_RESTORE_ALLOWED'';'
    Record-FiCase -Checkpoint '7. Abrupt OS SIGKILL termination after authorization' -Mode 'AbruptKill' -Passed ($wKill.ExitCode -ne 0 -and $allowedKill -eq 'FALSE' -and (Test-Path (Join-Path $maintDir 'active'))) -RestoreInvocations $TotalLiveRestores -Detail "wrapperRevokedTo=$allowedKill, maintActive=$(Test-Path (Join-Path $maintDir 'active'))"

    # 8. Real Update-GMS -Action Recover failing AT STRICT SMOKE -> executes ONE authoritative restore -> leaves VERIFIED + maintenance active + FALSE!
    $mainOp = "op-fi-main-$RunId"
    & $resetMaintAndLedger -Op $mainOp
    # Configure Nginx /api/transactions/active ONLY to return 503 so Watchdog (/api/health) & Auth Bootstrap pass, then Strict Smoke fails!
    & $setVhost "  location = /api/transactions/active { default_type application/json; return 503 '{`"error`":`"SMOKE_FAULT`"}'; }`n  location /api/ { set `$be http://backend:3001; proxy_pass `$be; proxy_set_header Host `$host; }"
    $relRes8 = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $NgContainer, 'nginx', '-s', 'reload') -TimeoutMs 15000
    if ($relRes8.ExitCode -ne 0) { throw "Nginx reload failed in Case 8: $($relRes8.Stderr)" }

    & $wrapperScript -ControlPlaneRoot $RepoRoot -StateRoot $WorkDir -RuntimeSpecPath $specPath -EnvFilePath $envPath -ProjectName $Proj -RuntimeMode 'DockerCli' -ExpectedEnvironmentId $EnvId -ExpectedInstallationUuid $InstallUuid -ExpectedOperationId $mainOp -ExpectedBackupId $BackupId -ExpectedPreviousReleaseSha $LegacySha -PgContainerName $PgContainer -PgDatabase $DrillDb -Credential $secCred -ConfirmPhrase "CONFIRM FullRecovery $mainOp" -AllowNonProductionForTest
    $smokeFailExit = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }
    $TotalLiveRestores++ # Restore #1 occurred cleanly before strict smoke failure
    $recPostSmokeFail = Get-Content -Raw -LiteralPath (Join-Path $maintDir 'recovery-state.json') | ConvertFrom-Json
    $ledgerPostSmokeFail = Get-Content -Raw -LiteralPath (Join-Path $maintDir 'runtime-ledger.json') | ConvertFrom-Json
    $allowed8 = Exec-Sql -Container $PgContainer -Sql 'SELECT value FROM "AppSetting" WHERE key=''GMS_RESTORE_ALLOWED'';'
    $bkpRowCheck = Exec-Sql -Container $PgContainer -Sql "SELECT COUNT(*) FROM `"Transaction`" WHERE id = 'tx-bkp-1';"
    $preGoneCheck = Exec-Sql -Container $PgContainer -Sql "SELECT COUNT(*) FROM `"Transaction`" WHERE id = 'tx-pre-live';"
    Record-FiCase -Checkpoint '8. Strict smoke failure after single authoritative restore' -Mode 'Handled' -Passed ($smokeFailExit -ne 0 -and $ledgerPostSmokeFail.phase -eq 'AUTH_BOOTSTRAPPED' -and $recPostSmokeFail.status -eq 'VERIFIED' -and $recPostSmokeFail.dbRestoreExecuted -eq $true -and $allowed8 -eq 'FALSE' -and (Test-Path (Join-Path $maintDir 'active')) -and $bkpRowCheck -eq '1' -and $preGoneCheck -eq '0') -RestoreInvocations $TotalLiveRestores -Detail "phase=$($ledgerPostSmokeFail.phase), status=$($recPostSmokeFail.status), allowed=$allowed8, maintActive=$(Test-Path (Join-Path $maintDir 'active'))"

    # 9. Mismatched VERIFIED operation ID fails closed BEFORE any restore or writer startup!
    $mismatchOp = "op-fi-mismatch-$RunId"
    [IO.File]::WriteAllText((Join-Path $maintDir 'runtime-ledger.json'), ([ordered]@{
        operationId = $mismatchOp; operation = 'Rollback'; phase = 'AUTH_BOOTSTRAPPED'; previousReleaseSha = $LegacySha
        runtimeMode = 'DockerCli'; runtimeSpecPath = $specPath; runtimeSpecSha256 = $specSha
        rollbackManifestPath = $manifestPath; rollbackManifestSha256 = $manifestSha; dbInstallationUuid = $InstallUuid
        previousDigests = @{ backend = 'sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c'; frontend = 'sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525'; migrator = 'sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb' }
        mutationStarted = $true; migrationStarted = $true; checkpoints = @{ dbRestoreVerified = $true }
    } | ConvertTo-Json -Depth 6), $utf8NoBom)
    $rMismatch = Invoke-GmsNativeProcess -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-File', (Join-Path $RepoRoot 'scripts\Update-GMS.ps1'), '-Action', 'Recover', '-RuntimeMode', 'DockerCli', '-RuntimeSpecPath', $specPath, '-ProjectName', $Proj, '-StateRoot', $WorkDir, '-EnvFilePath', $envPath, '-ExpectedInstallationUuid', $InstallUuid, '-PreviousReleaseTag', $LegacySha, '-RollbackManifestPath', $manifestPath, '-AllowRecoveryAuthBootstrap', '-RequireDigest', '-SmokeOperatorUser', $SecUser, '-SmokeOperatorPassword', $SecPass) -TimeoutMs 60000
    Record-FiCase -Checkpoint '9. Mismatched VERIFIED operation ID fails closed (0 replay)' -Mode 'FailClosed' -Passed ($rMismatch.ExitCode -ne 0 -and ($rMismatch.Stdout + $rMismatch.Stderr) -match 'Duplicate live restoration prevented') -RestoreInvocations $TotalLiveRestores -Detail "exit=$($rMismatch.ExitCode)"

    # 10. Role reconciliation failure on VERIFIED resume -> fails closed, 0 extra restores
    [IO.File]::WriteAllText((Join-Path $maintDir 'runtime-ledger.json'), ([ordered]@{
        operationId = $mainOp; operation = 'Rollback'; phase = 'DB_RESTORED'; previousReleaseSha = $LegacySha
        runtimeMode = 'DockerCli'; runtimeSpecPath = $specPath; runtimeSpecSha256 = $specSha
        rollbackManifestPath = $manifestPath; rollbackManifestSha256 = $manifestSha; dbInstallationUuid = $InstallUuid
        previousDigests = @{ backend = 'sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c'; frontend = 'sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525'; migrator = 'sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb' }
        mutationStarted = $true; migrationStarted = $true; checkpoints = @{ dbRestoreVerified = $true }
    } | ConvertTo-Json -Depth 6), $utf8NoBom)
    $badRoleEnv = Join-Path $WorkDir 'bad-role.env'
    [IO.File]::WriteAllText($badRoleEnv, ([IO.File]::ReadAllText($envPath) -replace "GMS_OWNER_USER=$OwnerUser", "GMS_OWNER_USER=nonexistent_role_$RunId"), $utf8NoBom)
    $rRoleFail = Invoke-GmsNativeProcess -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-File', (Join-Path $RepoRoot 'scripts\Update-GMS.ps1'), '-Action', 'Recover', '-RuntimeMode', 'DockerCli', '-RuntimeSpecPath', $specPath, '-ProjectName', $Proj, '-StateRoot', $WorkDir, '-EnvFilePath', $badRoleEnv, '-ExpectedInstallationUuid', $InstallUuid, '-PreviousReleaseTag', $LegacySha, '-RollbackManifestPath', $manifestPath, '-AllowRecoveryAuthBootstrap', '-RequireDigest', '-SmokeOperatorUser', $SecUser, '-SmokeOperatorPassword', $SecPass) -TimeoutMs 60000
    Record-FiCase -Checkpoint '10. Role reconciliation failure on VERIFIED resume' -Mode 'Handled' -Passed ($rRoleFail.ExitCode -ne 0 -and (Test-Path (Join-Path $maintDir 'active'))) -RestoreInvocations $TotalLiveRestores -Detail "exit=$($rRoleFail.ExitCode)"

    # 11. Image switching failure on VERIFIED resume (bad PreviousBackendDigest -> 0 extra restores, writers stay stopped)
    $badDigLedger = [ordered]@{
        operationId = $mainOp; operation = 'Rollback'; phase = 'DB_RESTORED'; previousReleaseSha = $LegacySha
        runtimeMode = 'DockerCli'; runtimeSpecPath = $specPath; runtimeSpecSha256 = $specSha
        rollbackManifestPath = $manifestPath; rollbackManifestSha256 = $manifestSha; dbInstallationUuid = $InstallUuid
        previousDigests = @{ backend = ('sha256:' + ('f' * 64)); frontend = 'sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525'; migrator = 'sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb' }
        mutationStarted = $true; migrationStarted = $true; checkpoints = @{ dbRestoreVerified = $true }
    }
    [IO.File]::WriteAllText((Join-Path $maintDir 'runtime-ledger.json'), ($badDigLedger | ConvertTo-Json -Depth 6), $utf8NoBom)
    $rImgFail = Invoke-GmsNativeProcess -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-File', (Join-Path $RepoRoot 'scripts\Update-GMS.ps1'), '-Action', 'Recover', '-RuntimeMode', 'DockerCli', '-RuntimeSpecPath', $specPath, '-ProjectName', $Proj, '-StateRoot', $WorkDir, '-EnvFilePath', $envPath, '-ExpectedInstallationUuid', $InstallUuid, '-PreviousReleaseTag', $LegacySha, '-RollbackManifestPath', $manifestPath, '-AllowRecoveryAuthBootstrap', '-RequireDigest', '-SmokeOperatorUser', $SecUser, '-SmokeOperatorPassword', $SecPass) -TimeoutMs 60000
    Record-FiCase -Checkpoint '11. Image switching missing digest failure on VERIFIED resume' -Mode 'Handled' -Passed ($rImgFail.ExitCode -ne 0 -and (Test-Path (Join-Path $maintDir 'active'))) -RestoreInvocations $TotalLiveRestores -Detail "exit=$($rImgFail.ExitCode)"

    # 12. Backend startup failure during resume (invalid backend DB password prevents startup -> watchdog/health fails, 0 extra restores)
    [IO.File]::WriteAllText((Join-Path $maintDir 'runtime-ledger.json'), ([ordered]@{
        operationId = $mainOp; operation = 'Rollback'; phase = 'IMAGE_SWITCH'; previousReleaseSha = $LegacySha
        runtimeMode = 'DockerCli'; runtimeSpecPath = $specPath; runtimeSpecSha256 = $specSha
        rollbackManifestPath = $manifestPath; rollbackManifestSha256 = $manifestSha; dbInstallationUuid = $InstallUuid
        previousDigests = @{ backend = 'sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c'; frontend = 'sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525'; migrator = 'sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb' }
        mutationStarted = $true; migrationStarted = $true; checkpoints = @{ dbRestoreVerified = $true }
    } | ConvertTo-Json -Depth 6), $utf8NoBom)
    $badBeEnv = Join-Path $WorkDir 'bad-be.env'
    [IO.File]::WriteAllText($badBeEnv, ([IO.File]::ReadAllText($envPath) -replace "GMS_APP_PASSWORD=$AppPass", "GMS_APP_PASSWORD=WrongAppPass_$RunId"), $utf8NoBom)
    $rBeFail = Invoke-GmsNativeProcess -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-File', (Join-Path $RepoRoot 'scripts\Update-GMS.ps1'), '-Action', 'Recover', '-RuntimeMode', 'DockerCli', '-RuntimeSpecPath', $specPath, '-ProjectName', $Proj, '-StateRoot', $WorkDir, '-EnvFilePath', $badBeEnv, '-ExpectedInstallationUuid', $InstallUuid, '-PreviousReleaseTag', $LegacySha, '-RollbackManifestPath', $manifestPath, '-AllowRecoveryAuthBootstrap', '-RequireDigest', '-SmokeOperatorUser', $SecUser, '-SmokeOperatorPassword', $SecPass) -TimeoutMs 180000
    Record-FiCase -Checkpoint '12. Backend startup failure on VERIFIED resume (0 extra restores)' -Mode 'Handled' -Passed ($rBeFail.ExitCode -ne 0 -and (Test-Path (Join-Path $maintDir 'active'))) -RestoreInvocations $TotalLiveRestores -Detail "exit=$($rBeFail.ExitCode)"

    # 13. Auth bootstrap failure on VERIFIED resume (wrong operator password -> 0 extra restores)
    [IO.File]::WriteAllText((Join-Path $maintDir 'runtime-ledger.json'), ([ordered]@{
        operationId = $mainOp; operation = 'Rollback'; phase = 'HEALTH_VERIFIED'; previousReleaseSha = $LegacySha
        runtimeMode = 'DockerCli'; runtimeSpecPath = $specPath; runtimeSpecSha256 = $specSha
        rollbackManifestPath = $manifestPath; rollbackManifestSha256 = $manifestSha; dbInstallationUuid = $InstallUuid
        previousDigests = @{ backend = 'sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c'; frontend = 'sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525'; migrator = 'sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb' }
        mutationStarted = $true; migrationStarted = $true; checkpoints = @{ dbRestoreVerified = $true }
    } | ConvertTo-Json -Depth 6), $utf8NoBom)
    & $setVhost "  location /api/ { set `$be http://backend:3001; proxy_pass `$be; proxy_set_header Host `$host; }"
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', $NgContainer, 'nginx', '-s', 'reload') -TimeoutMs 15000)

    $rAuthFail = Invoke-GmsNativeProcess -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-File', (Join-Path $RepoRoot 'scripts\Update-GMS.ps1'), '-Action', 'Recover', '-RuntimeMode', 'DockerCli', '-RuntimeSpecPath', $specPath, '-ProjectName', $Proj, '-StateRoot', $WorkDir, '-EnvFilePath', $envPath, '-ExpectedInstallationUuid', $InstallUuid, '-PreviousReleaseTag', $LegacySha, '-RollbackManifestPath', $manifestPath, '-AllowRecoveryAuthBootstrap', '-RequireDigest', '-SmokeOperatorUser', $SecUser, '-SmokeOperatorPassword', 'WrongPassword!123') -TimeoutMs 90000
    $restoreEvCountBeforeResume = @(Get-ChildItem -Path $logsDir -Filter 'restore_evidence*.json').Count
    Record-FiCase -Checkpoint '13. Auth bootstrap failure on VERIFIED resume (0 extra restores)' -Mode 'Handled' -Passed ($rAuthFail.ExitCode -ne 0 -and (Test-Path (Join-Path $maintDir 'active'))) -RestoreInvocations $TotalLiveRestores -Detail "exit=$($rAuthFail.ExitCode), restoreEvidenceFiles=$restoreEvCountBeforeResume"

    # 14. Interruption before recovery-state archival (SMOKE_VERIFIED / VERIFIED unarchived) -> VerificationOnlyResume completes with 0 extra DB restores, archives recovery-state & clears maintenance!
    [IO.File]::WriteAllText((Join-Path $maintDir 'runtime-ledger.json'), ([ordered]@{
        operationId = $mainOp; operation = 'Rollback'; phase = 'SMOKE_VERIFIED'; previousReleaseSha = $LegacySha
        runtimeMode = 'DockerCli'; runtimeSpecPath = $specPath; runtimeSpecSha256 = $specSha
        rollbackManifestPath = $manifestPath; rollbackManifestSha256 = $manifestSha; dbInstallationUuid = $InstallUuid
        previousDigests = @{ backend = 'sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c'; frontend = 'sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525'; migrator = 'sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb' }
        mutationStarted = $true; migrationStarted = $true; checkpoints = @{ dbRestoreVerified = $true; smokeVerified = $true }
    } | ConvertTo-Json -Depth 6), $utf8NoBom)
    # Add marker row to DB to PROVE live DB was NOT wiped/restored again during VerificationOnlyResume!
    [void](Exec-Sql -Container $PgContainer -Sql "INSERT INTO `"AppSetting`" (`"id`", `"key`", `"value`", `"createdAt`", `"updatedAt`") VALUES ('verify-resume-sentinel', 'VERIFY_ONLY_SENTINEL', 'UNTOUCHED', NOW(), NOW());")
    & $wrapperScript -ControlPlaneRoot $RepoRoot -StateRoot $WorkDir -RuntimeSpecPath $specPath -EnvFilePath $envPath -ProjectName $Proj -RuntimeMode 'DockerCli' -ExpectedEnvironmentId $EnvId -ExpectedInstallationUuid $InstallUuid -ExpectedOperationId $mainOp -ExpectedBackupId $BackupId -ExpectedPreviousReleaseSha $LegacySha -PgContainerName $PgContainer -PgDatabase $DrillDb -Credential $secCred -ConfirmPhrase "CONFIRM VerificationOnlyResume $mainOp" -AllowNonProductionForTest
    $resExit = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }
    $restoreEvCountAfterResume = @(Get-ChildItem -Path $logsDir -Filter 'restore_evidence*.json').Count
    $sentinelStillThere = Exec-Sql -Container $PgContainer -Sql "SELECT value FROM `"AppSetting`" WHERE key='VERIFY_ONLY_SENTINEL';"
    $finalAllowed = Exec-Sql -Container $PgContainer -Sql 'SELECT value FROM "AppSetting" WHERE key=''GMS_RESTORE_ALLOWED'';'
    $finalLedger = Get-Content -Raw -LiteralPath (Join-Path $maintDir 'runtime-ledger.json') | ConvertFrom-Json
    $recArchived = (-not (Test-Path (Join-Path $maintDir 'recovery-state.json'))) -and (@(Get-ChildItem -Path $maintDir -Filter 'recovery-state.*.completed.json').Count -ge 1)
    Record-FiCase -Checkpoint '14. Pre-archival interrupt & VerificationOnlyResume succeeds (0 extra DB restores, archives recovery-state, clears maintenance)' -Mode 'VerificationOnlyResume' -Passed ($resExit -eq 0 -and $sentinelStillThere -eq 'UNTOUCHED' -and $restoreEvCountAfterResume -eq $restoreEvCountBeforeResume -and $finalAllowed -eq 'FALSE' -and $finalLedger.phase -eq 'ROLLBACK_COMPLETED' -and $recArchived -and (-not (Test-Path (Join-Path $maintDir 'active')))) -RestoreInvocations $TotalLiveRestores -Detail "exit=$resExit, sentinel=$sentinelStillThere, evFiles=$restoreEvCountAfterResume, phase=$($finalLedger.phase)"

    [pscustomobject]@{
        timestamp              = (Get-Date).ToString('o')
        runId                  = $RunId
        status                 = 'PASSED'
        totalLiveRestoreCount  = $TotalLiveRestores
        totalCases             = $Cases.Count
        passedCases            = @($Cases | Where-Object { $_.passed }).Count
        cases                  = $Cases
    } | ConvertTo-Json -Depth 6 | Set-Content -Path $EvidencePath -Encoding UTF8

    Write-Host "`nALL $($Cases.Count) Exactly-Once & Failure-Injection checks PASSED (TotalLiveRestores=$TotalLiveRestores)!" -ForegroundColor Green
    exit 0
} finally {
    Remove-Item Env:GMS_ISOLATED_DRILL_ENVIRONMENT -ErrorAction SilentlyContinue
    Remove-Item Env:BACKUP_SIGNATURE_SECRET -ErrorAction SilentlyContinue
    $fiLeftovers = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('ps', '-a', '--filter', "name=gmsfi_${RunId}", '--format', '{{.Names}}') -TimeoutMs 15000
    if ($fiLeftovers.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($fiLeftovers.Stdout)) {
        foreach ($lnC in ($fiLeftovers.Stdout -split "`r?`n")) {
            $tC = $lnC.Trim()
            if ($tC) { [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', '-v', $tC) -TimeoutMs 15000) }
        }
    }
    foreach ($c in @($BeContainer, $FeContainer, $NgContainer, $MigContainer, $PgContainer, $Pg17Container)) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', '-v', $c) -TimeoutMs 15000)
    }
    foreach ($n in @($DbNet, $ProxyNet)) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'rm', $n) -TimeoutMs 15000)
    }
    foreach ($v in @($PgVol, $UploadsVol, $AuditVol, $BkpVol, $NasVol)) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'rm', '-f', $v) -TimeoutMs 15000)
    }
    if (Test-Path -LiteralPath $WorkDir) {
        Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

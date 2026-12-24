# ==============================================================================
# GMS Isolated Windows Staging Rehearsal (True FMS-SKD End-to-End Orchestrator)
# ==============================================================================
# Replicates FMS-SKD topology safely in complete isolation without modifying
# live dev/prod containers (`gate-system-*`), live named volumes
# (`aplikasigatemanagementsystem_*`), or Windows security policies.
#
# Executes real orchestrator & operator scripts end-to-end:
# - Update-GMS.ps1 (-Action Preflight, -Action Plan, -Action Deploy, -Action Rollback, -Action Recover)
# - deploy-with-rollback.ps1 + verify-release-integrity.ps1
# - Official GHCR immutable image digests (8050dc6 baseline -> f56a1dd6 target -> 8050dc6 rollback)
# - Existing preserved Nginx HTTP gateway mode (nginx-proxy-existing-http-8080)
# - 5 named volumes + split migrator local backup + least-privilege DB roles (verify-least-privilege.ps1)
# - Real node scripts/run-predeploy-backup.js + npx prisma migrate deploy
# - prod-smoke-readonly.js --require-passed + full-stack GBB/GSP/GBJ E2E (ci-e2e-smoke.js)
# - Automated coordinated rollback invoking gms-production-restore.ps1 -UploadsVolumeName
# - Interrupted ledger hard-stop, concurrent lock rejection (Exit=3), & cold-boot Watchdog recovery
# ==============================================================================

param(
    [Parameter(Mandatory = $false)]
    [int]$StagingHttpPort = 18080,

    [Parameter(Mandatory = $false)]
    [string]$EvidenceOutputPath = "",

    [Parameter(Mandatory = $false)]
    [switch]$SkipImagePullIfPresent = $true,

    [Parameter(Mandatory = $false)]
    [string]$OfficialReleaseProofDir = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$global:LASTEXITCODE = 0

$RepoRoot = (Resolve-Path "$PSScriptRoot\..").Path
Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.Common.psm1") -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.Compose.psm1") -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot "runtime\Gms.Runtime.DockerCli.psm1") -Force -DisableNameChecking

if (-not $EvidenceOutputPath) {
    $EvidenceOutputPath = Join-Path $RepoRoot "artifacts\local-qualification\fms-skd-staging-rehearsal-evidence.json"
}

$RehearsalId = [System.Guid]::NewGuid().ToString('N').Substring(0, 6)
$StgPrefix = "gms_fmsskd_stg_$RehearsalId"
$StgRoot = Join-Path ([System.IO.Path]::GetTempPath()) $StgPrefix
New-Item -Path (Join-Path $StgRoot "maintenance") -ItemType Directory -Force | Out-Null
New-Item -Path (Join-Path $StgRoot "backups\local") -ItemType Directory -Force | Out-Null
New-Item -Path (Join-Path $StgRoot "deploy\releases") -ItemType Directory -Force | Out-Null
New-Item -Path (Join-Path $StgRoot "artifacts\logs") -ItemType Directory -Force | Out-Null
New-Item -Path (Join-Path $StgRoot "artifacts\release-proof") -ItemType Directory -Force | Out-Null
New-Item -Path (Join-Path $StgRoot "nginx-conf") -ItemType Directory -Force | Out-Null
New-Item -Path (Join-Path $StgRoot "postgres-init") -ItemType Directory -Force | Out-Null
New-Item -Path (Join-Path $StgRoot "state") -ItemType Directory -Force | Out-Null

Copy-Item -LiteralPath (Join-Path $RepoRoot "deploy\postgres\01-init-least-privilege-roles.sh") -Destination (Join-Path $StgRoot "postgres-init\01-init-least-privilege-roles.sh") -Force

$NgHttpConfDir = Join-Path $StgRoot "nginx-conf"
$NgMainConf = Join-Path $RepoRoot "deploy\nginx\nginx.conf"
Set-Content -LiteralPath (Join-Path $NgHttpConfDir "default.conf") -Value @"
server {
    listen 80;
    server_name _;

    resolver 127.0.0.11 valid=30s;
    resolver_timeout 5s;
    client_max_body_size 15M;

    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "DENY" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Permissions-Policy "camera=(), microphone=(), geolocation=(), payment=()" always;
    add_header Content-Security-Policy "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline' https://fonts.googleapis.com; font-src 'self' https://fonts.gstatic.com data:; img-src 'self' data: blob:; connect-src 'self' wss: https: ws:; frame-ancestors 'none'; base-uri 'self'; form-action 'self';" always;

    location /health {
        access_log off;
        add_header Content-Type text/plain;
        return 200 'healthy';
    }

    location = /api {
        set `$backend_url http://backend:3001;
        proxy_pass `$backend_url;
        proxy_http_version 1.1;
        proxy_set_header Host `$host;
        proxy_set_header X-Real-IP `$remote_addr;
        proxy_set_header X-Forwarded-For `$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto `$scheme;
    }

    location /api/ {
        set `$backend_url http://backend:3001;
        proxy_pass `$backend_url;
        proxy_http_version 1.1;
        proxy_set_header Upgrade `$http_upgrade;
        proxy_set_header Connection 'upgrade';
        proxy_set_header Host `$host;
        proxy_set_header X-Real-IP `$remote_addr;
        proxy_set_header X-Forwarded-For `$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto `$scheme;
        proxy_cache_bypass `$http_upgrade;
    }

    location / {
        set `$frontend_url http://frontend:80;
        proxy_pass `$frontend_url;
        proxy_http_version 1.1;
        proxy_set_header Host `$host;
        proxy_set_header X-Real-IP `$remote_addr;
        proxy_set_header X-Forwarded-For `$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto `$scheme;
    }
}
"@ -Encoding ASCII

$StgEnvFile = Join-Path $StgRoot "staging.env"
$JwtAcc = "stg-jwt-access-secret-" + ('a' * 32)
$JwtRef = "stg-jwt-refresh-secret-" + ('b' * 32)
$BkpSig = "stg-bkp-sign-secret-" + ('c' * 32)
$PgPass = "StgPgSuper_2026_Key1"
$AppPass = "StgAppPass_2026_Key2"
$OwnerPass = "StgOwnerPass_2026_Key3"
$BkpPass = "StgBkpPass_2026_Key4"
$RestorePass = "StgRestorePass_2026_Key5"
$AdminEmail = "admin@gms.local"
$AdminPass = "StgAdminStrongPass_2026!"
$SecPass = "StgSecStrongPass_2026!"
$StgEnvId = "GMS-PROD-FMS-SKD-STG-$RehearsalId"
$StgInstallUuid = [System.Guid]::NewGuid().ToString()

Set-Content -LiteralPath $StgEnvFile -Value @"
POSTGRES_USER=postgres
POSTGRES_PASSWORD=$PgPass
POSTGRES_DB=gms
GMS_APP_USER=gms_app
GMS_APP_PASSWORD=$AppPass
GMS_OWNER_USER=gms_owner
GMS_OWNER_PASSWORD=$OwnerPass
GMS_BACKUP_USER=gms_backup
GMS_BACKUP_PASSWORD=$BkpPass
GMS_RESTORE_USER=restore_operator
GMS_RESTORE_PASSWORD=$RestorePass
JWT_ACCESS_SECRET=$JwtAcc
JWT_REFRESH_SECRET=$JwtRef
BACKUP_SIGNATURE_SECRET=$BkpSig
DEFAULT_ADMIN_EMAIL=$AdminEmail
ADMIN_USERNAME=admin
DEFAULT_ADMIN_PASSWORD=$AdminPass
DEFAULT_SECURITY_PASSWORD=$SecPass
ALLOW_PROD_SEED_ALL_USERS=true
PORT=3001
NODE_ENV=production
COOKIE_SECURE=false
SAME_SITE=Lax
CORS_ORIGIN=http://127.0.0.1:$StagingHttpPort
UPLOAD_DIR=/app/uploads
MAX_FILE_SIZE_MB=10
LOCAL_BACKUP_DIR=/app/backups/local
OFFSITE_BACKUP_DIR=/app/backups/nas
ENABLE_TEST_SPEC_FIXTURES=false
GMS_TEST_HARNESS=false
GMS_DISABLE_PROVISIONAL_OVERDUE=true
"@ -Encoding UTF8

# Collect honest host / Rancher Desktop telemetry
$sacState = $null
try {
    $ciKey = Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy" -ErrorAction SilentlyContinue
    if ($ciKey) { $sacState = [int]$ciKey.VerifiedAndReputablePolicyState }
} catch {}
$dockerVer = (& docker version --format '{{.Client.Version}}|{{.Server.Version}}' 2>$null | Out-String).Trim()
$rdctlVer = try { (& rdctl version 2>$null | Out-String).Trim() } catch { "unavailable" }
$dockerExePath = (Get-Command docker.exe -ErrorAction SilentlyContinue).Source
$dockerSig = if ($dockerExePath) { (Get-AuthenticodeSignature -LiteralPath $dockerExePath) } else { $null }
$composeExe = Join-Path $env:ProgramFiles 'Rancher Desktop\resources\resources\win32\docker-cli-plugins\docker-compose.exe'
$composeSig = if (Test-Path -LiteralPath $composeExe) { (Get-AuthenticodeSignature -LiteralPath $composeExe) } else { $null }

$LiveProdPgBefore = (& docker ps -a -q -f "name=^/gate-system-postgres$" 2>$null | Out-String).Trim()

$LegacySha = "8050dc63c1ac0396f872a5ed9632d64198ecb0cc"
$LegacyBeDig = "sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c"
$LegacyFeDig = "sha256:da4f6964a9b59782008425bd343d4ce2201c071003187b0c19304d0cf2afd525"
$LegacyMigDig = "sha256:8f94daa9e591edd2a49063320830cc777ca633871a6baf7ea63b63238a1415cb"

$TargetSha = "f56a1dd69571b7ee7adbeccc26b56161acb623d7"
$TargetBeDig = "sha256:09a74340329577976572651f6130c31f34c620139f502ce7381aa97e4c6d3243"
$TargetFeDig = "sha256:3c511e7d26018044b12867b126f145e677ef8fb25620c1bfd873f90a9003048c"
$TargetMigDig = "sha256:eda1915f2c4fb921b07c8e1bac5bde53f50173efa4abbb6bd1f176898499fd06"

$PostgresImg = "postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d"
$NginxImg = "nginx@sha256:97d490c12ba55b4946b01546d1c3ed324e8d41ab1c9fcb2a616aa470620e5b46"

$StgSpecPath = Join-Path $StgRoot "gms-fms-skd.staging.runtime.json"
$StgSpecObj = [ordered]@{
    schemaVersion        = "1.0.0"
    environmentId        = $StgEnvId
    projectName          = $StgPrefix
    composeFileReference = (Join-Path $StgRoot "docker-compose.localbackup.prod.yml")
    stateRoot            = $StgRoot
    runtimeDirectory     = $StgRoot
    envFile              = $StgEnvFile
    gateway              = [ordered]@{
        mode                     = "nginx-proxy-existing-http-8080"
        httpPort                 = $StagingHttpPort
        httpsPort                = 443
        requireNginx             = $true
        preserveExistingNginx    = $true
        internalBackendPort      = 3001
        exposeBackendPortToHost  = $false
        exposePostgresPortToHost = $false
    }
    networks             = [ordered]@{
        "db-net"    = [ordered]@{ name = "${StgPrefix}_db-net"; driver = "bridge"; internal = $true }
        "proxy-net" = [ordered]@{ name = "${StgPrefix}_proxy-net"; driver = "bridge"; internal = $false }
    }
    volumes              = [ordered]@{
        pgdata                 = [ordered]@{ type = "volume"; source = "${StgPrefix}_pgdata"; external = $true; protected = $true }
        postgres_init_roles    = [ordered]@{ type = "bind"; source = (Join-Path $StgRoot "postgres-init\01-init-least-privilege-roles.sh"); external = $true; protected = $true }
        audit_logs             = [ordered]@{ type = "volume"; source = "${StgPrefix}_audit_logs"; external = $true; protected = $true }
        uploads                = [ordered]@{ type = "volume"; source = "${StgPrefix}_uploads"; external = $true; protected = $true }
        maintenance            = [ordered]@{ type = "bind"; source = (Join-Path $StgRoot "maintenance"); external = $true; protected = $true }
        backups_local_backend  = [ordered]@{ type = "volume"; source = "${StgPrefix}_backups_local"; external = $true; protected = $true }
        backups_local_migrator = [ordered]@{ type = "bind"; source = (Join-Path $StgRoot "backups\local"); external = $true; protected = $true }
        backups_nas            = [ordered]@{ type = "volume"; source = "${StgPrefix}_backups_nas"; external = $true; protected = $true }
        nginx_main_conf        = [ordered]@{ type = "bind"; source = $NgMainConf; external = $false; protected = $false }
        nginx_http_conf        = [ordered]@{ type = "bind"; source = $NgHttpConfDir; external = $true; protected = $true }
    }
    services             = [ordered]@{
        postgres     = [ordered]@{
            containerName    = "${StgPrefix}-postgres"
            image            = $PostgresImg
            networks         = @("db-net")
            networkAliases   = [ordered]@{ "db-net" = "postgres" }
            ports            = @()
            mounts           = @(
                @{ volumeKey = "pgdata"; target = "/var/lib/postgresql/data"; readOnly = $false },
                @{ volumeKey = "postgres_init_roles"; target = "/docker-entrypoint-initdb.d/01-init-least-privilege-roles.sh"; readOnly = $true }
            )
            restartPolicy    = "unless-stopped"
            protected        = $true
            preserveExisting = $true
        }
        migrator     = [ordered]@{
            containerName    = "${StgPrefix}-migrator"
            repository       = "ghcr.io/rahmatauliya10/gms-backend-migrator"
            networks         = @("db-net")
            ports            = @()
            mounts           = @(
                @{ volumeKey = "uploads"; target = "/app/uploads"; readOnly = $true },
                @{ volumeKey = "backups_local_migrator"; target = "/app/backups/local"; readOnly = $false },
                @{ volumeKey = "backups_nas"; target = "/app/backups/nas"; readOnly = $false }
            )
            restartPolicy    = "no"
            user             = "node"
            securityOpt      = @("no-new-privileges:true")
            capDrop          = @("ALL")
            environment      = [ordered]@{
                NODE_ENV           = "production"
                UPLOAD_DIR         = "/app/uploads"
                LOCAL_BACKUP_DIR   = "/app/backups/local"
                OFFSITE_BACKUP_DIR = "/app/backups/nas"
            }
            forbiddenEnvKeys = @("JWT_ACCESS_SECRET", "JWT_REFRESH_SECRET", "POSTGRES_USER", "POSTGRES_PASSWORD", "GMS_APP_PASSWORD", "GMS_RESTORE_PASSWORD")
        }
        backend      = [ordered]@{
            containerName    = "${StgPrefix}-backend"
            repository       = "ghcr.io/rahmatauliya10/gms-backend"
            networks         = @("proxy-net", "db-net")
            networkAliases   = [ordered]@{ "proxy-net" = "backend"; "db-net" = "backend" }
            ports            = @()
            mounts           = @(
                @{ volumeKey = "uploads"; target = "/app/uploads"; readOnly = $false },
                @{ volumeKey = "maintenance"; target = "/app/maintenance"; readOnly = $false },
                @{ volumeKey = "backups_local_backend"; target = "/app/backups/local"; readOnly = $false },
                @{ volumeKey = "audit_logs"; target = "/app/logs"; readOnly = $false },
                @{ volumeKey = "backups_nas"; target = "/app/backups/nas"; readOnly = $true }
            )
            restartPolicy    = "unless-stopped"
            user             = "node"
            securityOpt      = @("no-new-privileges:true")
            capDrop          = @("ALL")
            resources        = @{ cpus = "2.0"; memory = "2048M"; memoryReservation = "512M" }
            healthcheck      = @{
                test           = @("CMD-SHELL", "node -e `"require('http').get('http://127.0.0.1:3001/api/health',r=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))`"")
                intervalSec    = 3
                timeoutSec     = 3
                retries        = 15
                startPeriodSec = 10
            }
            logging          = @{ driver = "json-file"; maxSize = "10m"; maxFile = "5" }
            environment      = [ordered]@{
                PORT                         = "3001"
                NODE_ENV                     = "production"
                COOKIE_SECURE                = "false"
                SAME_SITE                    = "Lax"
                UPLOAD_DIR                   = "/app/uploads"
                MAX_FILE_SIZE_MB             = "10"
                LOCAL_BACKUP_DIR             = "/app/backups/local"
                OFFSITE_BACKUP_DIR           = "/app/backups/nas"
                ENABLE_TEST_SPEC_FIXTURES    = "false"
                GMS_TEST_HARNESS             = "false"
            }
            forbiddenEnvKeys = @("POSTGRES_USER", "POSTGRES_PASSWORD", "GMS_OWNER_USER", "GMS_OWNER_PASSWORD", "GMS_RESTORE_USER", "GMS_RESTORE_PASSWORD")
        }
        frontend     = [ordered]@{
            containerName  = "${StgPrefix}-frontend"
            repository     = "ghcr.io/rahmatauliya10/gms-frontend"
            networks       = @("proxy-net")
            networkAliases = [ordered]@{ "proxy-net" = "frontend" }
            ports          = @()
            mounts         = @()
            restartPolicy  = "unless-stopped"
            securityOpt    = @("no-new-privileges:true")
            capDrop        = @("ALL")
            capAdd         = @("NET_BIND_SERVICE", "CHOWN", "SETUID", "SETGID")
            resources      = @{ cpus = "0.5"; memory = "512M" }
            healthcheck    = @{
                test           = @("CMD-SHELL", "wget -qO- http://127.0.0.1:80/ >/dev/null || exit 1")
                intervalSec    = 3
                timeoutSec     = 3
                retries        = 10
                startPeriodSec = 5
            }
            logging        = @{ driver = "json-file"; maxSize = "10m"; maxFile = "5" }
        }
        "nginx-proxy" = [ordered]@{
            containerName    = "${StgPrefix}-nginx"
            image            = $NginxImg
            networks         = @("proxy-net")
            networkAliases   = [ordered]@{ "proxy-net" = "nginx-proxy" }
            ports            = @("127.0.0.1:${StagingHttpPort}:80")
            mounts           = @(
                @{ volumeKey = "nginx_main_conf"; target = "/etc/nginx/nginx.conf"; readOnly = $true },
                @{ volumeKey = "nginx_http_conf"; target = "/etc/nginx/conf.d"; readOnly = $true }
            )
            restartPolicy    = "unless-stopped"
            preserveExisting = $true
            securityOpt      = @("no-new-privileges:true")
            capDrop          = @("ALL")
            capAdd           = @("NET_BIND_SERVICE", "CHOWN", "SETUID", "SETGID")
            resources        = @{ cpus = "0.5"; memory = "256M" }
            healthcheck      = @{
                test           = @("CMD-SHELL", "wget -qO- http://127.0.0.1:80/health >/dev/null || exit 1")
                intervalSec    = 3
                timeoutSec     = 3
                retries        = 10
                startPeriodSec = 5
            }
            logging          = @{ driver = "json-file"; maxSize = "10m"; maxFile = "5" }
        }
    }
}
Set-Content -LiteralPath $StgSpecPath -Value ($StgSpecObj | ConvertTo-Json -Depth 10) -Encoding UTF8
$StgSpecSha256 = (Get-FileHash -LiteralPath $StgSpecPath -Algorithm SHA256).Hash.ToLowerInvariant()

# Generate or load release manifest & provenance checksums for staging target
$StgReleaseProofDir = Join-Path $StgRoot "artifacts\release-proof"
$StgAttestationDir = Join-Path $StgReleaseProofDir "attestations"
New-Item -Path $StgAttestationDir -ItemType Directory -Force | Out-Null

$ChecksumsPath = Join-Path $StgReleaseProofDir "RELEASE_CHECKSUMS.sha256"
$ProvenanceJsonPath = Join-Path $StgReleaseProofDir "release_manifest_provenance.json"
$TargetManifestPath = Join-Path $StgReleaseProofDir "release_manifest.json"
$LegacyManifestPath = Join-Path $StgRoot "deploy\releases\${LegacySha}.json"

$EvidenceOrigin = "PRE_MERGE_LOCAL_STAGING_PROOF"
if (-not [string]::IsNullOrWhiteSpace($OfficialReleaseProofDir)) {
    $resolvedProofDir = [System.IO.Path]::GetFullPath($OfficialReleaseProofDir)
    $offMan = Join-Path $resolvedProofDir "release_manifest.json"
    $offChk = Join-Path $resolvedProofDir "RELEASE_CHECKSUMS.sha256"
    $offProv = Join-Path $resolvedProofDir "release_manifest_provenance.json"
    $offAttDir = Join-Path $resolvedProofDir "attestations"
    foreach ($reqFile in @($offMan, $offChk, $offProv)) {
        if (-not (Test-Path -LiteralPath $reqFile -PathType Leaf)) {
            throw "OfficialReleaseProofDir missing mandatory file '$reqFile'."
        }
    }
    if (-not (Test-Path -LiteralPath $offAttDir -PathType Container)) {
        throw "OfficialReleaseProofDir missing cryptographic attestation bundle directory '$offAttDir'."
    }
    $offManObj = Get-Content -LiteralPath $offMan -Raw -Encoding UTF8 | ConvertFrom-Json
    $TargetSha = [string]$offManObj.gitSha
    $TargetBeDig = [string]$offManObj.backend.digest
    $TargetFeDig = [string]$offManObj.frontend.digest
    $TargetMigDig = [string]$offManObj.migrator.digest
    Copy-Item -LiteralPath $offMan -Destination $TargetManifestPath -Force
    Copy-Item -LiteralPath $offChk -Destination $ChecksumsPath -Force
    Copy-Item -LiteralPath $offProv -Destination $ProvenanceJsonPath -Force
    Copy-Item -Path (Join-Path $offAttDir "*") -Destination $StgAttestationDir -Recurse -Force
    $EvidenceOrigin = "OFFICIAL_CI_RELEASE_PROOF"
} else {
    $migDirRepo = Join-Path $RepoRoot "backend\prisma\migrations"
    $stgMigDirs = @(Get-ChildItem -LiteralPath $migDirRepo -Directory | Where-Object { $_.Name -match '^\d{14}_' } | Sort-Object Name)
    $stgMigNames = @($stgMigDirs | ForEach-Object { $_.Name })
    $stgMigInv = @($stgMigDirs | ForEach-Object {
        $sqlPath = Join-Path $_.FullName "migration.sql"
        $sqlHash = if (Test-Path -LiteralPath $sqlPath -PathType Leaf) { (Get-FileHash -LiteralPath $sqlPath -Algorithm SHA256).Hash.ToLowerInvariant() } else { "" }
        [ordered]@{ migration_name = $_.Name; checksum = $sqlHash }
    })

    $TargetManifestObj = [ordered]@{
        manifestType              = "PRODUCTION_RELEASE"
        deploymentReferencePolicy = "IMMUTABLE_DIGEST_ONLY"
        release                   = $TargetSha
        gitSha                    = $TargetSha
        sourceSha                 = $TargetSha
        ciPassedSha               = $TargetSha
        buildSha                  = $TargetSha
        releaseSha                = $TargetSha
        manifestSha               = $TargetSha
        timestamp                 = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        provenance                = [ordered]@{
            sourceShaEqualsTestedSha = $true
            testedShaEqualsBuiltSha  = $true
            builtShaEqualsReleaseSha = $true
        }
        migrations                = $stgMigNames
        migrationInventory        = $stgMigInv
        backend                   = [ordered]@{ image = "ghcr.io/rahmatauliya10/gms-backend"; digest = $TargetBeDig }
        frontend                  = [ordered]@{ image = "ghcr.io/rahmatauliya10/gms-frontend"; digest = $TargetFeDig }
        migrator                  = [ordered]@{ image = "ghcr.io/rahmatauliya10/gms-backend-migrator"; digest = $TargetMigDig }
        previousRelease           = [ordered]@{
            tag      = $LegacySha
            backend  = [ordered]@{ digest = $LegacyBeDig }
            frontend = [ordered]@{ digest = $LegacyFeDig }
            migrator = [ordered]@{ digest = $LegacyMigDig }
        }
    }
    Set-Content -LiteralPath $TargetManifestPath -Value ($TargetManifestObj | ConvertTo-Json -Depth 8) -Encoding UTF8

    $global:LASTEXITCODE = 0
    & (Join-Path $PSScriptRoot "generate-release-checksums.ps1") -ArtifactsDir $StgReleaseProofDir -GitCommitSha $TargetSha | Out-Null
    if (-not (Test-Path -LiteralPath $ChecksumsPath -PathType Leaf) -or -not (Test-Path -LiteralPath $ProvenanceJsonPath -PathType Leaf)) {
        throw "Failed generating staging release checksums matrix ($ChecksumsPath)"
    }
    $localFixAtt = Join-Path $PSScriptRoot "fixtures\attestations"
    Copy-Item -LiteralPath (Join-Path $localFixAtt "f56a1dd6-backend.attestation.jsonl") -Destination (Join-Path $StgAttestationDir "backend.attestation.jsonl") -Force
    Copy-Item -LiteralPath (Join-Path $localFixAtt "f56a1dd6-frontend.attestation.jsonl") -Destination (Join-Path $StgAttestationDir "frontend.attestation.jsonl") -Force
    Copy-Item -LiteralPath (Join-Path $localFixAtt "f56a1dd6-migrator.attestation.jsonl") -Destination (Join-Path $StgAttestationDir "migrator.attestation.jsonl") -Force
}

# Materialize an authentic non-.git release bundle workspace under $StgRoot (mirroring D:\GMS-Releases\<sha>\)
# so deploy-with-rollback.ps1 resolves $env:GMS_RELEASE_COMMIT_SHA ($TargetSha) rather than dev branch HEAD.
$StgReleaseWorkspace = Join-Path $StgRoot "release_workspace"
New-Item -Path (Join-Path $StgReleaseWorkspace "artifacts\release-proof") -ItemType Directory -Force | Out-Null
foreach ($line in (Get-Content -LiteralPath $ChecksumsPath -Encoding UTF8)) {
    if ($line -match '^\s*[a-fA-F0-9]{64}\s+\*?(.+?)\s*$') {
        $relP = $Matches[1].Replace('/', [System.IO.Path]::DirectorySeparatorChar)
        $srcF = Join-Path $RepoRoot $relP
        $dstF = Join-Path $StgReleaseWorkspace $relP
        $dstD = Split-Path -Path $dstF -Parent
        if (-not (Test-Path -LiteralPath $dstD -PathType Container)) {
            New-Item -Path $dstD -ItemType Directory -Force | Out-Null
        }
        Copy-Item -LiteralPath $srcF -Destination $dstF -Force
    }
}
foreach ($extraDir in @("scripts", "deploy", "backend\scripts")) {
    $srcD = Join-Path $RepoRoot $extraDir
    if (Test-Path -LiteralPath $srcD -PathType Container) {
        $dstD = Join-Path $StgReleaseWorkspace $extraDir
        if (-not (Test-Path -LiteralPath $dstD -PathType Container)) {
            New-Item -Path $dstD -ItemType Directory -Force | Out-Null
        }
        Copy-Item -Path (Join-Path $srcD "*") -Destination $dstD -Recurse -Force
    }
}
Copy-Item -LiteralPath $ChecksumsPath -Destination (Join-Path $StgReleaseWorkspace "artifacts\release-proof\RELEASE_CHECKSUMS.sha256") -Force
Copy-Item -LiteralPath $ProvenanceJsonPath -Destination (Join-Path $StgReleaseWorkspace "artifacts\release-proof\release_manifest_provenance.json") -Force
$StgUpdateEntry = Join-Path $StgReleaseWorkspace "scripts\Update-GMS.ps1"
$StgWatchdogEntry = Join-Path $StgReleaseWorkspace "scripts\gms-autostart-watchdog.ps1"

function Start-HttpAvailabilityProbeJob {
    param([string]$Url)
    return (Start-Job -ScriptBlock {
        param([string]$TargetUrl, [string]$StopPath)
        $records = New-Object System.Collections.Generic.List[object]
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            $ok = $false
            $code = 0
            try {
                $r = Invoke-WebRequest -Uri $TargetUrl -UseBasicParsing -TimeoutSec 2 -ErrorAction Stop
                $code = [int]$r.StatusCode
                $ok = ($code -eq 200)
            } catch {
                $ok = $false
            }
            $records.Add([PSCustomObject]@{ elapsedMs = [int]$sw.ElapsedMilliseconds; ok = $ok; code = $code })
            if (Test-Path -LiteralPath $StopPath) { break }
            Start-Sleep -Milliseconds 1000
        }
        return $records.ToArray()
    } -ArgumentList $Url, (Join-Path $env:TEMP "${StgPrefix}_stop_probe"))
}

function Stop-HttpProbeAndMeasure {
    param($Job, [string]$SentinelPath)
    Set-Content -LiteralPath $SentinelPath -Value "stop" -Encoding ASCII
    Wait-Job -Job $Job | Out-Null
    $samples = @(Receive-Job -Job $Job)
    Remove-Job -Job $Job -Force
    Remove-Item -LiteralPath $SentinelPath -Force -ErrorAction SilentlyContinue

    $failSamples = @($samples | Where-Object { -not $_.ok })
    $downtimeMs = if ($failSamples.Count -gt 0) {
        [int](($failSamples[-1].elapsedMs - $failSamples[0].elapsedMs) + 1000)
    } else {
        0
    }
    return [ordered]@{
        totalProbes    = $samples.Count
        failedProbes   = $failSamples.Count
        measuredDownMs = $downtimeMs
    }
}

Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "FMS-SKD True End-to-End Orchestrator Staging Rehearsal ($StgPrefix, Port=$StagingHttpPort)" -ForegroundColor Cyan
Write-Host "==============================================================================" -ForegroundColor Cyan

$evidence = [ordered]@{
    rehearsalId       = $RehearsalId
    executedAtUtc     = (Get-Date).ToUniversalTime().ToString('o')
    runtimeMode       = "DockerCli"
    evidenceOrigin    = $EvidenceOrigin
    hostEnvironment   = [ordered]@{
        osCaption                  = (Get-CimInstance Win32_OperatingSystem).Caption
        osBuild                    = (Get-CimInstance Win32_OperatingSystem).BuildNumber
        smartAppControlPolicyState = $sacState
        sacActiveOnThisStagingHost = ($sacState -eq 1)
        dockerVersion              = $dockerVer
        rdctlVersion               = $rdctlVer
        dockerExeSignatureStatus   = if ($dockerSig) { [string]$dockerSig.Status } else { "NotFound" }
        dockerExeSigner            = if ($dockerSig -and $dockerSig.SignerCertificate) { [string]$dockerSig.SignerCertificate.Subject } else { "" }
        dockerComposeSigStatus     = if ($composeSig) { [string]$composeSig.Status } else { "NotFound" }
    }
    officialDigests   = [ordered]@{
        baselineReleaseSha = $LegacySha
        targetReleaseSha   = $TargetSha
        postgres           = $PostgresImg
        nginx              = $NginxImg
        baselineBackend    = "ghcr.io/rahmatauliya10/gms-backend@$LegacyBeDig"
        baselineFrontend   = "ghcr.io/rahmatauliya10/gms-frontend@$LegacyFeDig"
        baselineMigrator   = "ghcr.io/rahmatauliya10/gms-backend-migrator@$LegacyMigDig"
        targetBackend      = "ghcr.io/rahmatauliya10/gms-backend@$TargetBeDig"
        targetFrontend     = "ghcr.io/rahmatauliya10/gms-frontend@$TargetFeDig"
        targetMigrator     = "ghcr.io/rahmatauliya10/gms-backend-migrator@$TargetMigDig"
    }
    isolationScope    = [ordered]@{
        projectName   = $StgPrefix
        httpPort      = $StagingHttpPort
        volumes       = @("${StgPrefix}_pgdata", "${StgPrefix}_audit_logs", "${StgPrefix}_uploads", "${StgPrefix}_backups_local", "${StgPrefix}_backups_nas")
        splitMigMount = (Join-Path $StgRoot "backups\local")
        prodUntouched = $true
    }
    stages            = [ordered]@{}
}

$ProbeSentinel = Join-Path $env:TEMP "${StgPrefix}_stop_probe"
Remove-Item -LiteralPath $ProbeSentinel -Force -ErrorAction SilentlyContinue

$origCwd = (Get-Location).Path
$EvidenceOutputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($EvidenceOutputPath)
$prevRelShaEnv = $env:GMS_RELEASE_COMMIT_SHA
$prevSmokeToken = $env:SMOKE_ACCESS_TOKEN
$prevApiUrl = $env:PROD_API_URL
$prevFeUrl = $env:PROD_FRONTEND_URL
$prevCors = $env:CORS_ORIGIN

try {
    $requiredImages = @(
        $PostgresImg,
        $NginxImg,
        "ghcr.io/rahmatauliya10/gms-backend@$LegacyBeDig",
        "ghcr.io/rahmatauliya10/gms-frontend@$LegacyFeDig",
        "ghcr.io/rahmatauliya10/gms-backend-migrator@$LegacyMigDig",
        "ghcr.io/rahmatauliya10/gms-backend@$TargetBeDig",
        "ghcr.io/rahmatauliya10/gms-frontend@$TargetFeDig",
        "ghcr.io/rahmatauliya10/gms-backend-migrator@$TargetMigDig"
    )
    foreach ($img in $requiredImages) {
        $present = (& docker image inspect --format '{{.Id}}' $img 2>$null | Out-String).Trim()
        if (-not $present) {
            throw "Missing required approved local immutable image (auto-pull disabled for isolation): $img"
        }
    }

    foreach ($v in @("${StgPrefix}_pgdata", "${StgPrefix}_audit_logs", "${StgPrefix}_uploads", "${StgPrefix}_backups_local", "${StgPrefix}_backups_nas")) {
        & docker volume create $v | Out-Null
    }

    $loadedSpec = Import-GmsRuntimeSpecification -SpecPath $StgSpecPath -WorkspaceRoot $StgRoot
    $dotEnvMap = Read-GmsDotEnv -EnvFilePath $StgEnvFile

    $baseCtx = @{
        RuntimeMode                = 'DockerCli'
        WorkspaceRoot              = $StgRoot
        StateRoot                  = $StgRoot
        ProjectName                = $StgPrefix
        ComposeFile                = ''
        EnvFilePath                = $StgEnvFile
        Spec                       = $loadedSpec
        DotEnvMap                  = $dotEnvMap
        BackendImage               = "ghcr.io/rahmatauliya10/gms-backend@$LegacyBeDig"
        FrontendImage              = "ghcr.io/rahmatauliya10/gms-frontend@$LegacyFeDig"
        MigratorImage              = "ghcr.io/rahmatauliya10/gms-backend-migrator@$LegacyMigDig"
        GitSha                     = $LegacySha
        AllowCreateMissingPostgres = $false
    }

    # --- Stage 0: Bootstrap Preserved PostgreSQL 15 + Existing Nginx + Baseline 8050dc6 ---
    Write-Host "[Stage 0] Booting preserved PostgreSQL 15 + least-privilege roles + preserved Nginx + baseline 8050dc6..." -ForegroundColor Yellow
    [void](Ensure-GmsDockerNetworks -Context $baseCtx)
    $pgContainer = "${StgPrefix}-postgres"
    $initMount = (Join-Path $StgRoot "postgres-init\01-init-least-privilege-roles.sh") + ":/docker-entrypoint-initdb.d/01-init-least-privilege-roles.sh:ro"
    $pgRunArgs = @(
        'run', '-d',
        '--pull', 'never',
        '--name', $pgContainer,
        '--network', "${StgPrefix}_db-net",
        '--network-alias', 'postgres',
        '--restart', 'no',
        '--label', 'gms.test=rehearse-fms-skd-staging',
        '-e', 'POSTGRES_USER=postgres',
        '-e', "POSTGRES_PASSWORD=$PgPass",
        '-e', 'POSTGRES_DB=gms',
        '-e', 'POSTGRES_HOST_AUTH_METHOD=scram-sha-256',
        '-e', 'GMS_APP_USER=gms_app',
        '-e', "GMS_APP_PASSWORD=$AppPass",
        '-e', 'GMS_OWNER_USER=gms_owner',
        '-e', "GMS_OWNER_PASSWORD=$OwnerPass",
        '-e', 'GMS_BACKUP_USER=gms_backup',
        '-e', "GMS_BACKUP_PASSWORD=$BkpPass",
        '-e', 'GMS_RESTORE_USER=restore_operator',
        '-e', "GMS_RESTORE_PASSWORD=$RestorePass",
        '-v', "${StgPrefix}_pgdata:/var/lib/postgresql/data",
        '-v', $initMount,
        '--label', 'com.gms.managed=true',
        '--label', "com.docker.compose.project=$StgPrefix",
        '--label', 'com.docker.compose.service=postgres',
        $PostgresImg
    )
    & docker @pgRunArgs | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed creating staging postgres container" }
    $pgIdBaseline = (& docker inspect --format '{{.Id}}' $pgContainer | Out-String).Trim()

    for ($i = 0; $i -lt 30; $i++) {
        & docker exec $pgContainer pg_isready -U postgres -d gms 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { break }
        Start-Sleep -Seconds 1
    }

    # Create Existing Preserved Nginx Proxy container (simulates FMS-SKD gate-system-nginx owning port 8080!)
    $ngArgs = New-GmsDockerContainerArgs -Spec $loadedSpec -ServiceName 'nginx-proxy' -ImageRef $NginxImg -PrimaryNetworkKey 'proxy-net' -GitSha $LegacySha
    & docker @ngArgs | Out-Null
    & docker start "${StgPrefix}-nginx" | Out-Null
    $ngIdBaseline = (& docker inspect --format '{{.Id}}' "${StgPrefix}-nginx" | Out-String).Trim()

    # Run initial Prisma migrate & admin seed with gms_owner + reconcile privileges SQL
    [void](Invoke-GmsDockerCliMigrator -Context $baseCtx -CommandArgs ('node /app/node_modules/prisma/build/index.js migrate deploy' -split ' '))
    if ($LASTEXITCODE -ne 0) { throw "Baseline prisma migrate deploy failed ($LASTEXITCODE)" }

    $reconcileSql = Get-Content -LiteralPath (Join-Path $RepoRoot "deploy\postgres\reconcile-existing-role-privileges.sql") -Raw
    $recRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $pgContainer, 'psql', '-v', 'ON_ERROR_STOP=1', '-U', 'postgres', '-d', 'gms') -StandardInput ($reconcileSql + "`n") -TimeoutMs 30000 -RequireCompleteStandardInput
    if ($recRes.ExitCode -ne 0) { throw "Baseline reconcile-existing-role-privileges.sql failed: $($recRes.Stderr)" }

    # Seed baseline admin & initial roles using isolated one-shot migrator seed command
    $encOwnerPass = [Uri]::EscapeDataString($OwnerPass)
    $seedArgs = @(
        'run', '--rm', '--pull=never', '--network', "${StgPrefix}_db-net",
        '-e', "DATABASE_URL=postgresql://gms_owner:${encOwnerPass}@postgres:5432/gms?schema=public",
        '-e', 'NODE_ENV=production',
        '-e', "ADMIN_EMAIL=$AdminEmail",
        '-e', 'ADMIN_USERNAME=admin',
        '-e', "ADMIN_PASSWORD=$AdminPass",
        '-e', "DEFAULT_ADMIN_PASSWORD=$AdminPass",
        '-e', "DEFAULT_SECURITY_PASSWORD=$SecPass",
        '-e', 'SEED_ALL_USERS=true',
        '-e', 'ALLOW_PROD_SEED_ALL_USERS=true',
        "ghcr.io/rahmatauliya10/gms-backend-migrator@$LegacyMigDig",
        'node', 'dist/prisma/seed.js'
    )
    $seedRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $seedArgs -TimeoutMs 60000
    if ($seedRes.ExitCode -ne 0) { throw "Baseline seed failed ($($seedRes.ExitCode)): $($seedRes.Stdout)`n$($seedRes.Stderr)" }

    $appSettingSql = @"
UPDATE "User" SET "mustChangePassword" = false WHERE email = '$AdminEmail';
INSERT INTO "AppSetting" (id, key, value, "updatedAt") VALUES
  (gen_random_uuid()::text, 'GMS_ENVIRONMENT_ID', '$StgEnvId', NOW()),
  (gen_random_uuid()::text, 'GMS_INSTALLATION_UUID', '$StgInstallUuid', NOW()),
  (gen_random_uuid()::text, 'GMS_RESTORE_ALLOWED', 'TRUE', NOW()),
  (gen_random_uuid()::text, 'GMS_STG_PERSISTENCE_MARKER', 'LEGACY_8050DC6_BASELINE', NOW())
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, "updatedAt" = NOW();
"@
    $appRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $pgContainer, 'psql', '-v', 'ON_ERROR_STOP=1', '-U', 'postgres', '-d', 'gms') -StandardInput ($appSettingSql + "`n") -TimeoutMs 30000 -RequireCompleteStandardInput
    if ($appRes.ExitCode -ne 0) { throw "Failed configuring baseline AppSetting & sentinel table: $($appRes.Stderr)" }

    # Re-run reconcile privileges after seed so gms_app/gms_backup have default grants on any baseline objects
    $recRes2 = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $pgContainer, 'psql', '-v', 'ON_ERROR_STOP=1', '-U', 'postgres', '-d', 'gms') -StandardInput ($reconcileSql + "`n") -TimeoutMs 30000 -RequireCompleteStandardInput
    if ($recRes2.ExitCode -ne 0) { throw "Post-seed reconcile-existing-role-privileges.sql failed: $($recRes2.Stderr)" }

    # Verify effective least-privilege roles live on staging Postgres!
    & (Join-Path $PSScriptRoot "verify-least-privilege.ps1") -Container $pgContainer -PostgresPassword $PgPass -AppPassword $AppPass -OwnerPassword $OwnerPass -BackupPassword $BkpPass -RestorePassword $RestorePass -Port 5432 -HostAddress "postgres" | Out-Null
    $leastPrivBaselineOk = ($LASTEXITCODE -eq 0)

    # Boot baseline 8050dc6 backend & frontend via DockerCli adapter
    [void](Deploy-GmsDockerCliServices -Context $baseCtx)
    $baseBackend = "${StgPrefix}-backend"
    & docker exec $baseBackend sh -c "echo 'persisted_upload_payload_8050dc6' > /app/uploads/stg_evidence.txt" | Out-Null
    [void](Test-GmsDockerCliHealth -Context $baseCtx -RequireFrontend:$true -RequireNginx:$true)

    # Obtain authenticated SMOKE_ACCESS_TOKEN via preserved Nginx HTTP gateway!
    $loginBody = @{ identifier = $AdminEmail; password = $AdminPass } | ConvertTo-Json
    $loginResp = Invoke-RestMethod -Uri "http://127.0.0.1:$StagingHttpPort/api/auth/login" -Method POST -Body $loginBody -ContentType "application/json" -TimeoutSec 10
    $AdminAccessToken = [string]$loginResp.data.accessToken
    if (-not $AdminAccessToken) { throw "Failed obtaining accessToken from staging baseline /api/auth/login" }

    $evidence['stages']['baselineAndLeastPrivilege'] = [ordered]@{
        passed               = $leastPrivBaselineOk
        postgresImage        = $PostgresImg
        nginxImage           = $NginxImg
        backendImage         = "ghcr.io/rahmatauliya10/gms-backend@$LegacyBeDig"
        leastPrivilegeCheck  = $leastPrivBaselineOk
        preservedPostgresId  = $pgIdBaseline
        preservedNginxId     = $ngIdBaseline
    }
    Write-Host "[Stage 0] Baseline 8050dc6 + Preserved Nginx + Least Privilege healthy on http://127.0.0.1:$StagingHttpPort" -ForegroundColor Green

    # --- Stage A: Update-GMS.ps1 Preflight & Plan ---
    Write-Host "[Stage A] Executing Update-GMS.ps1 -Action Preflight & -Action Plan..." -ForegroundColor Cyan
    $env:GMS_RELEASE_COMMIT_SHA = $TargetSha
    $swPreflight = [System.Diagnostics.Stopwatch]::StartNew()
    Push-Location $StgRoot
    $oldEapA = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $pfOut = & pwsh -NoProfile -File $StgUpdateEntry `
            -Action Preflight -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot `
            -TargetReleaseTag $TargetSha -TargetManifestPath $TargetManifestPath -BackendDigest $TargetBeDig -FrontendDigest $TargetFeDig -MigratorDigest $TargetMigDig 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Preflight failed: $($pfOut | Out-String)" }
        $planOut = & pwsh -NoProfile -File $StgUpdateEntry `
            -Action Plan -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot `
            -TargetReleaseTag $TargetSha -TargetManifestPath $TargetManifestPath -BackendDigest $TargetBeDig -FrontendDigest $TargetFeDig -MigratorDigest $TargetMigDig 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Plan failed: $($planOut | Out-String)" }
    } finally { $ErrorActionPreference = $oldEapA; Pop-Location }
    $swPreflight.Stop()
    $evidence['stages']['preflightAndPlan'] = [ordered]@{
        passed           = $true
        durationMs       = [int]$swPreflight.ElapsedMilliseconds
        containerMutated = $false
        httpDowntimeMs   = 0
    }

    # --- Stage B: Pre-Mutation Fail-Closed Guards (Missing GMS_APP_PASSWORD must abort BEFORE touching 8050dc6!) ---
    Write-Host "[Stage B] Verifying pre-mutation fail-closed guard leaves running 8050dc6 untouched..." -ForegroundColor Cyan
    $badEnvFile = Join-Path $StgRoot "bad-missing-app-pass.env"
    (Get-Content -LiteralPath $StgEnvFile -Raw) -replace "(?m)^GMS_APP_PASSWORD=.*\r?\n?", "" | Set-Content -LiteralPath $badEnvFile -Encoding UTF8
    $beIdBeforeReject = (& docker inspect --format '{{.Id}}' $baseBackend | Out-String).Trim()
    Push-Location $StgRoot
    $env:GMS_RELEASE_COMMIT_SHA = $TargetSha
    $env:SMOKE_ACCESS_TOKEN = $AdminAccessToken
    $env:PROD_API_URL = "http://127.0.0.1:$StagingHttpPort"
    $env:PROD_FRONTEND_URL = "http://127.0.0.1:$StagingHttpPort"
    $env:CORS_ORIGIN = "http://127.0.0.1:$StagingHttpPort"
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $badDeployOut = & pwsh -NoProfile -File $StgUpdateEntry `
            -Action Deploy -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -ExpectedRuntimeSpecSha256 $StgSpecSha256 -EnvFilePath $badEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot `
            -TargetReleaseTag $TargetSha -TargetManifestPath $TargetManifestPath `
            -ChecksumsPath $ChecksumsPath -ProvenanceManifestPath $ProvenanceJsonPath -AttestationEvidenceDir $StgAttestationDir `
            -BackendDigest $TargetBeDig -FrontendDigest $TargetFeDig -MigratorDigest $TargetMigDig `
            -PreviousReleaseTag $LegacySha -PreviousBackendDigest $LegacyBeDig -PreviousFrontendDigest $LegacyFeDig -PreviousMigratorDigest $LegacyMigDig 2>&1
        $badDeployExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap; Pop-Location }
    $beIdAfterReject = (& docker inspect --format '{{.Id}}' $baseBackend | Out-String).Trim()
    $pgIdAfterReject = (& docker inspect --format '{{.Id}}' $pgContainer | Out-String).Trim()
    $preMutGuardOk = ($badDeployExit -ne 0 -and $beIdBeforeReject -eq $beIdAfterReject -and $pgIdBaseline -eq $pgIdAfterReject)
    if (-not $preMutGuardOk) { throw "Pre-mutation guard failed: Exit=$badDeployExit Out=$($badDeployOut | Out-String)" }
    $evidence['stages']['preMutationFailClosedGuard'] = [ordered]@{
        passed                  = $preMutGuardOk
        rejectedMissingAppPass  = ($badDeployExit -ne 0)
        backendContainerUntouched = ($beIdBeforeReject -eq $beIdAfterReject)
        postgresUntouched       = ($pgIdBaseline -eq $pgIdAfterReject)
    }

    # --- Stage C: True Forward Deployment via Update-GMS.ps1 -Action Deploy + E2E ---
    Write-Host "[Stage C] Executing REAL forward Update-GMS.ps1 -Action Deploy to $TargetSha (no bypasses)..." -ForegroundColor Cyan
    $probeJobC = Start-HttpAvailabilityProbeJob -Url "http://127.0.0.1:$StagingHttpPort/api/health"
    Start-Sleep -Milliseconds 600
    $swFwd = [System.Diagnostics.Stopwatch]::StartNew()

    Push-Location $StgRoot
    $oldEapC = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $fwdOut = & pwsh -NoProfile -File $StgUpdateEntry `
            -Action Deploy -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -ExpectedRuntimeSpecSha256 $StgSpecSha256 -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot `
            -TargetReleaseTag $TargetSha -TargetManifestPath $TargetManifestPath `
            -ChecksumsPath $ChecksumsPath -ProvenanceManifestPath $ProvenanceJsonPath -AttestationEvidenceDir $StgAttestationDir `
            -BackendDigest $TargetBeDig -FrontendDigest $TargetFeDig -MigratorDigest $TargetMigDig `
            -PreviousReleaseTag $LegacySha -PreviousBackendDigest $LegacyBeDig -PreviousFrontendDigest $LegacyFeDig -PreviousMigratorDigest $LegacyMigDig 2>&1
        $fwdExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEapC; Pop-Location }
    $swFwd.Stop()
    Start-Sleep -Milliseconds 600
    $downtimeC = Stop-HttpProbeAndMeasure -Job $probeJobC -SentinelPath $ProbeSentinel

    if ($fwdExit -ne 0) {
        throw "Update-GMS.ps1 -Action Deploy failed (Exit=$fwdExit): $($fwdOut | Out-String)"
    }

    $pgIdAfterFwd = (& docker inspect --format '{{.Id}}' $pgContainer | Out-String).Trim()
    $ngIdAfterFwd = (& docker inspect --format '{{.Id}}' "${StgPrefix}-nginx" | Out-String).Trim()
    $bePortsFwd = (& docker port $baseBackend 2>$null | Out-String).Trim()
    $fePortsFwd = (& docker port "${StgPrefix}-frontend" 2>$null | Out-String).Trim()
    $uploadAfterFwd = (& docker exec $baseBackend cat /app/uploads/stg_evidence.txt | Out-String).Trim()
    $markerAfterFwd = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $pgContainer, 'psql', '-t', '-A', '-U', 'postgres', '-d', 'gms') -StandardInput "SELECT value FROM `"AppSetting`" WHERE key='GMS_STG_PERSISTENCE_MARKER';`n" -TimeoutMs 15000 -RequireCompleteStandardInput).Stdout.Trim()
    $activePtrObj = Get-Content -LiteralPath (Join-Path $StgRoot "state\active-release.json") -Raw | ConvertFrom-Json
    $smokeEvidence = Get-Content -LiteralPath (Join-Path $StgRoot "artifacts\release-proof\prod-smoke-evidence.json") -Raw | ConvertFrom-Json
    $latestPredeployPtr = Join-Path $StgRoot "backups\local\latest-predeploy.json"
    if (-not (Test-Path -LiteralPath $latestPredeployPtr)) { throw "latest-predeploy.json missing after Update-GMS Deploy!" }
    $predeployInfo = Get-Content -LiteralPath $latestPredeployPtr -Raw | ConvertFrom-Json
    $CapturedPredeployManifest = Join-Path $StgRoot "backups\local\$($predeployInfo.manifestFile)"
    if (-not (Test-Path -LiteralPath $CapturedPredeployManifest)) { throw "Signed pre-deploy manifest not found: $CapturedPredeployManifest" }

    # Check Snapshot Sanitization
    $snapDir = Join-Path $StgRoot "deploy\releases"
    $latestSnap = if (Test-Path -LiteralPath $snapDir) { Get-ChildItem -Path $snapDir -Filter "rollback-snapshot-*.json" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1 } else { $null }
    $snapRaw = if ($latestSnap) { Get-Content -LiteralPath $latestSnap.FullName -Raw } else { "" }
    [bool]$snapSanitized = [bool]($latestSnap -and -not [string]::IsNullOrWhiteSpace($snapRaw) -and ($snapRaw -notmatch [regex]::Escape($JwtAcc)) -and ($snapRaw -notmatch [regex]::Escape($JwtRef)) -and ($snapRaw -notmatch [regex]::Escape($BkpSig)) -and ($snapRaw -notmatch [regex]::Escape($PgPass)) -and ($snapRaw -notmatch [regex]::Escape($AppPass)) -and ($snapRaw -notmatch [regex]::Escape($OwnerPass)) -and ($snapRaw -notmatch [regex]::Escape($BkpPass)) -and ($snapRaw -notmatch [regex]::Escape($RestorePass)))

    # Verify least-privilege STILL holds after forward migration
    & (Join-Path $PSScriptRoot "verify-least-privilege.ps1") -Container $pgContainer -PostgresPassword $PgPass -AppPassword $AppPass -OwnerPassword $OwnerPass -BackupPassword $BkpPass -RestorePassword $RestorePass -Port 5432 -HostAddress "postgres" | Out-Null
    $leastPrivFwdOk = ($LASTEXITCODE -eq 0)

    # Populate upgraded f56a1dd6 ProductCatalog & canonical seed idempotently before E2E workflows
    $encOwnerPassFwd = [Uri]::EscapeDataString($OwnerPass)
    $fwdSeedArgs = @(
        'run', '--rm', '--pull=never', '--network', "${StgPrefix}_db-net",
        '-e', "DATABASE_URL=postgresql://gms_owner:${encOwnerPassFwd}@postgres:5432/gms?schema=public",
        '-e', 'NODE_ENV=production',
        '-e', "ADMIN_EMAIL=$AdminEmail",
        '-e', 'ADMIN_USERNAME=admin',
        '-e', "ADMIN_PASSWORD=$AdminPass",
        '-e', "DEFAULT_ADMIN_PASSWORD=$AdminPass",
        '-e', "DEFAULT_SECURITY_PASSWORD=$SecPass",
        '-e', 'SEED_ALL_USERS=true',
        '-e', 'ALLOW_PROD_SEED_ALL_USERS=true',
        "ghcr.io/rahmatauliya10/gms-backend-migrator@$TargetMigDig",
        'node', 'dist/prisma/seed.js'
    )
    $fwdSeedRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $fwdSeedArgs -TimeoutMs 60000
    if ($fwdSeedRes.ExitCode -ne 0) { throw "Post-upgrade canonical seed failed ($($fwdSeedRes.ExitCode)): $($fwdSeedRes.Stdout)`n$($fwdSeedRes.Stderr)" }

    # Execute FULL-STACK GBB / GSP / GBJ E2E smoke suite through Preserved Nginx HTTP-18080!
    Write-Host "[Stage C-E2E] Executing ci-e2e-smoke.js (GBB, GSP, GBJ, Audit, Void CAS) against http://127.0.0.1:$StagingHttpPort..." -ForegroundColor Cyan
    $prevE2eUrl = $env:E2E_API_URL
    $prevHarness = $env:GMS_TEST_HARNESS
    $prevAdminPwd = $env:DEFAULT_ADMIN_PASSWORD
    $prevSecPwd = $env:DEFAULT_SECURITY_PASSWORD
    $env:E2E_API_URL = "http://127.0.0.1:$StagingHttpPort"
    $env:GMS_TEST_HARNESS = "true"
    $env:DEFAULT_ADMIN_PASSWORD = $AdminPass
    $env:DEFAULT_SECURITY_PASSWORD = $SecPass
    $oldEapE2e = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $e2eOut = & node (Join-Path $PSScriptRoot "ci-e2e-smoke.js") 2>&1
        $e2eExit = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $oldEapE2e
        $env:E2E_API_URL = $prevE2eUrl
        $env:GMS_TEST_HARNESS = $prevHarness
        $env:DEFAULT_ADMIN_PASSWORD = $prevAdminPwd
        $env:DEFAULT_SECURITY_PASSWORD = $prevSecPwd
    }
    $e2ePassed = ($e2eExit -eq 0)
    if (-not $e2ePassed) { throw "Full-stack GBB/GSP/GBJ E2E failed (Exit=$e2eExit): $($e2eOut | Out-String)" }

    $evidence['stages']['forwardDeploymentAndE2E'] = [ordered]@{
        passed                 = ($fwdExit -eq 0 -and $pgIdBaseline -eq $pgIdAfterFwd -and $ngIdBaseline -eq $ngIdAfterFwd -and [string]::IsNullOrWhiteSpace($bePortsFwd) -and [string]::IsNullOrWhiteSpace($fePortsFwd) -and $uploadAfterFwd -eq 'persisted_upload_payload_8050dc6' -and $markerAfterFwd -eq 'LEGACY_8050DC6_BASELINE' -and $smokeEvidence.overallVerdict -eq 'PASSED' -and $snapSanitized -and $leastPrivFwdOk -and $e2ePassed)
        totalDurationMs        = [int]$swFwd.ElapsedMilliseconds
        measuredHttpDownMs     = $downtimeC.measuredDownMs
        httpProbeFailures      = $downtimeC.failedProbes
        totalHttpProbes        = $downtimeC.totalProbes
        postgresPreserved      = ($pgIdBaseline -eq $pgIdAfterFwd)
        nginxPreserved         = ($ngIdBaseline -eq $ngIdAfterFwd)
        internalPortsOnly      = ([string]::IsNullOrWhiteSpace($bePortsFwd) -and [string]::IsNullOrWhiteSpace($fePortsFwd))
        activeReleaseGitSha    = [string]$activePtrObj.gitSha
        smokeVerdict           = [string]$smokeEvidence.overallVerdict
        signedPredeployBackup  = [string]$predeployInfo.backupId
        leastPrivilegeAfterMig = $leastPrivFwdOk
        fullStackGbbGspGbjE2E  = $e2ePassed
        snapshotSanitized      = $snapSanitized
    }

    # --- Stage D: Simulated Post-Migration Schema Pollution + True Orchestrator Rollback to 8050dc6 ---
    Write-Host "[Stage D] Injecting post-migration schema & upload mutation and executing Update-GMS.ps1 -Action Rollback (via gms-production-restore.ps1)..." -ForegroundColor Magenta
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $pgContainer, 'psql', '-v', 'ON_ERROR_STOP=1', '-U', 'postgres', '-d', 'gms') -StandardInput "CREATE TABLE stg_forward_only_col (id INT); INSERT INTO stg_forward_only_col VALUES (999); UPDATE `"AppSetting`" SET value='MUTATED_POST_DEPLOY' WHERE key='GMS_STG_PERSISTENCE_MARKER';`n" -TimeoutMs 15000 -RequireCompleteStandardInput)
    & docker exec $baseBackend sh -c "echo 'corrupted_post_deploy' > /app/uploads/stg_evidence.txt" | Out-Null

    $probeJobD = Start-HttpAvailabilityProbeJob -Url "http://127.0.0.1:$StagingHttpPort/api/health"
    Start-Sleep -Milliseconds 600
    $swRb = [System.Diagnostics.Stopwatch]::StartNew()

    Push-Location $StgRoot
    $oldEapD = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $rbOut = & pwsh -NoProfile -File $StgUpdateEntry `
            -Action Rollback -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot `
            -RollbackManifestPath $CapturedPredeployManifest `
            -PreviousReleaseTag $LegacySha -PreviousBackendDigest $LegacyBeDig -PreviousFrontendDigest $LegacyFeDig -PreviousMigratorDigest $LegacyMigDig 2>&1
        $rbExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEapD; Pop-Location }
    $swRb.Stop()
    Start-Sleep -Milliseconds 600
    $downtimeD = Stop-HttpProbeAndMeasure -Job $probeJobD -SentinelPath $ProbeSentinel

    if ($rbExit -ne 0) {
        throw "Update-GMS.ps1 -Action Rollback failed (Exit=$rbExit): $($rbOut | Out-String)"
    }

    $pgIdAfterRb = (& docker inspect --format '{{.Id}}' $pgContainer | Out-String).Trim()
    $ngIdAfterRb = (& docker inspect --format '{{.Id}}' "${StgPrefix}-nginx" | Out-String).Trim()
    $fwdTblCheck = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $pgContainer, 'psql', '-t', '-A', '-U', 'postgres', '-d', 'gms') -StandardInput "SELECT COALESCE(to_regclass('public.stg_forward_only_col')::text, 'NONE');`n" -TimeoutMs 15000 -RequireCompleteStandardInput).Stdout.Trim()
    $markerAfterRb = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $pgContainer, 'psql', '-t', '-A', '-U', 'postgres', '-d', 'gms') -StandardInput "SELECT value FROM `"AppSetting`" WHERE key='GMS_STG_PERSISTENCE_MARKER';`n" -TimeoutMs 15000 -RequireCompleteStandardInput).Stdout.Trim()
    $uploadAfterRb = (& docker exec $baseBackend cat /app/uploads/stg_evidence.txt | Out-String).Trim()
    $activeAfterRb = Get-Content -LiteralPath (Join-Path $StgRoot "state\active-release.json") -Raw | ConvertFrom-Json

    $evidence['stages']['orchestratorRollbackTo8050dc6'] = [ordered]@{
        passed              = ($rbExit -eq 0 -and $pgIdBaseline -eq $pgIdAfterRb -and $ngIdBaseline -eq $ngIdAfterRb -and $fwdTblCheck -eq 'NONE' -and $markerAfterRb -eq 'LEGACY_8050DC6_BASELINE' -and $uploadAfterRb -eq 'persisted_upload_payload_8050dc6' -and $activeAfterRb.gitSha -eq $LegacySha)
        totalDurationMs     = [int]$swRb.ElapsedMilliseconds
        measuredHttpDownMs  = $downtimeD.measuredDownMs
        httpProbeFailures   = $downtimeD.failedProbes
        forwardSchemaUndone = ($fwdTblCheck -eq 'NONE')
        baselineDataIntact  = ($markerAfterRb -eq 'LEGACY_8050DC6_BASELINE')
        uploadsVolRestored  = ($uploadAfterRb -eq 'persisted_upload_payload_8050dc6')
        postgresPreserved   = ($pgIdBaseline -eq $pgIdAfterRb)
        nginxPreserved      = ($ngIdBaseline -eq $ngIdAfterRb)
    }

    # --- Stage E-AutoRollback (FIX F): Real Failure-Triggered Automatic Rollbacks via Deploy Orchestrator ---
    Write-Host "[Stage F1] Failure Injection: Real Prisma Migration Failure -> Automatic Coordinated Rollback..." -ForegroundColor Magenta
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $pgContainer, 'psql', '-v', 'ON_ERROR_STOP=1', '-U', 'postgres', '-d', 'gms') -StandardInput "UPDATE `"AppSetting`" SET value = 'TRUE' WHERE key = 'GMS_RESTORE_ALLOWED';`n" -TimeoutMs 15000 -RequireCompleteStandardInput)
    $f1StopFile = Join-Path $env:TEMP "${StgPrefix}_f1_stop"
    Remove-Item -LiteralPath $f1StopFile -Force -ErrorAction SilentlyContinue
    $f1LedgerPath = Join-Path $StgRoot "maintenance\runtime-ledger.json"
    $f1InjectorJob = Start-Job -ScriptBlock {
        param([string]$LedgerPath, [string]$PgContainer, [string]$PgPass, [string]$StopFile)
        $deadline = (Get-Date).AddMinutes(20)
        while ((Get-Date) -lt $deadline -and -not (Test-Path -LiteralPath $StopFile)) {
            if (Test-Path -LiteralPath $LedgerPath -PathType Leaf) {
                try {
                    $lObj = Get-Content -LiteralPath $LedgerPath -Raw -Encoding UTF8 | ConvertFrom-Json
                    if ($lObj -and [string]$lObj.phase -eq 'PREDEPLOY_BACKUP') {
                        'CREATE TABLE "ProductCatalog" (broken_col TEXT PRIMARY KEY);' | & docker exec -i -e "PGPASSWORD=$PgPass" $PgContainer psql -v ON_ERROR_STOP=1 -U postgres -d gms *> $null
                        break
                    }
                } catch {}
            }
            Start-Sleep -Milliseconds 50
        }
    } -ArgumentList $f1LedgerPath, $pgContainer, $PgPass, $f1StopFile
    $oldEapF1 = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    Push-Location $StgRoot
    try {
        $f1Out = & pwsh -NoProfile -File $StgUpdateEntry `
            -Action Deploy -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -ExpectedRuntimeSpecSha256 $StgSpecSha256 -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot `
            -TargetReleaseTag $TargetSha -TargetManifestPath $TargetManifestPath `
            -ChecksumsPath $ChecksumsPath -ProvenanceManifestPath $ProvenanceJsonPath -AttestationEvidenceDir $StgAttestationDir `
            -BackendDigest $TargetBeDig -FrontendDigest $TargetFeDig -MigratorDigest $TargetMigDig `
            -PreviousReleaseTag $LegacySha -PreviousBackendDigest $LegacyBeDig -PreviousFrontendDigest $LegacyFeDig -PreviousMigratorDigest $LegacyMigDig 2>&1
        $f1Exit = $LASTEXITCODE
    } finally {
        Pop-Location
        $ErrorActionPreference = $oldEapF1
        Set-Content -LiteralPath $f1StopFile -Value "stop" -Encoding ASCII
        Wait-Job -Job $f1InjectorJob -Timeout 10 | Out-Null
        Remove-Job -Job $f1InjectorJob -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $f1StopFile -Force -ErrorAction SilentlyContinue
    }
    $f1Ledger = Get-GmsRuntimeLedger -WorkspaceRoot $StgRoot
    $f1Http = try { [int](Invoke-WebRequest -Uri "http://127.0.0.1:$StagingHttpPort/api/health" -UseBasicParsing -TimeoutSec 5).StatusCode } catch { 0 }
    $f1MigCount = [int](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $pgContainer, 'psql', '-t', '-A', '-U', 'postgres', '-d', 'gms') -StandardInput "SELECT COUNT(*) FROM `"_prisma_migrations`" WHERE finished_at IS NOT NULL;`n" -TimeoutMs 15000 -RequireCompleteStandardInput).Stdout.Trim()
    $f1TblRestoredOut = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $pgContainer, 'psql', '-t', '-A', '-U', 'postgres', '-d', 'gms') -StandardInput "SELECT COALESCE(to_regclass('public.`"ProductCatalog`"')::text, 'NONE');`n" -TimeoutMs 15000 -RequireCompleteStandardInput).Stdout.Trim()
    $f1Text = $f1Out | Out-String
    [bool]$f1Passed = ($f1Exit -eq 1 -and ($f1Text -match 'Prisma database migration deployment failed') -and ($f1Text -match 'RESTORE_DONE') -and ($f1Text -match 'GMS RECOVERY ORCHESTRATOR - COMPLETED') -and $f1Ledger.phase -eq 'ROLLBACK_COMPLETED' -and $f1Http -eq 200 -and $f1MigCount -eq 20 -and $f1TblRestoredOut -eq 'NONE')
    if (-not $f1Passed) {
        [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $pgContainer, 'psql', '-v', 'ON_ERROR_STOP=1', '-U', 'postgres', '-d', 'gms') -StandardInput "DROP TABLE IF EXISTS `"ProductCatalog`";`n" -TimeoutMs 15000 -RequireCompleteStandardInput)
        throw "FIX F1 failed migration auto-rollback failed (Exit=$f1Exit, Phase=$($f1Ledger.phase), Http=$f1Http, Mig=$f1MigCount, Tbl=$f1TblRestoredOut): $f1Text"
    }

    Write-Host "[Stage F2] Failure Injection: Post-Migration Backend Healthcheck Failure -> Automatic Coordinated Rollback..." -ForegroundColor Magenta
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $pgContainer, 'psql', '-v', 'ON_ERROR_STOP=1', '-U', 'postgres', '-d', 'gms') -StandardInput "UPDATE `"AppSetting`" SET value = 'TRUE' WHERE key = 'GMS_RESTORE_ALLOWED';`n" -TimeoutMs 15000 -RequireCompleteStandardInput)
    $targetBeImgIdF2 = (& docker inspect --format '{{.Id}}' "ghcr.io/rahmatauliya10/gms-backend@$TargetBeDig" | Out-String).Trim()
    $f2StopFile = Join-Path $env:TEMP "${StgPrefix}_f2_stop"
    Remove-Item -LiteralPath $f2StopFile -Force -ErrorAction SilentlyContinue
    $f2KillerJob = Start-Job -ScriptBlock {
        param([string]$BeContainer, [string]$TargetImageId, [string]$StopFile)
        $deadline = (Get-Date).AddMinutes(20)
        while ((Get-Date) -lt $deadline -and -not (Test-Path -LiteralPath $StopFile)) {
            $raw = (& docker inspect --format '{{.Image}}|{{.State.Status}}' $BeContainer 2>$null | Out-String).Trim()
            if ($raw -match '^([^|]+)\|running$' -and $Matches[1].Trim() -eq $TargetImageId) {
                & docker stop -t 1 $BeContainer *> $null
                break
            }
            Start-Sleep -Milliseconds 100
        }
    } -ArgumentList $baseBackend, $targetBeImgIdF2, $f2StopFile
    $oldEapF2 = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    Push-Location $StgRoot
    try {
        $f2Out = & pwsh -NoProfile -File $StgUpdateEntry `
            -Action Deploy -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -ExpectedRuntimeSpecSha256 $StgSpecSha256 -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot `
            -TargetReleaseTag $TargetSha -TargetManifestPath $TargetManifestPath `
            -ChecksumsPath $ChecksumsPath -ProvenanceManifestPath $ProvenanceJsonPath -AttestationEvidenceDir $StgAttestationDir `
            -BackendDigest $TargetBeDig -FrontendDigest $TargetFeDig -MigratorDigest $TargetMigDig `
            -PreviousReleaseTag $LegacySha -PreviousBackendDigest $LegacyBeDig -PreviousFrontendDigest $LegacyFeDig -PreviousMigratorDigest $LegacyMigDig 2>&1
        $f2Exit = $LASTEXITCODE
    } finally {
        Pop-Location
        $ErrorActionPreference = $oldEapF2
        Set-Content -LiteralPath $f2StopFile -Value "stop" -Encoding ASCII
        Wait-Job -Job $f2KillerJob -Timeout 10 | Out-Null
        Remove-Job -Job $f2KillerJob -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $f2StopFile -Force -ErrorAction SilentlyContinue
    }
    $f2Ledger = Get-GmsRuntimeLedger -WorkspaceRoot $StgRoot
    $f2MigCount = [int](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $pgContainer, 'psql', '-t', '-A', '-U', 'postgres', '-d', 'gms') -StandardInput "SELECT COUNT(*) FROM `"_prisma_migrations`" WHERE finished_at IS NOT NULL;`n" -TimeoutMs 15000 -RequireCompleteStandardInput).Stdout.Trim()
    $f2MaintHeld = (Test-Path -LiteralPath (Join-Path $StgRoot 'maintenance\active') -PathType Leaf)
    $f2Text = $f2Out | Out-String
    $f2ResOut = $null; $f2ResExit = -1
    Push-Location $StgRoot
    $oldEapF2r = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $f2ResOut = & pwsh -NoProfile -File $StgUpdateEntry `
            -Action Resume -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -ExpectedRuntimeSpecSha256 $StgSpecSha256 -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot `
            -TargetReleaseTag $TargetSha -TargetManifestPath $TargetManifestPath `
            -ChecksumsPath $ChecksumsPath -ProvenanceManifestPath $ProvenanceJsonPath -AttestationEvidenceDir $StgAttestationDir `
            -BackendDigest $TargetBeDig -FrontendDigest $TargetFeDig -MigratorDigest $TargetMigDig `
            -PreviousReleaseTag $LegacySha -PreviousBackendDigest $LegacyBeDig -PreviousFrontendDigest $LegacyFeDig -PreviousMigratorDigest $LegacyMigDig 2>&1
        $f2ResExit = $LASTEXITCODE
    } finally { Pop-Location; $ErrorActionPreference = $oldEapF2r }
    $f2Http = try { [int](Invoke-WebRequest -Uri "http://127.0.0.1:$StagingHttpPort/api/health" -UseBasicParsing -TimeoutSec 5).StatusCode } catch { 0 }
    [bool]$f2Passed = ($f2Exit -eq 1 -and ($f2Text -match 'GMS FORWARD RECOVERY') -and $f2Ledger.phase -eq 'FAILED' -and $f2MaintHeld -and $f2MigCount -eq 30 -and $f2ResExit -eq 0 -and $f2Http -eq 200)
    if (-not $f2Passed) { throw "FIX F2 safe post-migration forward recovery failed (Exit=$f2Exit, Phase=$($f2Ledger.phase), MaintHeld=$f2MaintHeld, Mig=$f2MigCount, ResExit=$f2ResExit, Http=$f2Http): $f2Text`nResumeOut=$($f2ResOut | Out-String)" }

    Write-Host "[Stage F3] Failure Injection: Post-Migration Authenticated Smoke Failure -> Safe Forward-Hold & Isolated-Auth Resume..." -ForegroundColor Magenta
    $f3StopFile = Join-Path $env:TEMP "${StgPrefix}_f3_stop"
    Remove-Item -LiteralPath $f3StopFile -Force -ErrorAction SilentlyContinue
    $f3LedgerPath = Join-Path $StgRoot "maintenance\runtime-ledger.json"
    $f3SmokeInjectorJob = Start-Job -ScriptBlock {
        param([string]$LedgerPath, [string]$PgContainer, [string]$PgPass, [string]$StopFile)
        $deadline = (Get-Date).AddMinutes(20)
        while ((Get-Date) -lt $deadline -and -not (Test-Path -LiteralPath $StopFile)) {
            if (Test-Path -LiteralPath $LedgerPath -PathType Leaf) {
                try {
                    $lObj = Get-Content -LiteralPath $LedgerPath -Raw -Encoding UTF8 | ConvertFrom-Json
                    if ($lObj -and [string]$lObj.phase -eq 'CONTAINERS_SWITCHED') {
                        'UPDATE "User" SET "tokenVersion" = "tokenVersion" + 1 WHERE username = ''admin'';' | & docker exec -i -e "PGPASSWORD=$PgPass" $PgContainer psql -v ON_ERROR_STOP=1 -U postgres -d gms *> $null
                        break
                    }
                } catch {}
            }
            Start-Sleep -Milliseconds 100
        }
    } -ArgumentList $f3LedgerPath, $pgContainer, $PgPass, $f3StopFile
    $oldEapF3 = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    Push-Location $StgRoot
    try {
        $f3Out = & pwsh -NoProfile -File $StgUpdateEntry `
            -Action Deploy -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -ExpectedRuntimeSpecSha256 $StgSpecSha256 -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot `
            -TargetReleaseTag $TargetSha -TargetManifestPath $TargetManifestPath `
            -ChecksumsPath $ChecksumsPath -ProvenanceManifestPath $ProvenanceJsonPath -AttestationEvidenceDir $StgAttestationDir `
            -BackendDigest $TargetBeDig -FrontendDigest $TargetFeDig -MigratorDigest $TargetMigDig `
            -PreviousReleaseTag $LegacySha -PreviousBackendDigest $LegacyBeDig -PreviousFrontendDigest $LegacyFeDig -PreviousMigratorDigest $LegacyMigDig 2>&1
        $f3Exit = $LASTEXITCODE
    } finally {
        Pop-Location
        $ErrorActionPreference = $oldEapF3
        Set-Content -LiteralPath $f3StopFile -Value "stop" -Encoding ASCII
        Wait-Job -Job $f3SmokeInjectorJob -Timeout 10 | Out-Null
        Remove-Job -Job $f3SmokeInjectorJob -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $f3StopFile -Force -ErrorAction SilentlyContinue
    }
    $f3Ledger = Get-GmsRuntimeLedger -WorkspaceRoot $StgRoot
    $f3MaintHeld = (Test-Path -LiteralPath (Join-Path $StgRoot 'maintenance\active') -PathType Leaf)
    $f3MigCount = [int](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', "PGPASSWORD=$PgPass", $pgContainer, 'psql', '-t', '-A', '-U', 'postgres', '-d', 'gms') -StandardInput "SELECT COUNT(*) FROM `"_prisma_migrations`" WHERE finished_at IS NOT NULL;`n" -TimeoutMs 15000 -RequireCompleteStandardInput).Stdout.Trim()
    $f3Text = $f3Out | Out-String
    $env:SMOKE_ACCESS_TOKEN = ''
    $f3ResOut = $null; $f3ResExit = -1
    Push-Location $StgRoot
    $oldEapF3r = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $f3ResOut = & pwsh -NoProfile -File $StgUpdateEntry `
            -Action Resume -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -ExpectedRuntimeSpecSha256 $StgSpecSha256 -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot `
            -TargetReleaseTag $TargetSha -TargetManifestPath $TargetManifestPath `
            -ChecksumsPath $ChecksumsPath -ProvenanceManifestPath $ProvenanceJsonPath -AttestationEvidenceDir $StgAttestationDir `
            -BackendDigest $TargetBeDig -FrontendDigest $TargetFeDig -MigratorDigest $TargetMigDig `
            -PreviousReleaseTag $LegacySha -PreviousBackendDigest $LegacyBeDig -PreviousFrontendDigest $LegacyFeDig -PreviousMigratorDigest $LegacyMigDig `
            -AllowRecoveryAuthBootstrap -SmokeOperatorUser 'admin' -SmokeOperatorPassword $AdminPass 2>&1
        $f3ResExit = $LASTEXITCODE
    } finally { Pop-Location; $ErrorActionPreference = $oldEapF3r }
    $f3Http = try { [int](Invoke-WebRequest -Uri "http://127.0.0.1:$StagingHttpPort/api/health" -UseBasicParsing -TimeoutSec 5).StatusCode } catch { 0 }
    [bool]$f3Passed = ($f3Exit -eq 1 -and ($f3Text -match 'smoke verification FAILED|Strict smoke test did not produce') -and $f3Ledger.phase -eq 'FAILED' -and $f3MaintHeld -and $f3MigCount -eq 30 -and $f3ResExit -eq 0 -and $f3Http -eq 200)
    if (-not $f3Passed) { throw "FIX F3 failed smoke forward-hold + resume failed (Exit=$f3Exit, Phase=$($f3Ledger.phase), MaintHeld=$f3MaintHeld, Mig=$f3MigCount, ResExit=$f3ResExit, Http=$f3Http): $f3Text`nResumeOut=$($f3ResOut | Out-String)" }

    $evidence['stages']['automaticFailureTriggeredRollbacks'] = [ordered]@{
        passed                        = ($f1Passed -and $f2Passed -and $f3Passed)
        failedMigrationAutoRollback   = $f1Passed
        failedBackendStartupRollback  = $f2Passed
        failedAuthSmokeAutoRollback   = $f3Passed
    }

    # --- Stage E: Interrupted Ledger Hard-Stop, Concurrent Lock Rejection, Stopped & Missing Container Recovery ---
    Write-Host "[Stage E] Testing interrupted ledger hard-stop, watchdog lock guard, stopped & missing container recovery..." -ForegroundColor Yellow
    [void](Write-GmsRuntimeLedger -WorkspaceRoot $StgRoot -Operation 'Deploy' -Phase 'MIGRATION_STARTED' -OperationId 'stg-int-op' -PreviousReleaseSha $LegacySha -TargetReleaseTag $TargetSha -PreviousDigests @{ backend = $LegacyBeDig; frontend = $LegacyFeDig; migrator = $LegacyMigDig } -RuntimeMode 'DockerCli' -RuntimeSpecPath $StgSpecPath -RollbackManifestPath (Join-Path $StgRoot "backups\local\MISSING_MANIFEST.json") -MutationStarted $true -MigrationStarted $true)
    $oldEapRec = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $recOut = & pwsh -NoProfile -File $StgUpdateEntry -Action Recover -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot 2>&1
        $recExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEapRec }
    $interruptedHardStop = ($recExit -ne 0 -and (($recOut | Out-String) -match 'CRITICAL RECOVERY HARD STOP'))

    Set-Content -LiteralPath (Join-Path $StgRoot "maintenance\active") -Value "MAINTENANCE_ACTIVE_DEPLOY" -Encoding UTF8
    $oldEapE = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $wdBlockedOut = & pwsh -NoProfile -File $StgWatchdogEntry `
            -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot 2>&1
        $wdBlockedExit = $LASTEXITCODE

        # Clear maintenance & interrupted ledger, stop backend container, let Watchdog recover cold boot via active-release.json!
        Remove-Item -LiteralPath (Join-Path $StgRoot "maintenance\active") -Force -ErrorAction SilentlyContinue
        Clear-GmsRuntimeLedger -WorkspaceRoot $StgRoot
        & docker stop $baseBackend | Out-Null

        $swRec = [System.Diagnostics.Stopwatch]::StartNew()
        $wdRecOut = & pwsh -NoProfile -File $StgWatchdogEntry `
            -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot 2>&1
        $wdRecExit = $LASTEXITCODE
        $swRec.Stop()

        # Delete backend container completely & verify Watchdog recreates missing container from immutable active-release.json!
        & docker rm -f $baseBackend | Out-Null
        $wdMissingOut = & pwsh -NoProfile -File $StgWatchdogEntry `
            -RuntimeMode DockerCli -RuntimeSpecPath $StgSpecPath -EnvFilePath $StgEnvFile -ProjectName $StgPrefix -StateRoot $StgRoot 2>&1
        $wdMissingExit = $LASTEXITCODE
        $missingRecBeId = (& docker inspect --format '{{.Id}}' $baseBackend 2>$null | Out-String).Trim()
        $finalHttp = Invoke-WebRequest -Uri "http://127.0.0.1:$StagingHttpPort/api/health" -UseBasicParsing -TimeoutSec 5

        # --- Stage G (FIX F): Full 5-Image Docker Archive Save / Load Restore Drill ---
        Write-Host "[Stage G] Executing full 5-image archive docker save + docker load verification..." -ForegroundColor Cyan
        $archiveTar = Join-Path $StgRoot "gms-five-images.tar"
        $fiveImages = @(
            $PostgresImg,
            $NginxImg,
            "ghcr.io/rahmatauliya10/gms-backend@$TargetBeDig",
            "ghcr.io/rahmatauliya10/gms-frontend@$TargetFeDig",
            "ghcr.io/rahmatauliya10/gms-backend-migrator@$TargetMigDig"
        )
        & docker save -o $archiveTar @fiveImages 2>&1 | Out-Null
        [bool]$saveOk = ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $archiveTar -PathType Leaf))
        [int64]$archiveBytes = if ($saveOk) { (Get-Item -LiteralPath $archiveTar).Length } else { 0 }
        & docker load -i $archiveTar 2>&1 | Out-Null
        [bool]$loadOk = ($LASTEXITCODE -eq 0)
    } finally { $ErrorActionPreference = $oldEapE }
    [bool]$all5InspectOk = $true
    foreach ($im5 in $fiveImages) {
        $null = (& docker image inspect --format '{{.Id}}' $im5 2>$null | Out-String)
        if ($LASTEXITCODE -ne 0) { $all5InspectOk = $false }
    }
    Remove-Item -LiteralPath $archiveTar -Force -ErrorAction SilentlyContinue

    $evidence['stages']['watchdogAndInterruptedRecovery'] = [ordered]@{
        interruptedMissingManifestHardStop = $interruptedHardStop
        watchdogBlockedDuringFreeze        = ($wdBlockedExit -eq 3 -and (($wdBlockedOut | Out-String) -match 'WATCHDOG WRITER STARTUP BLOCKED'))
        watchdogColdBootRecovered          = ($wdRecExit -eq 0)
        watchdogMissingContainerRecovered  = ($wdMissingExit -eq 0 -and -not [string]::IsNullOrWhiteSpace($missingRecBeId))
        coldBootRecoveryMs                 = [int]$swRec.ElapsedMilliseconds
        postRecoveryHttpStatus             = [int]$finalHttp.StatusCode
    }
    $evidence['stages']['fiveImageArchiveRestoreDrill'] = [ordered]@{
        passed       = ($saveOk -and $archiveBytes -gt 0 -and $loadOk -and $all5InspectOk)
        archiveBytes = $archiveBytes
        imagesCount  = $fiveImages.Count
        allDigestsVerified = $all5InspectOk
    }

    $LiveProdPgAfter = (& docker ps -a -q -f "name=^/gate-system-postgres$" 2>$null | Out-String).Trim()
    $evidence['isolationScope']['prodUntouched'] = ($LiveProdPgBefore -eq $LiveProdPgAfter)

    $evidence['overallPassed'] = (
        $evidence['stages']['baselineAndLeastPrivilege']['passed'] -and
        $evidence['stages']['preflightAndPlan']['passed'] -and
        $evidence['stages']['preMutationFailClosedGuard']['passed'] -and
        $evidence['stages']['forwardDeploymentAndE2E']['passed'] -and
        $evidence['stages']['orchestratorRollbackTo8050dc6']['passed'] -and
        $evidence['stages']['automaticFailureTriggeredRollbacks']['passed'] -and
        $evidence['stages']['watchdogAndInterruptedRecovery']['interruptedMissingManifestHardStop'] -and
        $evidence['stages']['watchdogAndInterruptedRecovery']['watchdogBlockedDuringFreeze'] -and
        $evidence['stages']['watchdogAndInterruptedRecovery']['watchdogColdBootRecovered'] -and
        $evidence['stages']['watchdogAndInterruptedRecovery']['watchdogMissingContainerRecovered'] -and
        $evidence['stages']['fiveImageArchiveRestoreDrill']['passed'] -and
        $evidence['isolationScope']['prodUntouched']
    )

    Set-Content -LiteralPath $EvidenceOutputPath -Value ($evidence | ConvertTo-Json -Depth 10) -Encoding UTF8
    Write-Host "`n==============================================================================" -ForegroundColor Green
    Write-Host "FMS-SKD TRUE E2E STAGING REHEARSAL COMPLETE! OverallPassed=$($evidence['overallPassed'])" -ForegroundColor Green
    Write-Host "  Forward Deploy Total=$($swFwd.ElapsedMilliseconds)ms | HTTP Downtime=$($downtimeC.measuredDownMs)ms" -ForegroundColor Green
    Write-Host "  Orchestrator Rollback Total=$($swRb.ElapsedMilliseconds)ms | HTTP Downtime=$($downtimeD.measuredDownMs)ms" -ForegroundColor Green
    Write-Host "  Watchdog Cold Boot Recovery=$($swRec.ElapsedMilliseconds)ms" -ForegroundColor Green
    Write-Host "  Evidence saved to: $EvidenceOutputPath" -ForegroundColor Gray
    Write-Host "==============================================================================" -ForegroundColor Green

    if (-not $evidence['overallPassed']) {
        exit 1
    }
    exit 0
} finally {
    Set-Location $origCwd
    $env:GMS_RELEASE_COMMIT_SHA = $prevRelShaEnv
    $env:SMOKE_ACCESS_TOKEN = $prevSmokeToken
    $env:PROD_API_URL = $prevApiUrl
    $env:PROD_FRONTEND_URL = $prevFeUrl
    $env:CORS_ORIGIN = $prevCors

    Remove-Item -LiteralPath $ProbeSentinel -Force -ErrorAction SilentlyContinue
    foreach ($cn in @("${StgPrefix}-nginx", "${StgPrefix}-frontend", "${StgPrefix}-backend", "${StgPrefix}-migrator", "${StgPrefix}-postgres")) {
        & docker rm -f -v $cn 2>$null | Out-Null
    }
    foreach ($nn in @("${StgPrefix}_proxy-net", "${StgPrefix}_db-net")) {
        & docker network rm $nn 2>$null | Out-Null
    }
    foreach ($vn in @("${StgPrefix}_pgdata", "${StgPrefix}_audit_logs", "${StgPrefix}_uploads", "${StgPrefix}_backups_local", "${StgPrefix}_backups_nas")) {
        & docker volume rm $vn 2>$null | Out-Null
    }
    Remove-Item -LiteralPath $StgRoot -Recurse -Force -ErrorAction SilentlyContinue
}

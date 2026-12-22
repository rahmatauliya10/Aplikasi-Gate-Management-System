# Real 8050dc6 backend and historical migration integration test.
# All resources are strictly isolated, digest-pinned (--pull=never), internal-network-only, and disposable.
param(
    [Parameter(Mandatory = $false)]
    [string]$ModuleRoot = '',

    [Parameter(Mandatory = $false)]
    [string]$EvidencePath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

if ([string]::IsNullOrWhiteSpace($ModuleRoot)) {
    $ModuleRoot = Join-Path $PSScriptRoot 'runtime'
}

$rdBinDir = 'C:\Program Files\Rancher Desktop\resources\resources\win32\bin'
if (-not (Get-Command docker -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $rdBinDir -PathType Container)) {
    $env:PATH = "$rdBinDir$([System.IO.Path]::PathSeparator)$env:PATH"
}

Import-Module (Join-Path $ModuleRoot 'Gms.Runtime.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $ModuleRoot 'Gms.Runtime.DockerCli.psm1') -Force -DisableNameChecking

$revision = '8050dc63c1ac0396f872a5ed9632d64198ecb0cc'
$backendImage = 'ghcr.io/rahmatauliya10/gms-backend@sha256:58a3321922a98c12f9e49604e4e04f5e3f45d94dde815e2f78d533b6d307f66c'
$postgresImage = 'postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d'
$approvedImages = @($backendImage, $postgresImage)

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if ([string]::IsNullOrWhiteSpace($EvidencePath)) {
    $EvidencePath = Join-Path $root 'artifacts/local-qualification/real-recovery-auth-evidence.json'
}

$tag = [guid]::NewGuid().ToString('N').Substring(0, 12)
$project = "gms-real-auth-$tag"
$tmp = Join-Path ([IO.Path]::GetTempPath()) "gms-real-auth-$tag"
$net = "gms-real-auth-db-$tag"
$db = "gms-real-auth-pg-$tag"
$beHttp = "gms-real-auth-http-$tag"
$pgVol = "gms-real-auth-pgdata-$tag"
$pgDb = "gms_auth_$tag"
$pgUser = 'postgres'

$pass = "TestPassword-${tag}-secret"
$pgpass = "PgPassword-${tag}-secret"
$appPass = "AppPassword-${tag}-secret"
$bkpPass = "BkpPassword-${tag}-secret"
$jwt = "jwt-access-test-secret-32-characters-$tag"
$refresh = "jwt-refresh-test-secret-32-characters-$tag"
$bkpSig = "backup-test-signature-key-32-chars-$tag"
$script:secrets = @($pass, $pgpass, $appPass, $bkpPass, $jwt, $refresh, $bkpSig)
$script:cases = [System.Collections.Generic.List[object]]::new()

function Record-Case {
    param([string]$Name, [bool]$Passed, [string]$Detail)
    $safeDetail = ConvertTo-GmsRedactedDiagnostic -Text $Detail
    foreach ($s in $script:secrets) {
        if (-not [string]::IsNullOrEmpty($s) -and $safeDetail.Contains($s)) {
            throw "CRITICAL SECRET LEAK in diagnostic for '$Name'"
        }
    }
    $script:cases.Add([ordered]@{
        name   = $Name
        status = if ($Passed) { 'PASSED' } else { 'FAILED' }
        detail = $safeDetail
    })
    if ($Passed) {
        Write-Host "PASS $Name - $safeDetail" -ForegroundColor Green
    } else {
        throw "FAIL $Name - $safeDetail"
    }
}

function Assert-IsolatedDockerArgs {
    param([string[]]$Arguments)
    if ($null -eq $Arguments -or $Arguments.Count -eq 0) {
        throw 'ISOLATION ASSERTION FAILED: Empty Docker argument list.'
    }
    $sub = $Arguments[0]
    $joined = $Arguments -join ' '

    foreach ($forbidden in @('--publish', '--publish-all', '--network=host', '--net=host', '--pull=always', '--pull=missing')) {
        if ($Arguments -contains $forbidden) {
            throw "ISOLATION ASSERTION FAILED: Forbidden argument '$forbidden' in docker $sub."
        }
    }
    for ($i = 0; $i -lt $Arguments.Count; $i++) {
        $arg = $Arguments[$i]
        if ($arg -eq '-p' -or $arg -eq '-P' -or $arg -like '-p=*' -or $arg -like '--publish=*') {
            throw "ISOLATION ASSERTION FAILED: Host port publishing '$arg' is forbidden."
        }
        if (($arg -eq '--network' -or $arg -eq '--net') -and ($i + 1 -lt $Arguments.Count) -and $Arguments[$i + 1] -eq 'host') {
            throw 'ISOLATION ASSERTION FAILED: Host networking is forbidden.'
        }
        if ($arg -match 'gate-system|aplikasigatemanagementsystem|gms-prod|fms-skd|GMS-Release|GMS-Production') {
            throw "ISOLATION ASSERTION FAILED: Production identifier detected in Docker arguments ('$arg')."
        }
    }

    if ($sub -eq 'build' -or $sub -eq 'pull' -or $sub -eq 'push') {
        throw "ISOLATION ASSERTION FAILED: Docker '$sub' is strictly prohibited in authorized integration test."
    }
    if ($sub -eq 'network' -and $Arguments.Count -ge 2 -and $Arguments[1] -eq 'create') {
        if ($Arguments -notcontains '--internal') {
            throw "ISOLATION ASSERTION FAILED: Docker network create must specify '--internal'."
        }
        if ($joined -notmatch [regex]::Escape("com.gms.test.run=$tag")) {
            throw 'ISOLATION ASSERTION FAILED: Docker network create missing test ownership label.'
        }
    }
    if ($sub -eq 'volume' -and $Arguments.Count -ge 2 -and $Arguments[1] -eq 'create') {
        if ($joined -notmatch [regex]::Escape("com.gms.test.run=$tag")) {
            throw 'ISOLATION ASSERTION FAILED: Docker volume create missing test ownership label.'
        }
    }
    if ($sub -eq 'run') {
        if ($Arguments -notcontains '--pull=never') {
            throw "ISOLATION ASSERTION FAILED: 'docker run' MUST specify '--pull=never'."
        }
        if ($joined -notmatch [regex]::Escape("com.gms.test.run=$tag")) {
            throw "ISOLATION ASSERTION FAILED: 'docker run' missing test ownership label."
        }
        if ($Arguments -contains '-d') {
            $hasNoRestart = ($Arguments -contains '--restart=no')
            if (-not $hasNoRestart) {
                for ($i = 0; $i -lt ($Arguments.Count - 1); $i++) {
                    if ($Arguments[$i] -eq '--restart' -and $Arguments[$i + 1] -eq 'no') {
                        $hasNoRestart = $true; break
                    }
                }
            }
            if (-not $hasNoRestart) {
                throw "ISOLATION ASSERTION FAILED: Detached container must specify '--restart=no'."
            }
        }
        $hasApprovedImage = $false
        foreach ($img in $approvedImages) {
            if ($Arguments -contains $img) { $hasApprovedImage = $true; break }
        }
        if (-not $hasApprovedImage) {
            throw 'ISOLATION ASSERTION FAILED: Container image is not in the explicitly authorized digest list.'
        }
        for ($i = 0; $i -lt ($Arguments.Count - 1); $i++) {
            if ($Arguments[$i] -eq '-v' -or $Arguments[$i] -eq '--volume') {
                $mountSpec = $Arguments[$i + 1]
                if ($mountSpec -ne "${pgVol}:/var/lib/postgresql/data") {
                    throw "ISOLATION ASSERTION FAILED: Unexpected mount '$mountSpec'."
                }
            }
        }
    }
}

function Run-Docker {
    param([string[]]$Arguments, [string]$InputText = $null, [int]$Timeout = 1200000)
    Assert-IsolatedDockerArgs -Arguments $Arguments
    $r = if ($null -ne $InputText) {
        Invoke-GmsNativeProcess -FilePath docker -ArgumentList $Arguments -StandardInput $InputText -TimeoutMs $Timeout -RequireCompleteStandardInput
    } else {
        Invoke-GmsNativeProcess -FilePath docker -ArgumentList $Arguments -TimeoutMs $Timeout
    }
    if ($r.ExitCode -ne 0 -or $r.TimedOut) {
        $safeErr = ConvertTo-GmsRedactedDiagnostic -Text ($r.Stdout + "`n" + $r.Stderr + "`n" + $r.StdinError)
        throw "Isolated Docker step '$($Arguments[0])' failed (exit $($r.ExitCode)): $safeErr"
    }
    return $r.Stdout.Trim()
}

function Sql {
    param([string]$Query)
    $r = Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('exec', '-i', '-e', 'PGPASSWORD', $db, 'psql', '-X', '-U', $pgUser, '-d', $pgDb, '-v', 'ON_ERROR_STOP=1', '-t', '-A') -Environment @{ PGPASSWORD = $pgpass } -StandardInput ($Query + "`n") -TimeoutMs 60000 -RequireCompleteStandardInput
    if ($r.ExitCode -ne 0 -or $r.TimedOut) {
        $safeErr = ConvertTo-GmsRedactedDiagnostic -Text ($r.Stdout + "`n" + $r.Stderr)
        throw "Isolated psql query failed (exit $($r.ExitCode)): $safeErr"
    }
    return $r.Stdout.Trim()
}

function Reject {
    param([string]$Name, [scriptblock]$Block, [string]$Expected)
    $failure = ''
    try { & $Block | Out-Null } catch { $failure = $_.Exception.Message }
    if (-not $failure -or $failure -notmatch $Expected) {
        throw "Expected rejection for $Name (pattern '$Expected'); got: '$failure'"
    }
    foreach ($secret in $script:secrets) {
        if (-not [string]::IsNullOrEmpty($secret) -and $failure.Contains($secret)) {
            throw "Secret leaked in $Name diagnostic"
        }
    }
    Record-Case -Name "Precheck Reject: $Name" -Passed $true -Detail "Rejected as expected ($Expected)"
}

function Get-GitBlobSha1Hex {
    param([byte[]]$Bytes)
    $header = [System.Text.Encoding]::ASCII.GetBytes("blob $($Bytes.Length)`0")
    $combined = New-Object byte[] ($header.Length + $Bytes.Length)
    [System.Buffer]::BlockCopy($header, 0, $combined, 0, $header.Length)
    [System.Buffer]::BlockCopy($Bytes, 0, $combined, $header.Length, $Bytes.Length)
    $sha1 = [System.Security.Cryptography.SHA1]::Create()
    try {
        return ([System.BitConverter]::ToString($sha1.ComputeHash($combined)) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha1.Dispose()
    }
}

$hostTelemetry = [ordered]@{}
$schemaChecks = [ordered]@{}

try {
    # ==========================================================================
    # Section 2: Development Host & Immutable Digest Pre-Execution Verification
    # ==========================================================================
    $isWin = Test-GmsIsWindows
    if (-not [string]::IsNullOrWhiteSpace($env:DOCKER_HOST) -or -not [string]::IsNullOrWhiteSpace($env:DOCKER_CONTEXT)) {
        throw "HOST VERIFICATION FAILED: DOCKER_HOST or DOCKER_CONTEXT is set and may redirect execution."
    }
    $ctxName = Run-Docker @('context', 'show')
    if ($ctxName -cne 'default') {
        throw "HOST VERIFICATION FAILED: Active Docker context is '$ctxName', expected 'default'."
    }
    $ctxEndpoint = Run-Docker @('context', 'inspect', 'default', '--format', '{{.Endpoints.docker.Host}}')
    $engineName = Run-Docker @('info', '--format', '{{.Name}}')
    $engineOs = Run-Docker @('info', '--format', '{{.OperatingSystem}}')
    if ($isWin) {
        if ($env:COMPUTERNAME -cne 'PLANT03') {
            throw "HOST VERIFICATION FAILED: Expected computer name PLANT03, got '$($env:COMPUTERNAME)'."
        }
        if ($ctxEndpoint -cne 'npipe:////./pipe/docker_engine') {
            throw "HOST VERIFICATION FAILED: Expected local Windows named pipe endpoint, got '$ctxEndpoint'."
        }
        if ($engineName -cne 'PLANT03' -or $engineOs -notmatch 'Rancher Desktop') {
            throw "HOST VERIFICATION FAILED: Docker Engine '$engineName' ($engineOs) does not match PLANT03 Rancher Desktop."
        }
    }
    foreach ($img in $approvedImages) {
        $inspRes = Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('image', 'inspect', '--format', '{{.Id}}|{{json .RepoDigests}}', $img) -TimeoutMs 15000
        if ($inspRes.ExitCode -ne 0) {
            throw "MISSING AUTHORIZED IMAGE: '$img' is not available locally. Automatic pulls are prohibited."
        }
        $expectedDigest = ($img -split '@')[1]
        if (-not $inspRes.Stdout.Contains($expectedDigest)) {
            throw "IMAGE DIGEST MISMATCH: Local image '$img' does not match required digest '$expectedDigest'."
        }
    }
    $hostTelemetry = [ordered]@{
        computerName   = $env:COMPUTERNAME
        dockerContext  = $ctxName
        dockerEndpoint = $ctxEndpoint
        engineName     = $engineName
        engineOs       = $engineOs
        backendImage   = $backendImage
        postgresImage  = $postgresImage
    }
    Record-Case -Name 'Host & Immutable Digest Verification' -Passed $true -Detail "Host=$($env:COMPUTERNAME), context=$ctxName, engine=$engineName ($engineOs), 2 digests verified"

    # ==========================================================================
    # Extract & Cryptographically Verify Exact 20 Historical Migrations (8050dc6)
    # ==========================================================================
    New-Item -ItemType Directory -Path $tmp | Out-Null
    $archive = Join-Path $tmp 'revision.tar'
    $git = Invoke-GmsNativeProcess -FilePath git -ArgumentList @('-C', $root, 'archive', '--format=tar', '-o', $archive, $revision, 'backend/prisma/migrations') -TimeoutMs 60000
    if ($git.ExitCode -ne 0) { throw "Required exact historical commit '$revision' unavailable; fetch full git history." }
    $extract = Invoke-GmsNativeProcess -FilePath tar -ArgumentList @('-xf', $archive, '-C', $tmp) -TimeoutMs 60000
    if ($extract.ExitCode -ne 0) { throw 'Cannot extract historical migrations.' }

    $migRoot = Join-Path $tmp 'backend/prisma/migrations'
    $lockFile = Join-Path $migRoot 'migration_lock.toml'
    if (-not (Test-Path -LiteralPath $lockFile -PathType Leaf)) { throw 'Missing historical migration_lock.toml.' }
    $lockRaw = Get-Content -LiteralPath $lockFile -Raw -Encoding UTF8
    if ($lockRaw -notmatch 'provider\s*=\s*"postgresql"') { throw 'Unexpected migration_lock.toml provider.' }

    $treeRes = Invoke-GmsNativeProcess -FilePath git -ArgumentList @('-C', $root, 'ls-tree', '-r', $revision, '--', 'backend/prisma/migrations') -TimeoutMs 30000
    if ($treeRes.ExitCode -ne 0) { throw 'Failed reading git tree for historical migrations.' }
    $gitBlobs = @{}
    foreach ($line in ($treeRes.Stdout -split "`r?`n")) {
        if ($line -match '^\d+\s+blob\s+([a-f0-9]{40})\t(.+)$') {
            $gitBlobs[$Matches[2]] = $Matches[1]
        }
    }

    $migDirs = @(Get-ChildItem -LiteralPath $migRoot -Directory | Sort-Object Name)
    if ($migDirs.Count -ne 20) {
        throw "Expected exactly 20 historical migration directories at $revision, found $($migDirs.Count)."
    }

    $prevTs = ''
    $migrationsToApply = [System.Collections.Generic.List[object]]::new()
    foreach ($dir in $migDirs) {
        if ($dir.Name -notmatch '^(\d{14})_([a-z0-9_]+)$') {
            throw "Invalid migration directory name format: '$($dir.Name)'."
        }
        $ts = $Matches[1]
        if ($prevTs -and ($ts -le $prevTs)) {
            throw "Migration ordering violation: '$($dir.Name)' timestamp is not strictly greater than '$prevTs'."
        }
        $prevTs = $ts
        $sqlPath = Join-Path $dir.FullName 'migration.sql'
        if (-not (Test-Path -LiteralPath $sqlPath -PathType Leaf)) {
            throw "Missing migration.sql in '$($dir.Name)'."
        }
        $bytes = [System.IO.File]::ReadAllBytes($sqlPath)
        if ($bytes.Length -eq 0) {
            throw "Empty migration.sql in '$($dir.Name)'."
        }
        $relKey = "backend/prisma/migrations/$($dir.Name)/migration.sql"
        $actualBlobSha1 = Get-GitBlobSha1Hex -Bytes $bytes
        if (-not $gitBlobs.ContainsKey($relKey) -or $gitBlobs[$relKey] -cne $actualBlobSha1) {
            throw "Integrity mismatch on '$relKey': git blob=$($gitBlobs[$relKey]) vs extracted=$actualBlobSha1."
        }
        $sha256 = (Get-FileHash -LiteralPath $sqlPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $migrationsToApply.Add([ordered]@{
            name   = $dir.Name
            sha256 = $sha256
            sql    = [System.Text.Encoding]::UTF8.GetString($bytes)
        })
    }
    Record-Case -Name 'Historical Migration Integrity & Ordering (8050dc6)' -Passed $true -Detail "Verified 20/20 migrations in strict timestamp order matching git blob SHA-1"

    # ==========================================================================
    # Create Isolated Internal Network, Disposable Volume & PG15 Container
    # ==========================================================================
    [void](Run-Docker @(
        'network', 'create', '--driver', 'bridge', '--internal',
        '--label', 'com.gms.managed=true',
        '--label', "com.gms.project=$project",
        '--label', 'com.gms.test=p0-39-real-auth',
        '--label', "com.gms.test.run=$tag",
        '--label', 'com.gms.network=db-net',
        $net
    ))
    [void](Run-Docker @(
        'volume', 'create',
        '--label', 'com.gms.managed=true',
        '--label', "com.gms.project=$project",
        '--label', 'com.gms.test=p0-39-real-auth',
        '--label', "com.gms.test.run=$tag",
        $pgVol
    ))
    [void](Run-Docker @(
        'run', '-d', '--pull=never', '--restart=no',
        '--name', $db,
        '--network', $net, '--network-alias', 'postgres',
        '-v', "${pgVol}:/var/lib/postgresql/data",
        '--label', 'com.gms.managed=true',
        '--label', "com.gms.project=$project",
        '--label', 'com.gms.service=postgres',
        '--label', 'com.gms.test=p0-39-real-auth',
        '--label', "com.gms.test.run=$tag",
        '-e', "POSTGRES_USER=$pgUser",
        '-e', "POSTGRES_PASSWORD=$pgpass",
        '-e', "POSTGRES_DB=$pgDb",
        $postgresImage
    ))

    $ready = $false
    for ($i = 0; $i -lt 60; $i++) {
        $probe = Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('exec', '-e', 'PGPASSWORD', $db, 'psql', '-U', $pgUser, '-d', $pgDb, '-t', '-A', '-c', 'SELECT 1') -Environment @{ PGPASSWORD = $pgpass } -TimeoutMs 5000
        if ($probe.ExitCode -eq 0 -and $probe.Stdout.Trim() -eq '1') { $ready = $true; break }
        Start-Sleep -Seconds 1
    }
    if (-not $ready) { throw 'Isolated PostgreSQL 15 failed to become ready.' }

    # Apply 20 historical SQL migrations directly without building/pulling an unauthorized migrator image
    [void](Sql @'
CREATE TABLE "_prisma_migrations" (
    "id" VARCHAR(36) PRIMARY KEY,
    "checksum" VARCHAR(64) NOT NULL,
    "finished_at" TIMESTAMPTZ,
    "migration_name" VARCHAR(255) NOT NULL,
    "logs" TEXT,
    "rolled_back_at" TIMESTAMPTZ,
    "started_at" TIMESTAMPTZ NOT NULL DEFAULT now(),
    "applied_steps_count" INTEGER NOT NULL DEFAULT 1
);
'@)
    foreach ($mig in $migrationsToApply) {
        [void](Sql $mig.sql)
        $migId = [guid]::NewGuid().ToString()
        $migNameEsc = $mig.name.Replace("'", "''")
        [void](Sql "INSERT INTO `"_prisma_migrations`" (`"id`", `"checksum`", `"finished_at`", `"migration_name`", `"applied_steps_count`") VALUES ('$migId', '$($mig.sha256)', now(), '$migNameEsc', 1);")
    }

    $count = Sql 'SELECT count(*) FROM "_prisma_migrations" WHERE finished_at IS NOT NULL AND rolled_back_at IS NULL;'
    if ([int]$count -ne 20) { throw "Incomplete migration history for immutable 8050dc6: count=$count" }

    # ==========================================================================
    # Section 3: Historical Schema Assertions
    # ==========================================================================
    $userSchema = Sql @'
SELECT string_agg(column_name || ':' || udt_name, ',' ORDER BY column_name)
FROM information_schema.columns
WHERE table_schema='public' AND table_name='User'
AND column_name IN ('id','role','temporaryPasswordExpiresAt','createdAt','updatedAt','lastLoginAt','passwordChangedAt','password','passwordHash');
'@
    $expectedUserSchema = 'createdAt:timestamp,id:text,lastLoginAt:timestamp,password:text,passwordChangedAt:timestamp,role:Role,temporaryPasswordExpiresAt:timestamp,updatedAt:timestamp'
    if ($userSchema -cne $expectedUserSchema) {
        throw "Historical User schema mismatch. Expected '$expectedUserSchema', got '$userSchema'."
    }
    $pwHashCount = Sql "SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='User' AND column_name='passwordHash';"
    if ([int]$pwHashCount -ne 0) {
        throw 'Unexpected physical User.passwordHash column detected.'
    }
    $roleEnum = Sql "SELECT string_agg(e.enumlabel, ',' ORDER BY e.enumsortorder) FROM pg_enum e JOIN pg_type t ON e.enumtypid = t.oid JOIN pg_namespace n ON n.oid = t.typnamespace WHERE n.nspname='public' AND t.typname='Role';"
    if ($roleEnum -cne 'ADMIN,SECURITY,WAREHOUSE,QC') {
        throw "Historical PostgreSQL Role enum mismatch: '$roleEnum'."
    }
    $activitySchema = Sql @'
SELECT string_agg(column_name || ':' || udt_name, ',' ORDER BY ordinal_position)
FROM information_schema.columns
WHERE table_schema='public' AND table_name='ActivityLog';
'@
    $expectedActivitySchema = 'id:text,userId:text,userName:text,role:text,action:text,module:text,description:text,referenceId:text,status:text,ipAddress:text,userAgent:text,createdAt:timestamp'
    if ($activitySchema -cne $expectedActivitySchema) {
        throw "Historical ActivityLog schema mismatch. Expected '$expectedActivitySchema', got '$activitySchema'."
    }
    $schemaChecks = [ordered]@{
        migrationCount    = [int]$count
        userColumns       = $userSchema
        passwordHashCols  = [int]$pwHashCount
        roleEnum          = $roleEnum
        activityLogSchema = $activitySchema
    }
    Record-Case -Name 'Historical 8050dc6 Schema Verification' -Passed $true -Detail "20 migrations applied; User.password=text (no passwordHash), Role=($roleEnum), ActivityLog verified"

    # Least-privilege synthetic DB roles
    [void](Sql "CREATE ROLE gms_app LOGIN PASSWORD '$appPass'; CREATE ROLE gms_backup LOGIN PASSWORD '$bkpPass'; GRANT USAGE ON SCHEMA public TO gms_app, gms_backup; GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO gms_app; GRANT SELECT ON ALL TABLES IN SCHEMA public TO gms_backup; GRANT USAGE, SELECT, UPDATE ON ALL SEQUENCES IN SCHEMA public TO gms_app;")

    # Hash synthetic password using real authorized backend image (isolated --network none --pull=never)
    $hashJs = "let b='';process.stdin.on('data',c=>b+=c);process.stdin.on('end',async()=>process.stdout.write(await require('argon2').hash(b)));"
    $hash = Run-Docker @(
        'run', '--rm', '--pull=never', '-i', '--network', 'none',
        '--label', 'com.gms.managed=true',
        '--label', "com.gms.project=$project",
        '--label', 'com.gms.test=p0-39-real-auth',
        '--label', "com.gms.test.run=$tag",
        '--entrypoint', 'node', $backendImage, '-e', $hashJs
    ) $pass

    [void](Sql @"
INSERT INTO "User" (id, email, username, password, name, role, "updatedAt") VALUES
  ('sec', 'sec@example.invalid', 'sec', '$hash', 'Security', 'SECURITY', now()),
  ('wh_scoped', 'wh_scoped@example.invalid', 'wh_scoped', '$hash', 'Warehouse Scoped', 'WAREHOUSE', now()),
  ('wh_unscoped', 'wh_unscoped@example.invalid', 'wh_unscoped', '$hash', 'Warehouse Unscoped', 'WAREHOUSE', now()),
  ('qc_scoped', 'qc_scoped@example.invalid', 'qc_scoped', '$hash', 'QC Scoped', 'QC', now()),
  ('qc_unscoped', 'qc_unscoped@example.invalid', 'qc_unscoped', '$hash', 'QC Unscoped', 'QC', now()),
  ('adm', 'adm@example.invalid', 'adm', '$hash', 'Admin', 'ADMIN', now()),
  ('must_change', 'must_change@example.invalid', 'must_change', '$hash', 'Must Change', 'SECURITY', now()),
  ('disabled', 'disabled@example.invalid', 'disabled', '$hash', 'Disabled', 'SECURITY', now()),
  ('deleted', 'deleted@example.invalid', 'deleted', '$hash', 'Deleted', 'SECURITY', now()),
  ('expired', 'expired@example.invalid', 'expired', '$hash', 'Expired', 'SECURITY', now());
INSERT INTO "UserWarehouseAccess" (id, "userId", "processType", "updatedAt") VALUES
  ('uwa-wh-1', 'wh_scoped', 'GBB', now()),
  ('uwa-qc-1', 'qc_scoped', 'GSP', now());
UPDATE "User" SET "isActive"=false WHERE id='disabled';
UPDATE "User" SET "isDeleted"=true WHERE id='deleted';
UPDATE "User" SET "mustChangePassword"=true WHERE id='must_change';
UPDATE "User" SET "mustChangePassword"=true, "temporaryPasswordExpiresAt"=(now() AT TIME ZONE 'UTC') - interval '1 hour' WHERE id='expired';
"@)

    $envFile = Join-Path $tmp 'test.env'
    [IO.File]::WriteAllText(
        $envFile,
        "POSTGRES_USER=$pgUser`nPOSTGRES_PASSWORD=$pgpass`nPOSTGRES_DB=$pgDb`nGMS_APP_USER=gms_app`nGMS_APP_PASSWORD=$appPass`nGMS_BACKUP_USER=gms_backup`nGMS_BACKUP_PASSWORD=$bkpPass`nCORS_ORIGIN=http://localhost`nBACKUP_SIGNATURE_SECRET=$bkpSig`nJWT_ACCESS_SECRET=$jwt`nJWT_REFRESH_SECRET=$refresh`n",
        [Text.UTF8Encoding]::new($false)
    )

    # ==========================================================================
    # Section 3A: Pre-Mutation Read-Only Auth Readiness Positive & Negative Cases
    # ==========================================================================
    $common = @{
        AllowRecoveryAuthBootstrap = $true
        IsRollbackOrRecover        = $true
        PreviousBackendImageRef    = $backendImage
        DbContainer                = $db
        EnvFilePath                = $envFile
        SmokeOperatorPassword      = $pass
    }
    $result = Assert-GmsSmokeAuthReadiness @common -SmokeOperatorUser 'sec'
    if ($result.Mode -ne 'AuthorizedRecoveryBootstrap' -or $result.Role -ne 'SECURITY') {
        throw 'Valid SECURITY precheck did not succeed.'
    }
    Record-Case -Name 'Precheck Positive: Valid SECURITY Account' -Passed $true -Detail "Mode=$($result.Mode), Role=$($result.Role)"

    $whScopedRes = Assert-GmsSmokeAuthReadiness @common -SmokeOperatorUser 'wh_scoped'
    if ($whScopedRes.Mode -ne 'AuthorizedRecoveryBootstrap' -or $whScopedRes.Role -cne 'WAREHOUSE') {
        throw 'Valid scoped WAREHOUSE precheck did not succeed.'
    }
    Record-Case -Name 'Precheck Positive: Scoped WAREHOUSE Account' -Passed $true -Detail "Mode=$($whScopedRes.Mode), Role=$($whScopedRes.Role)"

    $qcScopedRes = Assert-GmsSmokeAuthReadiness @common -SmokeOperatorUser 'qc_scoped'
    if ($qcScopedRes.Mode -ne 'AuthorizedRecoveryBootstrap' -or $qcScopedRes.Role -cne 'QC') {
        throw 'Valid scoped QC precheck did not succeed.'
    }
    Record-Case -Name 'Precheck Positive: Scoped QC Account' -Passed $true -Detail "Mode=$($qcScopedRes.Mode), Role=$($qcScopedRes.Role)"

    $admRes = Assert-GmsSmokeAuthReadiness @common -SmokeOperatorUser 'adm' 3>$null
    if ($admRes.Mode -ne 'AuthorizedRecoveryBootstrap' -or $admRes.Role -cne 'ADMIN') {
        throw 'ADMIN precheck contract check did not match backend.'
    }
    Record-Case -Name 'Precheck Contract: ADMIN Account (Accepted With Warning)' -Passed $true -Detail "Mode=$($admRes.Mode), Role=$($admRes.Role)"

    $wrongCommon = $common.Clone(); $wrongCommon.SmokeOperatorPassword = 'wrong-password'
    Reject 'wrong password' { Assert-GmsSmokeAuthReadiness @wrongCommon -SmokeOperatorUser sec } 'Argon2|password'
    Reject 'missing account' { Assert-GmsSmokeAuthReadiness @common -SmokeOperatorUser absent } 'not found'
    Reject 'deleted account' { Assert-GmsSmokeAuthReadiness @common -SmokeOperatorUser deleted } 'not found|deleted'
    Reject 'disabled account' { Assert-GmsSmokeAuthReadiness @common -SmokeOperatorUser disabled } 'INACTIVE'
    Reject 'expired temporary password' { Assert-GmsSmokeAuthReadiness @common -SmokeOperatorUser expired } 'expired'
    Reject 'mustChangePassword=true (blocks /transactions/active)' { Assert-GmsSmokeAuthReadiness @common -SmokeOperatorUser must_change } 'PASSWORD_CHANGE_REQUIRED|mustChangePassword'
    Reject 'scopeless WAREHOUSE (fails /transactions/active)' { Assert-GmsSmokeAuthReadiness @common -SmokeOperatorUser wh_unscoped } 'UserWarehouseAccess|scope'
    Reject 'scopeless QC (fails /transactions/active)' { Assert-GmsSmokeAuthReadiness @common -SmokeOperatorUser qc_unscoped } 'UserWarehouseAccess|scope'

    [void](Sql "INSERT INTO `"ActivityLog`" (id, `"userId`", action, module, status, `"createdAt`") SELECT 'fail-' || n, 'sec', 'LOGIN_FAILED', 'AUTH', 'FAILED', (now() AT TIME ZONE 'UTC') FROM generate_series(1,5) n;")
    Reject 'locked out account' { Assert-GmsSmokeAuthReadiness @common -SmokeOperatorUser sec } 'locked out'
    [void](Sql "DELETE FROM `"ActivityLog`" WHERE `"userId`"='sec' AND action='LOGIN_FAILED';")

    Reject 'unauthorized bootstrap' { Assert-GmsSmokeAuthReadiness -IsRollbackOrRecover $true -SmokeOperatorUser sec -SmokeOperatorPassword $pass } 'not explicitly authorized'
    Reject 'malformed token' { Assert-GmsSmokeAuthReadiness -SmokeAccessToken 'not.a.jwt' } 'invalid|expired'

    # ==========================================================================
    # Section 3B: Official Recovery Auth Bootstrap Against Real 8050dc6 Backend
    # ==========================================================================
    $maint = Join-Path $tmp 'maintenance'
    New-Item -ItemType Directory -Path $maint | Out-Null
    [IO.File]::WriteAllText((Join-Path $maint 'active'), 'test')

    $spec = @{
        projectName = $project
        networks    = @{
            'db-net' = @{ name = $net; internal = $true; driver = 'bridge' }
        }
        services    = @{
            backend = @{
                containerName = "gms-real-auth-be-$tag"
                environment   = @{ PORT = '3001'; NODE_ENV = 'production' }
                user          = 'node'
                capDrop       = @('ALL')
                securityOpt   = @('no-new-privileges:true')
                labels        = @{
                    'com.gms.test'     = 'p0-39-real-auth'
                    'com.gms.test.run' = $tag
                }
            }
        }
    }
    $context = @{ Spec = $spec; WorkspaceRoot = $tmp; StateRoot = $tmp; EnvFilePath = $envFile }
    $auth = Invoke-GmsRecoverySmokeAuthBootstrap -Context $context -BackendImageRef $backendImage -SmokeOperatorUser 'sec' -SmokeOperatorPassword $pass -StartupTimeoutSeconds 90
    $script:secrets += $auth.AccessToken
    if ($auth.Role -ne 'SECURITY' -or -not (Test-GmsJwtTokenStructure -Token $auth.AccessToken).Valid) {
        throw 'Real historical backend did not issue a valid SECURITY token.'
    }
    if (-not (Test-Path (Join-Path $maint 'active'))) { throw 'Maintenance freeze was removed.' }
    $left = Run-Docker @('ps', '-a', '--filter', "label=com.gms.project=$project", '--filter', 'label=com.gms.service=recovery-auth', '-q')
    if ($left) { throw 'Isolated auth container was not cleaned up.' }
    if (@(Get-ChildItem $maint -Filter '.runtime-*.env' -Force).Count) { throw 'Transient auth environment was not cleaned up.' }
    Record-Case -Name 'Real 8050dc6 Recovery Auth Bootstrap & Cleanup' -Passed $true -Detail "Issued valid JWT (Role=$($auth.Role)); maintenance preserved; container/env cleaned"

    # ==========================================================================
    # Section 3C: Real Immutable 8050dc6 Backend HTTP Positive & Negative Matrix
    # ==========================================================================
    $beEnvMap = Build-GmsServiceEnvironmentMap -Context $context -ServiceName 'backend'
    $beEnvMap['UPLOAD_DIR'] = '/tmp'
    $beEnvFile = Join-Path $tmp 'be-http.env'
    $beLines = [System.Collections.Generic.List[string]]::new()
    foreach ($k in $beEnvMap.Keys) {
        $v = ([string]$beEnvMap[$k]) -replace "`r|`n", ''
        $beLines.Add("${k}=${v}")
    }
    [IO.File]::WriteAllLines($beEnvFile, $beLines, [Text.UTF8Encoding]::new($false))

    [void](Run-Docker @(
        'run', '-d', '--pull=never', '--restart=no',
        '--name', $beHttp,
        '--network', $net,
        '--user', 'node',
        '--cap-drop', 'ALL',
        '--security-opt', 'no-new-privileges:true',
        '--env-file', $beEnvFile,
        '--label', 'com.gms.managed=true',
        '--label', "com.gms.project=$project",
        '--label', 'com.gms.service=real-backend-http-test',
        '--label', 'com.gms.test=p0-39-real-auth',
        '--label', "com.gms.test.run=$tag",
        $backendImage
    ))

    $beReady = $false
    for ($i = 0; $i -lt 60; $i++) {
        $lp = Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('exec', $beHttp, 'node', '-e', "require('http').get('http://127.0.0.1:3001/api/health/liveness',r=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))") -TimeoutMs 5000
        if ($lp.ExitCode -eq 0) { $beReady = $true; break }
        Start-Sleep -Seconds 1
    }
    if (-not $beReady) {
        $logs = (Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('logs', '--tail', '30', $beHttp) -TimeoutMs 10000)
        throw "Real 8050dc6 HTTP test backend failed readiness: $(ConvertTo-GmsRedactedDiagnostic -Text ($logs.Stdout + "`n" + $logs.Stderr))"
    }

    function Invoke-IsolatedBackendHttp {
        param([string]$Method, [string]$Path, [string]$BodyJson = '', [string]$Bearer = '')
        $reqJs = @"
let d='';process.stdin.setEncoding('utf8');process.stdin.on('data',c=>d+=c);process.stdin.on('end',()=>{
  const inp=JSON.parse(d);const h=require('http');
  const headers={};
  if(inp.body){headers['Content-Type']='application/json';headers['Content-Length']=Buffer.byteLength(inp.body);}
  if(inp.bearer){headers['Authorization']='Bearer '+inp.bearer;}
  const q=h.request({hostname:'127.0.0.1',port:3001,path:inp.path,method:inp.method,headers},(r)=>{
    let o='';r.setEncoding('utf8');r.on('data',c=>o+=c);r.on('end',()=>{
      let bodyObj=null;try{bodyObj=JSON.parse(o);}catch{}
      process.stdout.write(JSON.stringify({status:r.statusCode,code:bodyObj&&bodyObj.code?String(bodyObj.code):'',success:Boolean(bodyObj&&bodyObj.success),role:bodyObj&&bodyObj.data&&(bodyObj.data.role||(bodyObj.data.user&&bodyObj.data.user.role))||'',hasToken:Boolean(bodyObj&&bodyObj.data&&bodyObj.data.accessToken),token:bodyObj&&bodyObj.data&&bodyObj.data.accessToken||'',dataIsArray:Boolean(bodyObj&&Array.isArray(bodyObj.data))}));
      process.exit(0);
    });
  });
  q.on('error',e=>{process.stderr.write(e.message);process.exit(2);});
  if(inp.body)q.write(inp.body);
  q.end();
});
"@
        $payload = (@{ method = $Method; path = $Path; body = $BodyJson; bearer = $Bearer } | ConvertTo-Json -Compress) + "`n"
        $res = Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('exec', '-i', $beHttp, 'node', '-e', $reqJs) -StandardInput $payload -TimeoutMs 15000 -RequireCompleteStandardInput
        if ($res.ExitCode -ne 0) {
            throw "Isolated HTTP request '$Method $Path' failed (exit=$($res.ExitCode)): $(ConvertTo-GmsRedactedDiagnostic -Text $res.Stderr)"
        }
        return ($res.Stdout.Trim() | ConvertFrom-Json)
    }

    # Positive login + /api/auth/me + /api/transactions/active
    $loginOk = Invoke-IsolatedBackendHttp -Method 'POST' -Path '/api/auth/login' -BodyJson (@{ identifier = 'sec'; password = $pass } | ConvertTo-Json -Compress)
    if ($loginOk.token) { $script:secrets += $loginOk.token }
    if ($loginOk.status -ne 200 -or -not $loginOk.success -or -not $loginOk.hasToken -or $loginOk.role -cne 'SECURITY') {
        throw "Real backend login failed for valid SECURITY account: status=$($loginOk.status)"
    }
    $meOk = Invoke-IsolatedBackendHttp -Method 'GET' -Path '/api/auth/me' -Bearer $loginOk.token
    if ($meOk.status -ne 200 -or -not $meOk.success -or $meOk.role -cne 'SECURITY') {
        throw "Real backend GET /api/auth/me failed: status=$($meOk.status), role=$($meOk.role)"
    }
    $txOk = Invoke-IsolatedBackendHttp -Method 'GET' -Path '/api/transactions/active' -Bearer $loginOk.token
    if ($txOk.status -ne 200 -or -not $txOk.success -or -not $txOk.dataIsArray) {
        throw "Real backend GET /api/transactions/active failed for SECURITY: status=$($txOk.status)"
    }
    Record-Case -Name 'Real Backend HTTP Positive (login + /auth/me + /transactions/active)' -Passed $true -Detail "login=200, me=200 (SECURITY), transactions/active=200"

    # Real backend contract verification across least-privilege roles & guard rejections
    foreach ($roleCase in @(
        @{ user = 'wh_scoped'; role = 'WAREHOUSE'; expectTxStatus = 200; label = 'Scoped WAREHOUSE' },
        @{ user = 'qc_scoped'; role = 'QC'; expectTxStatus = 200; label = 'Scoped QC' },
        @{ user = 'wh_unscoped'; role = 'WAREHOUSE'; expectTxStatus = 500; label = 'Scopeless WAREHOUSE' },
        @{ user = 'qc_unscoped'; role = 'QC'; expectTxStatus = 500; label = 'Scopeless QC' },
        @{ user = 'must_change'; role = 'SECURITY'; expectTxStatus = 403; label = 'mustChangePassword=true' }
    )) {
        $rLogin = Invoke-IsolatedBackendHttp -Method 'POST' -Path '/api/auth/login' -BodyJson (@{ identifier = $roleCase.user; password = $pass } | ConvertTo-Json -Compress)
        if ($rLogin.token) { $script:secrets += $rLogin.token }
        if ($rLogin.status -ne 200 -or -not $rLogin.hasToken) {
            throw "Expected login 200 for $($roleCase.label), got $($rLogin.status)"
        }
        $rMe = Invoke-IsolatedBackendHttp -Method 'GET' -Path '/api/auth/me' -Bearer $rLogin.token
        if ($rMe.status -ne 200 -or $rMe.role -cne $roleCase.role) {
            throw "Expected /auth/me 200 ($($roleCase.role)) for $($roleCase.label), got status=$($rMe.status) role=$($rMe.role)"
        }
        $rTx = Invoke-IsolatedBackendHttp -Method 'GET' -Path '/api/transactions/active' -Bearer $rLogin.token
        if ($rTx.status -ne $roleCase.expectTxStatus) {
            throw "Expected /transactions/active HTTP $($roleCase.expectTxStatus) for $($roleCase.label), got $($rTx.status)"
        }
        Record-Case -Name "Real Backend Role Contract: $($roleCase.label)" -Passed $true -Detail "login=200, me=200 ($($rMe.role)), transactions/active=$($rTx.status)"
    }

    # Negative HTTP login cases
    $badPwRes = Invoke-IsolatedBackendHttp -Method 'POST' -Path '/api/auth/login' -BodyJson (@{ identifier = 'sec'; password = 'wrong-password' } | ConvertTo-Json -Compress)
    if ($badPwRes.status -ne 401) { throw "Expected 401 for wrong password, got $($badPwRes.status)" }
    $failLogged = [int](Sql "SELECT count(*) FROM `"ActivityLog`" WHERE `"userId`"='sec' AND action='LOGIN_FAILED';")
    if ($failLogged -lt 1) { throw 'Real backend did not log LOGIN_FAILED to historical ActivityLog.' }
    Record-Case -Name 'Real Backend HTTP Negative: Wrong Password & ActivityLog' -Passed $true -Detail "status=401, ActivityLog LOGIN_FAILED count=$failLogged"

    $disRes = Invoke-IsolatedBackendHttp -Method 'POST' -Path '/api/auth/login' -BodyJson (@{ identifier = 'disabled'; password = $pass } | ConvertTo-Json -Compress)
    if ($disRes.status -ne 401) { throw "Expected 401 for disabled user, got $($disRes.status)" }
    Record-Case -Name 'Real Backend HTTP Negative: Disabled Account' -Passed $true -Detail "status=$($disRes.status)"

    $delRes = Invoke-IsolatedBackendHttp -Method 'POST' -Path '/api/auth/login' -BodyJson (@{ identifier = 'deleted'; password = $pass } | ConvertTo-Json -Compress)
    if ($delRes.status -ne 401) { throw "Expected 401 for deleted user, got $($delRes.status)" }
    Record-Case -Name 'Real Backend HTTP Negative: Deleted Account' -Passed $true -Detail "status=$($delRes.status)"

    $expRes = Invoke-IsolatedBackendHttp -Method 'POST' -Path '/api/auth/login' -BodyJson (@{ identifier = 'expired'; password = $pass } | ConvertTo-Json -Compress)
    if ($expRes.status -ne 401 -or $expRes.code -cne 'TEMPORARY_PASSWORD_EXPIRED') {
        throw "Expected 401 TEMPORARY_PASSWORD_EXPIRED for expired temp password, got status=$($expRes.status) code=$($expRes.code)"
    }
    Record-Case -Name 'Real Backend HTTP Negative: Expired Temporary Password' -Passed $true -Detail "status=$($expRes.status), code=$($expRes.code)"

    # Lockout via 4 more wrong-password HTTP requests (1 already logged above => 5 total)
    for ($attempt = 2; $attempt -le 5; $attempt++) {
        [void](Invoke-IsolatedBackendHttp -Method 'POST' -Path '/api/auth/login' -BodyJson (@{ identifier = 'sec'; password = 'wrong-password' } | ConvertTo-Json -Compress))
    }
    $lockRes = Invoke-IsolatedBackendHttp -Method 'POST' -Path '/api/auth/login' -BodyJson (@{ identifier = 'sec'; password = $pass } | ConvertTo-Json -Compress)
    if ($lockRes.status -ne 401 -or $lockRes.code -cne 'ACCOUNT_TEMPORARILY_LOCKED') {
        throw "Expected 401 ACCOUNT_TEMPORARILY_LOCKED after 5 failures, got status=$($lockRes.status) code=$($lockRes.code)"
    }
    Record-Case -Name 'Real Backend HTTP Negative: DB-Backed Account Lockout' -Passed $true -Detail "status=$($lockRes.status), code=$($lockRes.code)"

    $badJwtRes = Invoke-IsolatedBackendHttp -Method 'GET' -Path '/api/auth/me' -Bearer 'not.a.jwt'
    if ($badJwtRes.status -ne 401) { throw "Expected 401 for malformed JWT, got $($badJwtRes.status)" }
    Record-Case -Name 'Real Backend HTTP Negative: Malformed JWT on /auth/me' -Passed $true -Detail "status=$($badJwtRes.status)"

    # Clean up the temporary HTTP backend container before destructive DB schema negative tests
    [void](Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('rm', '-f', $beHttp) -TimeoutMs 15000)

    # ==========================================================================
    # Section 3D: Destructive Schema & DB Unavailability Negative Prechecks
    # ==========================================================================
    [void](Sql "DELETE FROM `"ActivityLog`" WHERE `"userId`"='sec' AND action='LOGIN_FAILED';")
    foreach ($invalidHash in @('', 'not-an-argon2-hash')) {
        [void](Sql "UPDATE `"User`" SET password='$invalidHash' WHERE id='sec';")
        Reject "unusable stored hash ('$invalidHash')" { Assert-GmsSmokeAuthReadiness @common -SmokeOperatorUser sec } 'usable password hash|verifier exited'
    }
    [void](Sql 'ALTER TABLE "User" DROP COLUMN password;')
    Reject 'missing physical User.password column' { Assert-GmsSmokeAuthReadiness @common -SmokeOperatorUser sec } 'Failed read-only pre-check'
    [void](Run-Docker @('stop', $db))
    Reject 'unavailable target database' { Assert-GmsSmokeAuthReadiness @common -SmokeOperatorUser sec } 'Failed read-only pre-check'

    # Write sanitized local evidence artifact (explicitly non-release proof)
    $evDir = Split-Path -Parent $EvidencePath
    if (-not (Test-Path -LiteralPath $evDir -PathType Container)) {
        New-Item -ItemType Directory -Path $evDir -Force | Out-Null
    }
    $evObj = [ordered]@{
        reportTitle   = 'P0-39 Real Historical 8050dc6 Backend & PostgreSQL 15 Authentication Integration Evidence'
        evidenceScope = 'LOCAL_DEVELOPMENT_ISOLATED_TEST_NOT_ATTESTED_RELEASE_PROOF'
        timestampUtc  = (Get-Date).ToUniversalTime().ToString('o')
        revision      = $revision
        runTag        = $tag
        host          = $hostTelemetry
        schemaVerified = $schemaChecks
        summary       = [ordered]@{
            total  = $script:cases.Count
            passed = @($script:cases | Where-Object { $_.status -eq 'PASSED' }).Count
            failed = @($script:cases | Where-Object { $_.status -eq 'FAILED' }).Count
        }
        cases         = $script:cases
    }
    [IO.File]::WriteAllText($EvidencePath, ($evObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    Write-Host "Sanitized evidence written to: $EvidencePath" -ForegroundColor Cyan
} finally {
    # Ownership-verified cleanup of ONLY disposable resources created by this test run
    $ownedContainers = (Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('ps', '-a', '--filter', "label=com.gms.test.run=$tag", '--format', '{{.Names}}') -TimeoutMs 15000).Stdout -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    foreach ($cname in $ownedContainers) {
        $lbl = (Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('inspect', '--format', '{{index .Config.Labels "com.gms.test.run"}}|{{index .Config.Labels "com.gms.project"}}', $cname.Trim()) -TimeoutMs 10000).Stdout.Trim()
        if ($lbl -ceq "$tag|$project") {
            [void](Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('rm', '-f', $cname.Trim()) -TimeoutMs 15000)
        }
    }
    $ownedVolumes = (Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('volume', 'ls', '--filter', "label=com.gms.test.run=$tag", '--format', '{{.Name}}') -TimeoutMs 15000).Stdout -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    foreach ($vname in $ownedVolumes) {
        $vlbl = (Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('volume', 'inspect', '--format', '{{index .Labels "com.gms.test.run"}}|{{index .Labels "com.gms.project"}}', $vname.Trim()) -TimeoutMs 10000).Stdout.Trim()
        if ($vlbl -ceq "$tag|$project") {
            [void](Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('volume', 'rm', $vname.Trim()) -TimeoutMs 15000)
        }
    }
    $ownedNets = (Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('network', 'ls', '--filter', "label=com.gms.test.run=$tag", '--format', '{{.Name}}') -TimeoutMs 15000).Stdout -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    foreach ($nname in $ownedNets) {
        $nlbl = (Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('network', 'inspect', '--format', '{{index .Labels "com.gms.test.run"}}|{{index .Labels "com.gms.project"}}', $nname.Trim()) -TimeoutMs 10000).Stdout.Trim()
        if ($nlbl -ceq "$tag|$project") {
            [void](Invoke-GmsNativeProcess -FilePath docker -ArgumentList @('network', 'rm', $nname.Trim()) -TimeoutMs 15000)
        }
    }
    if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

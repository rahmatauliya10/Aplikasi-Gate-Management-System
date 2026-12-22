#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $RepoRoot 'scripts\runtime\Gms.Runtime.Common.psm1') -Force

$Pg15Image = 'postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d'
$RunId = [System.Guid]::NewGuid().ToString('N').Substring(0, 8)
$Container = "gms-parity-pg-$RunId"
$Volume = "gms-parity-vol-$RunId"
$Network = "gms-parity-net-$RunId"
$OwnerLabel = "gms.test.run=$RunId"
$PgUser = 'gms_parity'
$PgPass = "ParityPass_$RunId"
$WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) "gms-parity-$RunId"
$EvidencePath = Join-Path $RepoRoot 'artifacts\local-qualification\schema-parity-regression-evidence.json'

$Results = [System.Collections.Generic.List[object]]::new()
function Add-TestResult {
    param([string]$Name, [bool]$Passed, [string]$Detail)
    $Results.Add([PSCustomObject]@{ name = $Name; passed = $Passed; detail = $Detail })
    $tag = if ($Passed) { 'PASS' } else { 'FAIL' }
    Write-Host "  [$tag] $Name - $Detail"
    if (-not $Passed) { throw "Schema parity regression failed: $Name ($Detail)" }
}

function Invoke-PsqlFile {
    param([string]$DbName, [string]$SqlText)
    $tmpSql = Join-Path $WorkDir ("q_" + [System.Guid]::NewGuid().ToString('N').Substring(0, 8) + '.sql')
    [System.IO.File]::WriteAllText($tmpSql, $SqlText, [System.Text.UTF8Encoding]::new($false))
    $res = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('cp', $tmpSql, "${Container}:/tmp/exec.sql") -TimeoutMs 15000
    if ($res.ExitCode -ne 0) { throw "docker cp failed: $($res.Stderr)" }
    $run = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'exec', '-e', "PGPASSWORD=$PgPass", $Container,
        'psql', '-h', '127.0.0.1', '-U', $PgUser, '-d', $DbName, '-v', 'ON_ERROR_STOP=1', '-t', '-A', '-f', '/tmp/exec.sql'
    ) -TimeoutMs 30000
    if ($run.ExitCode -ne 0) { throw "psql failed on $DbName`: $($run.Stderr)`n$($run.Stdout)" }
    return $run.Stdout.Trim()
}

function Invoke-VerifyScript {
    param([string]$DbName, [string]$UploadDir, [string]$OutJson)
    $prevDb = $env:DATABASE_URL
    $prevPass = $env:PGPASSWORD
    $prevCtr = $env:PG_DOCKER_CONTAINER
    $prevUp = $env:UPLOAD_DIR
    $prevOut = $env:EVIDENCE_OUT
    try {
        $env:DATABASE_URL = "postgresql://${PgUser}:${PgPass}@127.0.0.1:5432/${DbName}?schema=public"
        $env:PGPASSWORD = $PgPass
        $env:PG_DOCKER_CONTAINER = $Container
        $env:UPLOAD_DIR = $UploadDir
        $env:EVIDENCE_OUT = $OutJson
        $res = Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @((Join-Path $RepoRoot 'scripts\verify-restore-data-integrity.js')) -TimeoutMs 120000
        return $res
    } finally {
        $env:DATABASE_URL = $prevDb
        $env:PGPASSWORD = $prevPass
        $env:PG_DOCKER_CONTAINER = $prevCtr
        $env:UPLOAD_DIR = $prevUp
        $env:EVIDENCE_OUT = $prevOut
    }
}

try {
    New-Item -Path $WorkDir -ItemType Directory -Force | Out-Null
    if (-not ($env:COMPUTERNAME -eq 'PLANT03')) { throw "Unexpected host $($env:COMPUTERNAME)" }
    $inspect = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('image', 'inspect', '--format', '{{.RepoDigests}}', $Pg15Image) -TimeoutMs 15000
    if ($inspect.ExitCode -ne 0) { throw "Approved PG15 digest missing locally." }

    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'create', '--internal', '--label', $OwnerLabel, $Network) -TimeoutMs 15000)
    [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'create', '--label', $OwnerLabel, $Volume) -TimeoutMs 15000)

    $runPg = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @(
        'run', '-d', '--pull=never', '--restart=no',
        '--name', $Container, '--network', $Network,
        '--label', $OwnerLabel,
        '-v', "${Volume}:/var/lib/postgresql/data",
        '-e', "POSTGRES_USER=$PgUser",
        '-e', "POSTGRES_PASSWORD=$PgPass",
        '-e', 'POSTGRES_DB=postgres',
        $Pg15Image
    ) -TimeoutMs 30000
    if ($runPg.ExitCode -ne 0) { throw "Failed to start PG15 container: $($runPg.Stderr)" }

    $ready = 0
    for ($i = 0; $i -lt 45; $i++) {
        $r = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', "PGPASSWORD=$PgPass", $Container, 'psql', '-h', '127.0.0.1', '-U', $PgUser, '-d', 'postgres', '-t', '-A', '-c', 'SELECT 1;') -TimeoutMs 5000
        if ($r.ExitCode -eq 0 -and $r.Stdout.Trim() -eq '1') {
            $ready++
            if ($ready -ge 2) { break }
        } else {
            $ready = 0
        }
        Start-Sleep -Seconds 1
    }
    if ($ready -lt 2) { throw "PG15 container failed readiness check." }

    [void](Invoke-PsqlFile -DbName 'postgres' -SqlText "CREATE DATABASE gms_hist; CREATE DATABASE gms_head;")

    # Apply 20 historical 8050dc6 migrations to gms_hist in exact chronological order
    $histDirs = @(git ls-tree --name-only 8050dc63c1ac0396f872a5ed9632d64198ecb0cc:backend/prisma/migrations | Where-Object { $_ -ne 'migration_lock.toml' } | Sort-Object)
    if ($histDirs.Count -ne 20) { throw "Expected 20 historical migrations, found $($histDirs.Count)" }
    $histBundle = ($histDirs | ForEach-Object { (git show "8050dc63c1ac0396f872a5ed9632d64198ecb0cc:backend/prisma/migrations/${_}/migration.sql") -join "`n" }) -join "`n"
    [void](Invoke-PsqlFile -DbName 'gms_hist' -SqlText $histBundle)

    # Apply all current HEAD migrations to gms_head in exact chronological order
    $headDirs = @(Get-ChildItem -Path (Join-Path $RepoRoot 'backend\prisma\migrations') -Directory | Sort-Object Name)
    $headBundle = ($headDirs | ForEach-Object {
        $p = Join-Path $_.FullName 'migration.sql'
        if (Test-Path $p) { [System.IO.File]::ReadAllText($p) }
    }) -join "`n"
    [void](Invoke-PsqlFile -DbName 'gms_head' -SqlText $headBundle)

    # Seed identical valid dataset in both gms_hist and gms_head
    $uploadRoot = Join-Path $WorkDir 'uploads'
    $attSubDir = Join-Path $uploadRoot 'tx-1'
    New-Item -Path $attSubDir -ItemType Directory -Force | Out-Null
    $attFile = Join-Path $attSubDir 'sample.bin'
    $attBytes = [System.Text.Encoding]::UTF8.GetBytes("Synthetic weighbridge ticket payload $RunId")
    [System.IO.File]::WriteAllBytes($attFile, $attBytes)
    $attSize = $attBytes.Length
    $attSha = (Get-FileHash -Path $attFile -Algorithm SHA256).Hash.ToLower()

    $argonHash = '$argon2id$v=19$m=65536,t=3,p=1$c29tZXNhbHQxMjM0NTY$AAAAAAAAAAAAAAAAAAAAAAAAAAA'
    $seedSql = @"
INSERT INTO "User" ("id", "email", "username", "password", "name", "role", "isActive", "isDeleted", "createdAt", "updatedAt")
VALUES ('u-sec-1', 'sec_parity@example.invalid', 'sec_parity', '$argonHash', 'Parity Sec', 'SECURITY'::"Role", true, false, NOW(), NOW());

INSERT INTO "Transaction" (
  "id", "transactionNumber", "plateNumber", "driverName", "driverPhone",
  "vendorName", "vehicleType", "processType", "cargoType", "cargoProcessType",
  "status", "grossWeight", "tareWeight", "netWeight", "createdById", "createdAt", "updatedAt"
)
VALUES (
  'tx-1', 'TRX-PARITY-001', 'B 1234 XY', 'Driver Test', '081200000001',
  'Vendor Test', 'TRUCK', 'GBB'::"ProcessType", 'GRAIN', 'INBOUND'::"CargoProcessType",
  'COMPLETED'::"TransactionStatus", 25000, 10000, 15000, 'u-sec-1', NOW(), NOW()
);

INSERT INTO "WeighbridgeRecord" ("id", "transactionId", "type", "weight", "isCurrent", "revision", "createdAt", "updatedAt")
VALUES
  ('wb-in-1', 'tx-1', 'IN'::"WeighbridgeType", 25000, true, 1, NOW(), NOW()),
  ('wb-out-1', 'tx-1', 'OUT'::"WeighbridgeType", 10000, true, 1, NOW(), NOW());

INSERT INTO "Attachment" ("id", "attachmentLineageId", "transactionId", "module", "attachmentType", "originalName", "fileName", "filePath", "mimeType", "size", "sha256", "isCurrent", "revision", "createdAt")
VALUES ('att-1', 'lin-1', 'tx-1', 'WEIGHBRIDGE', 'PHOTO'::"AttachmentType", 'sample.bin', 'sample.bin', 'tx-1/sample.bin', 'application/octet-stream', $attSize, '$attSha', true, 1, NOW());
"@
    [void](Invoke-PsqlFile -DbName 'gms_hist' -SqlText $seedSql)
    [void](Invoke-PsqlFile -DbName 'gms_head' -SqlText $seedSql)

    $histOut = Join-Path $WorkDir 'hist.json'
    $rHist = Invoke-VerifyScript -DbName 'gms_hist' -UploadDir $uploadRoot -OutJson $histOut
    Add-TestResult -Name 'Historical 8050dc6 schema (20 migrations) valid data + IN/OUT WeighbridgeRecord + Attachment size/sha256' -Passed ($rHist.ExitCode -eq 0) -Detail "exit=$($rHist.ExitCode)"

    $headOut = Join-Path $WorkDir 'head.json'
    $rHead = Invoke-VerifyScript -DbName 'gms_head' -UploadDir $uploadRoot -OutJson $headOut
    Add-TestResult -Name 'Current HEAD schema (30 migrations) valid data + optional tables + Attachment size/sha256' -Passed ($rHead.ExitCode -eq 0) -Detail "exit=$($rHead.ExitCode)"

    # Negative 1: Corrupt Transaction weight math
    [void](Invoke-PsqlFile -DbName 'gms_hist' -SqlText 'UPDATE "Transaction" SET "netWeight" = 99999 WHERE id = ''tx-1'';')
    $neg1 = Invoke-VerifyScript -DbName 'gms_hist' -UploadDir $uploadRoot -OutJson (Join-Path $WorkDir 'neg1.json')
    Add-TestResult -Name 'Detects corrupt Transaction netWeight math' -Passed ($neg1.ExitCode -ne 0 -and $neg1.Stdout -match 'Transaction weight math consistent') -Detail "exit=$($neg1.ExitCode)"
    [void](Invoke-PsqlFile -DbName 'gms_hist' -SqlText 'UPDATE "Transaction" SET "netWeight" = 15000 WHERE id = ''tx-1'';')

    # Negative 2: Duplicate WeighbridgeRecord (transactionId, type, isCurrent=true) when unique index is absent/bypassed
    [void](Invoke-PsqlFile -DbName 'gms_hist' -SqlText 'DROP INDEX IF EXISTS "uq_weighbridge_record_current"; INSERT INTO "WeighbridgeRecord" ("id", "transactionId", "type", "weight", "isCurrent", "revision", "createdAt", "updatedAt") VALUES (''wb-in-dup'', ''tx-1'', ''IN''::"WeighbridgeType", 25000, true, 2, NOW(), NOW());')
    $neg2 = Invoke-VerifyScript -DbName 'gms_hist' -UploadDir $uploadRoot -OutJson (Join-Path $WorkDir 'neg2.json')
    Add-TestResult -Name 'Detects duplicate WeighbridgeRecord (transactionId, type) isCurrent=true' -Passed ($neg2.ExitCode -ne 0 -and $neg2.Stdout -match 'Zero duplicate \(transactionId, type\) isCurrent=true') -Detail "exit=$($neg2.ExitCode)"
    [void](Invoke-PsqlFile -DbName 'gms_hist' -SqlText 'DELETE FROM "WeighbridgeRecord" WHERE id = ''wb-in-dup''; CREATE UNIQUE INDEX "uq_weighbridge_record_current" ON "WeighbridgeRecord"("transactionId", "type") WHERE "isCurrent" = true;')

    # Negative 3: Attachment byte size mismatch
    [void](Invoke-PsqlFile -DbName 'gms_hist' -SqlText 'UPDATE "Attachment" SET "size" = 9999 WHERE id = ''att-1'';')
    $neg3 = Invoke-VerifyScript -DbName 'gms_hist' -UploadDir $uploadRoot -OutJson (Join-Path $WorkDir 'neg3.json')
    Add-TestResult -Name 'Detects Attachment byte size mismatch' -Passed ($neg3.ExitCode -ne 0 -and $neg3.Stdout -match 'Physical upload files match DB size and SHA-256') -Detail "exit=$($neg3.ExitCode)"
    [void](Invoke-PsqlFile -DbName 'gms_hist' -SqlText "UPDATE ""Attachment"" SET ""size"" = $attSize WHERE id = 'att-1';")

    # Negative 4: Missing upload directory when Attachment rows > 0
    $neg4 = Invoke-VerifyScript -DbName 'gms_hist' -UploadDir (Join-Path $WorkDir 'missing-uploads') -OutJson (Join-Path $WorkDir 'neg4.json')
    Add-TestResult -Name 'Fails closed when DB has Attachment rows but UPLOAD_DIR missing' -Passed ($neg4.ExitCode -ne 0) -Detail "exit=$($neg4.ExitCode)"

    [pscustomobject]@{
        timestamp = (Get-Date).ToString('o')
        runId = $RunId
        pgImage = $Pg15Image
        total = $Results.Count
        passed = @($Results | Where-Object { $_.passed }).Count
        results = $Results
    } | ConvertTo-Json -Depth 6 | Set-Content -Path $EvidencePath -Encoding UTF8

    Write-Host "`nALL $($Results.Count) schema parity regression checks PASSED!"
    exit 0
} finally {
    if ($Container) { [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', '-v', $Container) -TimeoutMs 15000) }
    if ($Volume) { [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'rm', '-f', $Volume) -TimeoutMs 15000) }
    if ($Network) { [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'rm', $Network) -TimeoutMs 15000) }
    if (Test-Path -LiteralPath $WorkDir) { Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue }
}

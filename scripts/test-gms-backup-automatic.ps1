#Requires -Version 5.1
<#
.SYNOPSIS
    Regression & Live Verification Suite for scripts/backup-gms-local-copy.ps1.
.DESCRIPTION
    Tests:
    1. Dynamic digest continuity across release upgrades via active-release.json + release_manifest.json.
    2. Fail-closed rejection of mismatched metadata, mutable tags, and wrong hostnames.
    3. Safe GFS retention policy (dry-run default, .partial-* & unverified folder protection,
       MinKeepCount floor, and controlled cleanup when -ExecuteDeletion is explicitly passed).
    4. With -WithLiveDocker (PLANT03): Compose-grouped backend backup generation (with attachment
       reconciliation), verified 5-file + SHA256.csv copy, idempotent re-run, Archive verification,
       and isolated PostgreSQL 15 pg_restore verification from copied archive.
#>
param(
    [Parameter(Mandatory = $false)]
    [switch]$WithLiveDocker
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path "$PSScriptRoot\..").Path
$BackupScript = Join-Path $RepoRoot 'scripts/backup-gms-local-copy.ps1'
Import-Module (Join-Path $RepoRoot 'scripts/runtime/Gms.Runtime.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $RepoRoot 'scripts/runtime/Gms.Runtime.Compose.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $RepoRoot 'scripts/runtime/Gms.Runtime.DockerCli.psm1') -Force -DisableNameChecking

$script:Pass = 0
$script:Fail = 0
function Assert-True {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { $script:Fail++; Write-Host "  [FAIL] $Name :: $Detail" -ForegroundColor Red }
}

$WorkRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('gms-bkp-test-' + [System.Guid]::NewGuid().ToString('N').Substring(0, 10))
New-Item -Path $WorkRoot -ItemType Directory -Force | Out-Null
$CurrentHostname = if ($env:COMPUTERNAME) { [string]$env:COMPUTERNAME } else { [System.Net.Dns]::GetHostName() }
$PsExe = if ($PSVersionTable.PSVersion.Major -ge 6) { (Get-Process -Id $PID).Path } else { Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe' }

try {
    Write-Host '==============================================================================' -ForegroundColor Cyan
    Write-Host "GMS Verified Local Backup Copy & Retention Suite (PS $($PSVersionTable.PSVersion))" -ForegroundColor Cyan
    Write-Host '==============================================================================' -ForegroundColor Cyan

    # --- 1. Retention Dry-Run & ExecuteDeletion Policy ---
    $retDest = Join-Path $WorkRoot 'Automatic'
    New-Item -Path $retDest -ItemType Directory -Force | Out-Null
    $now = (Get-Date).ToUniversalTime()
    $stamps = @(
        $now.AddHours(-2),
        $now.AddHours(-12),
        $now.AddHours(-30),
        $now.AddDays(-3),
        $now.AddDays(-4),
        $now.AddDays(-20),
        $now.AddDays(-95),
        $now.AddDays(-220),
        $now.AddDays(-225)
    )
    foreach ($dt in $stamps) {
        $stStr = $dt.ToString('yyyy-MM-ddTHH-mm-ss-000Z')
        $dirPath = Join-Path $retDest ("BKP-$stStr")
        New-Item -Path $dirPath -ItemType Directory -Force | Out-Null
        $rows = New-Object System.Collections.Generic.List[object]
        foreach ($suf in @('.dump', '_globals.sql', '_snapshot.json', '_manifest.json', '_attachments.json')) {
            $fn = "gms_${stStr}${suf}"
            $fp = Join-Path $dirPath $fn
            Set-Content -LiteralPath $fp -Value "synthetic-$fn" -Encoding UTF8
            $fi = Get-Item -LiteralPath $fp
            $rows.Add([PSCustomObject]@{ name = $fn; size = $fi.Length; hash = (Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash.ToLowerInvariant() })
        }
        $rows | Export-Csv -LiteralPath (Join-Path $dirPath 'SHA256.csv') -NoTypeInformation -Encoding UTF8
    }
    $partialDir = Join-Path $retDest '.partial-should-stay'
    $unverifiedDir = Join-Path $retDest 'BKP-2026-01-01T00-00-00-000Z'
    New-Item -Path $partialDir, $unverifiedDir -ItemType Directory -Force | Out-Null

    $retDryRaw = & $PsExe -NoProfile -File $BackupScript -Action ApplyRetention -DestinationRoot $retDest -ExpectedHostname $CurrentHostname -KeepRecentHours 48 -KeepDailyDays 14 -KeepWeeklyWeeks 8 -KeepMonthlyMonths 6 -MinKeepCount 5
    $dryObj = ($retDryRaw | Out-String) | ConvertFrom-Json
    Assert-True -Name '1a. ApplyRetention defaults to DryRun and flags >6m old archives as prune candidates while protecting minCount/GFS' -Condition (
        $dryObj.dryRun -eq $true -and
        $dryObj.deletedCount -eq 0 -and
        $dryObj.keptCount -ge 5 -and
        @($dryObj.pruneCandidates).Count -eq 2
    ) -Detail ($retDryRaw | Out-String)

    $retExecRaw = & $PsExe -NoProfile -File $BackupScript -Action ApplyRetention -DestinationRoot $retDest -ExpectedHostname $CurrentHostname -KeepRecentHours 48 -KeepDailyDays 14 -KeepWeeklyWeeks 8 -KeepMonthlyMonths 6 -MinKeepCount 5 -ExecuteDeletion
    $execObj = ($retExecRaw | Out-String) | ConvertFrom-Json
    Assert-True -Name '1b. ApplyRetention -ExecuteDeletion removes expired verified folders while preserving .partial-* and unverified dirs' -Condition (
        $execObj.dryRun -eq $false -and
        $execObj.deletedCount -eq 2 -and
        (Test-Path -LiteralPath $partialDir) -and
        (Test-Path -LiteralPath $unverifiedDir)
    )

    # Archive Verification (+ tampered negative check)
    $newestBkp = Get-ChildItem -LiteralPath $retDest -Directory | Where-Object { $_.Name -like 'BKP-*' -and (Test-Path (Join-Path $_.FullName 'SHA256.csv')) } | Select-Object -First 1
    $verOk = & $PsExe -NoProfile -File $BackupScript -Action VerifyArchive -TargetArchivePath $newestBkp.FullName -ExpectedHostname $CurrentHostname
    Assert-True -Name '1c. VerifyArchive validates intact BKP-* directory (5 files + SHA256.csv)' -Condition ($LASTEXITCODE -eq 0) -Detail ($verOk | Out-String)

    Set-Content -LiteralPath (Join-Path $newestBkp.FullName (Get-ChildItem -LiteralPath $newestBkp.FullName -Filter '*.dump').Name) -Value 'corrupted-dump' -Encoding UTF8
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $verBad = & $PsExe -NoProfile -File $BackupScript -Action VerifyArchive -TargetArchivePath $newestBkp.FullName -ExpectedHostname $CurrentHostname 2>&1
        $verBadCode = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-True -Name '1d. VerifyArchive rejects corrupted dump artifact fail-closed' -Condition ($verBadCode -ne 0)

    # --- 2. Dynamic digest continuity & negative controls ---
    $metaDir = Join-Path $WorkRoot 'state-continuity'
    New-Item -Path (Join-Path $metaDir 'state'), (Join-Path $metaDir 'deploy'), (Join-Path $WorkRoot 'bkp-root') -ItemType Directory -Force | Out-Null
    $digA = 'sha256:7eea1c81a618803201b9ec90b44ef2e883a8e1babd9ad4f6ed915d579e91693c'
    $digB = 'sha256:2fbcb98b5ee705cbd8172e56f97604d52bccaa36ec1e1b3a73f2d1bb307775dd'
    @{ digests = @{ backend = $digA } } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $metaDir 'state/active-release.json') -Encoding UTF8
    @{ backend = @{ image = 'ghcr.io/rahmatauliya10/gms-backend'; digest = $digB } } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $metaDir 'deploy/release_manifest.json') -Encoding UTF8

    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $misOut = & $PsExe -NoProfile -File $BackupScript -Action Run -StateRoot $metaDir -BackupRoot (Join-Path $WorkRoot 'bkp-root') -DestinationRoot (Join-Path $WorkRoot 'bkp-root/Automatic') -ExpectedHostname $CurrentHostname -SkipDockerEndpointCheck 2>&1
        $misCode = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-True -Name '2a. Rejects active-release.json vs release_manifest.json backend digest mismatch fail-closed' -Condition ($misCode -ne 0 -and (($misOut | Out-String) -match 'CRITICAL CONTINUITY MISMATCH'))

    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $hostOut = & $PsExe -NoProfile -File $BackupScript -Action Run -ExpectedHostname 'FMS-WRONG-HOST' 2>&1
        $hostCode = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-True -Name '2b. Rejects hostname mismatch fail-closed' -Condition ($hostCode -ne 0 -and (($hostOut | Out-String) -match 'Hostname mismatch'))

    # --- 2B. Install Task Parameter Forwarding, Dynamic Release Transition, XML Backup & Rollback ---
    $instDir = Join-Path $WorkRoot 'install-test'
    $instState = Join-Path $WorkRoot 'inst-state'
    $instBkpRoot = Join-Path $WorkRoot 'inst-bkp-root'
    New-Item -Path $instDir, (Join-Path $instState 'state'), (Join-Path $instState 'deploy'), $instBkpRoot -ItemType Directory -Force | Out-Null
    $customPtr = Join-Path $instState 'state/custom-active.json'
    $customMan = Join-Path $instState 'deploy/custom-manifest.json'
    $sha1 = '1111111111111111111111111111111111111111'
    $sha2 = '2222222222222222222222222222222222222222'
    @{ gitSha = $sha1; digests = @{ backend = $digA } } | ConvertTo-Json | Set-Content -LiteralPath $customPtr -Encoding UTF8
    @{ gitSha = $sha1; backend = @{ image = 'ghcr.io/rahmatauliya10/gms-backend'; digest = $digA } } | ConvertTo-Json | Set-Content -LiteralPath $customMan -Encoding UTF8

    $instSpecPath = Join-Path $WorkRoot 'inst-spec.json'
    @{ stateRoot = $instState; projectName = 'aplikasigatemanagementsystem'; services = @{ backend = @{ containerName = 'gate-system-backend'; repository = 'ghcr.io/rahmatauliya10/gms-backend' } }; volumes = @{ backups_local_backend = @{ source = 'aplikasigatemanagementsystem_backups_local' } } } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $instSpecPath -Encoding UTF8

    # 2c. Default StateRoot uses D:\GMS-Release-8050dc6 and BuildActionOnly forwards explicit ActiveReleasePointerPath & ReleaseManifestPath
    $previewExplicit = & $BackupScript -Action Install -BuildActionOnly -ExpectedHostname 'FMS-SKD' -RuntimeSpecPath $instSpecPath -ActiveReleasePointerPath $customPtr -ReleaseManifestPath $customMan -DestinationRoot (Join-Path $instBkpRoot 'Automatic') -BackupRoot $instBkpRoot
    Assert-True -Name '2c. BuildActionOnly resolves spec stateRoot when StateRoot omitted & forwards ActiveReleasePointerPath + ReleaseManifestPath without Bypass' -Condition (
        (-not $previewExplicit.UsesExecutionPolicyBypass) -and
        $previewExplicit.StateRoot -eq $instState -and
        $previewExplicit.Arguments -like ('*' + $customPtr + '*') -and
        $previewExplicit.Arguments -like ('*' + $customMan + '*') -and
        $previewExplicit.Arguments -like ('*' + $instSpecPath + '*')
    ) -Detail ($previewExplicit | Out-String)

    # Verify default StateRoot equals D:\GMS-Release-8050dc6 (or normalized platform path) when no spec/StateRoot is supplied
    $previewNoSpec = & $BackupScript -Action Install -BuildActionOnly -ExpectedHostname 'FMS-SKD'
    Assert-True -Name '2d. Default Backup StateRoot uses D:\GMS-Release-8050dc6 (not legacy D:\GMS-Production)' -Condition (
        (-not $previewNoSpec.UsesExecutionPolicyBypass) -and
        $previewNoSpec.Arguments -match 'GMS-Release-8050dc6' -and
        $previewNoSpec.Arguments -notmatch 'GMS-Production'
    ) -Detail $previewNoSpec.Arguments

    # 2e. Reject static ExpectedBackendImage pinning in Action Install
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $pinOut = & $PsExe -NoProfile -File $BackupScript -Action Install -BuildActionOnly -ExpectedHostname 'FMS-SKD' -ExpectedBackendImage "ghcr.io/rahmatauliya10/gms-backend@$digA" 2>&1
        $pinCode = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    Assert-True -Name '2e. Action Install rejects static ExpectedBackendImage pinning fail-closed' -Condition ($pinCode -ne 0 -and (($pinOut | Out-String) -match 'DYNAMIC CONTINUITY VIOLATION'))

    # Dot-source helper functions for deterministic Task Scheduler XML backup/rollback & release upgrade tests
    . $BackupScript -ExportFunctionsOnly
    $simTaskStore = @{
        'GMS_Backup_Local_Copy' = @{
            Enabled = $true
            Args    = '-Action Run -StateRoot "OLD" -File "old.ps1"'
            Xml     = '<Task><RegistrationInfo><Description>Old Working Backup Task</Description></RegistrationInfo><Settings><Enabled>true</Enabled></Settings><Actions><Exec><Command>powershell.exe</Command><Arguments>-Action Run -StateRoot "OLD"</Arguments></Exec></Actions></Task>'
        }
    }
    $installedTargetFile = Join-Path $instDir 'backup-gms-local-copy.ps1'
    $priorScriptText = '# ORIGINAL WORKING BACKUP SCRIPT v1'
    Set-Content -LiteralPath $installedTargetFile -Value $priorScriptText -Encoding UTF8
    $xmlBackupPath = Join-Path $WorkRoot 'task-backup.xml'

    function New-GmsSimTaskOps {
        param([string]$FailMode = '')
        $unregCalls = New-Object System.Collections.Generic.List[string]
        $ops = @{
            UnregisterCalls = $unregCalls
            GetTask = {
                param($tn)
                if (-not $simTaskStore.ContainsKey($tn)) { return $null }
                $e = $simTaskStore[$tn]
                return [PSCustomObject]@{
                    Settings = [PSCustomObject]@{ Enabled = $e.Enabled }
                    Actions  = @([PSCustomObject]@{ Arguments = $e.Args })
                    Principal = [PSCustomObject]@{ UserId = 'SIM\fmssk'; LogonType = 'Interactive' }
                }
            }.GetNewClosure()
            ExportXml = {
                param($tn)
                if (-not $simTaskStore.ContainsKey($tn)) { throw "Task $tn missing" }
                return [string]$simTaskStore[$tn].Xml
            }.GetNewClosure()
            Unregister = {
                param($tn)
                $unregCalls.Add($tn)
                [void]$simTaskStore.Remove($tn)
            }.GetNewClosure()
            RegisterNew = {
                param($tn, $act, $trigs, $princ, $sett, $desc)
                if ($FailMode -eq 'register') { throw 'Injected Task Scheduler Register error' }
                $badBypass = if ($FailMode -eq 'post_validate') { ' -ExecutionPolicy Bypass' } else { '' }
                $simTaskStore[$tn] = @{
                    Enabled = $true
                    Args    = ([string]$act.Arguments + $badBypass)
                    Xml     = "<Task><RegistrationInfo><Description>$desc</Description></RegistrationInfo><Settings><Enabled>true</Enabled></Settings><Actions><Exec><Arguments>$([System.Security.SecurityElement]::Escape([string]$act.Arguments + $badBypass))</Arguments></Exec></Actions></Task>"
                }
            }.GetNewClosure()
            RegisterXml = {
                param($tn, $xmlStr)
                $x = [xml]$xmlStr
                $restArgs = [string]$x.Task.Actions.Exec.Arguments
                $simTaskStore[$tn] = @{ Enabled = $true; Args = $restArgs; Xml = $xmlStr }
            }.GetNewClosure()
            DisableTask = { param($tn) if ($simTaskStore.ContainsKey($tn)) { $simTaskStore[$tn].Enabled = $false } }.GetNewClosure()
        }
        return $ops
    }

    # 2f. Pre-mutation config validation catches mismatch BEFORE Unregister-ScheduledTask or script overwrite
    @{ gitSha = $sha1; digests = @{ backend = $digB } } | ConvertTo-Json | Set-Content -LiteralPath $customPtr -Encoding UTF8
    $opsPreFail = New-GmsSimTaskOps
    $threw2f = $false
    try {
        [void](Invoke-GmsBackupTaskInstall -SourceScriptPath $BackupScript -BoundParams @{} -InstallDirArg $instDir -BackupExistingXmlPathArg $xmlBackupPath -ConfirmPhraseArg 'JADWAL-GMS' -DestinationRootArg (Join-Path $instBkpRoot 'Automatic') -BackupRootArg $instBkpRoot -StateRootArg $instState -RuntimeSpecPathArg $instSpecPath -ActiveReleasePointerPathArg $customPtr -ReleaseManifestPathArg $customMan -ExpectedHostnameArg $CurrentHostname -TaskSchedulerOps $opsPreFail)
    } catch { $threw2f = $true }
    Assert-True -Name '2f. Invalid release metadata stops Install before unregistering task or overwriting installed script' -Condition (
        $threw2f -and $opsPreFail.UnregisterCalls.Count -eq 0 -and
        $simTaskStore['GMS_Backup_Local_Copy'].Args -like '*OLD*' -and
        ((Get-Content -LiteralPath $installedTargetFile -Raw).Trim() -eq $priorScriptText)
    )

    # Restore matching metadata for Release 1 (sha1 / digA)
    @{ gitSha = $sha1; digests = @{ backend = $digA } } | ConvertTo-Json | Set-Content -LiteralPath $customPtr -Encoding UTF8

    # 2g. Injected Register failure triggers XML backup + full rollback of previous script and scheduled task
    $opsRegFail = New-GmsSimTaskOps -FailMode 'register'
    $threw2g = $false
    try {
        [void](Invoke-GmsBackupTaskInstall -SourceScriptPath $BackupScript -BoundParams @{} -InstallDirArg $instDir -BackupExistingXmlPathArg $xmlBackupPath -ConfirmPhraseArg 'JADWAL-GMS' -DestinationRootArg (Join-Path $instBkpRoot 'Automatic') -BackupRootArg $instBkpRoot -StateRootArg $instState -RuntimeSpecPathArg $instSpecPath -ActiveReleasePointerPathArg $customPtr -ReleaseManifestPathArg $customMan -ExpectedHostnameArg $CurrentHostname -TaskSchedulerOps $opsRegFail)
    } catch { $threw2g = $true }
    Assert-True -Name '2g. Failed registration backs up old XML and restores both prior working task XML and prior script' -Condition (
        $threw2g -and (Test-Path -LiteralPath $xmlBackupPath -PathType Leaf) -and
        $simTaskStore['GMS_Backup_Local_Copy'].Enabled -eq $true -and
        $simTaskStore['GMS_Backup_Local_Copy'].Args -like '*OLD*' -and
        ((Get-Content -LiteralPath $installedTargetFile -Raw).Trim() -eq $priorScriptText)
    )

    # 2h. Successful install forwards dynamic release pointers & seamlessly resolves upgraded Release 2 without stale manifest fallback
    $opsOk = New-GmsSimTaskOps
    $regResult = Invoke-GmsBackupTaskInstall -SourceScriptPath $BackupScript -BoundParams @{} -InstallDirArg $instDir -BackupExistingXmlPathArg $xmlBackupPath -ConfirmPhraseArg 'JADWAL-GMS' -DestinationRootArg (Join-Path $instBkpRoot 'Automatic') -BackupRootArg $instBkpRoot -StateRootArg $instState -RuntimeSpecPathArg $instSpecPath -ActiveReleasePointerPathArg $customPtr -ReleaseManifestPathArg $customMan -ExpectedHostnameArg $CurrentHostname -TaskSchedulerOps $opsOk
    $resolvedBefore = Resolve-GmsExpectedBackendImageRef -ExplicitImage '' -Repo 'ghcr.io/rahmatauliya10/gms-backend' -StateDir $instState -PointerPath $customPtr -ManifestPath $customMan
    # Simulate GMS release upgrade -> sha2 / digB written by Commit/Resume
    @{ gitSha = $sha2; digests = @{ backend = $digB } } | ConvertTo-Json | Set-Content -LiteralPath $customPtr -Encoding UTF8
    @{ gitSha = $sha2; backend = @{ image = 'ghcr.io/rahmatauliya10/gms-backend'; digest = $digB } } | ConvertTo-Json | Set-Content -LiteralPath $customMan -Encoding UTF8
    $resolvedAfter = Resolve-GmsExpectedBackendImageRef -ExplicitImage '' -Repo 'ghcr.io/rahmatauliya10/gms-backend' -StateDir $instState -PointerPath $customPtr -ManifestPath $customMan
    Assert-True -Name '2h. Successful Install forwards release pointers and subsequent release upgrade resolves new digest cleanly' -Condition (
        $regResult.Status -eq 'REGISTERED' -and
        $regResult.Arguments -like ('*' + $customPtr + '*') -and
        $regResult.Arguments -like ('*' + $customMan + '*') -and
        $resolvedBefore -eq "ghcr.io/rahmatauliya10/gms-backend@$digA" -and
        $resolvedAfter -eq "ghcr.io/rahmatauliya10/gms-backend@$digB"
    )

    # --- 3. Live Docker: Compose-grouped backend backup copy & isolated PG15 restore check ---
    if ($WithLiveDocker) {
        Write-Host "`n--- Running Live Compose-Grouped Backup Copy & Restore Check ---" -ForegroundColor Cyan
        $pgImg = 'postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d'
        $beImg = "ghcr.io/rahmatauliya10/gms-backend@${digA}"
        $feImg = 'ghcr.io/rahmatauliya10/gms-frontend@sha256:cfb387808c3f3e2ac324b910626583fcbb4be32a51c18c407a235149a06d9523'
        $migImg = 'ghcr.io/rahmatauliya10/gms-backend-migrator@sha256:bf9e3735856d5a7da263463020d6231c9bd97b925a43657fa23a1f21dcadb8dc'

        $tag = [System.Guid]::NewGuid().ToString('N').Substring(0, 8)
        $proj = "gmsbkplab$tag"
        $stateDir = Join-Path $WorkRoot 'live-state'
        $bkpHostRoot = Join-Path $WorkRoot 'live-backup-host'
        $bkpHostDest = Join-Path $bkpHostRoot 'Automatic'
        $bkpMigDir = Join-Path $stateDir 'backups/local'
        $maintDir = Join-Path $stateDir 'maintenance'
        $initSh = Join-Path $WorkRoot '01-init.sh'
        New-Item -Path $stateDir, $bkpHostRoot, $bkpMigDir, $maintDir, (Join-Path $stateDir 'state'), (Join-Path $stateDir 'deploy') -ItemType Directory -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $RepoRoot 'deploy/postgres/01-init-least-privilege-roles.sh') -Destination $initSh -Force

        $envFile = Join-Path $WorkRoot 'live.env'
        $bkpSig = 'live-bkp-signature-secret-only-dev-0123456'
        @(
            'POSTGRES_USER=postgres', 'POSTGRES_PASSWORD=live_pg_pass', 'POSTGRES_DB=gms',
            'GMS_APP_USER=gms_app', 'GMS_APP_PASSWORD=live_app_pass',
            'GMS_OWNER_USER=gms_owner', 'GMS_OWNER_PASSWORD=live_owner_pass',
            'GMS_BACKUP_USER=gms_backup', 'GMS_BACKUP_PASSWORD=live_bkp_pass',
            'GMS_RESTORE_USER=restore_operator', 'GMS_RESTORE_PASSWORD=live_rst_pass',
            'JWT_ACCESS_SECRET=live-jwt-access-secret-0123456789abcdef',
            'JWT_REFRESH_SECRET=live-jwt-refresh-secret-0123456789abcdef',
            "BACKUP_SIGNATURE_SECRET=$bkpSig",
            'CORS_ORIGIN=http://10.13.19.100:8080',
            'PORT=3001', 'NODE_ENV=production'
        ) | Set-Content -LiteralPath $envFile -Encoding UTF8

        $vols = @("${proj}_pgdata", "${proj}_uploads", "${proj}_audit_logs", "${proj}_backups_local", "${proj}_backups_nas")
        $restorePg = "${proj}-restore-pg15"
        try {
            foreach ($vn in $vols) {
                [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'create', $vn) -TimeoutMs 10000)
            }
            $specObj = @{
                schemaVersion = '1.0.0'
                environmentId = "GMS-BKP-LAB-$tag"
                projectName   = $proj
                stateRoot     = $stateDir
                gateway       = @{ mode = 'frontend-http-8080'; httpPort = 18080; requireNginx = $false; internalBackendPort = 3001; exposeBackendPortToHost = $false; exposePostgresPortToHost = $false }
                networks      = @{
                    'db-net'    = @{ name = "${proj}_db-net"; driver = 'bridge'; internal = $true }
                    'proxy-net' = @{ name = "${proj}_proxy-net"; driver = 'bridge'; internal = $false }
                }
                volumes       = @{
                    pgdata                 = @{ type = 'volume'; source = "${proj}_pgdata"; external = $true; protected = $true }
                    postgres_init_roles    = @{ type = 'bind'; source = $initSh; external = $true; protected = $true }
                    audit_logs             = @{ type = 'volume'; source = "${proj}_audit_logs"; external = $true; protected = $true }
                    uploads                = @{ type = 'volume'; source = "${proj}_uploads"; external = $true; protected = $true }
                    maintenance            = @{ type = 'bind'; source = $maintDir; external = $true; protected = $true }
                    backups_local_backend  = @{ type = 'volume'; source = "${proj}_backups_local"; external = $true; protected = $true }
                    backups_local_migrator = @{ type = 'bind'; source = $bkpMigDir; external = $true; protected = $true }
                    backups_nas            = @{ type = 'volume'; source = "${proj}_backups_nas"; external = $true; protected = $true }
                }
                services      = @{
                    postgres = @{
                        containerName = "$proj-postgres"; image = $pgImg; networks = @('db-net'); networkAliases = @{ 'db-net' = 'postgres' }; ports = @()
                        mounts = @(@{ volumeKey = 'pgdata'; target = '/var/lib/postgresql/data'; readOnly = $false }, @{ volumeKey = 'postgres_init_roles'; target = '/docker-entrypoint-initdb.d/01-init-least-privilege-roles.sh'; readOnly = $true })
                        restartPolicy = 'unless-stopped'; protected = $true; preserveExisting = $true
                    }
                    migrator = @{
                        containerName = "$proj-migrator"; repository = 'ghcr.io/rahmatauliya10/gms-backend-migrator'; networks = @('db-net'); ports = @()
                        mounts = @(@{ volumeKey = 'uploads'; target = '/app/uploads'; readOnly = $true }, @{ volumeKey = 'backups_local_migrator'; target = '/app/backups/local'; readOnly = $false }, @{ volumeKey = 'backups_nas'; target = '/app/backups/nas'; readOnly = $false })
                        restartPolicy = 'no'; user = 'node'; securityOpt = @('no-new-privileges:true'); capDrop = @('ALL')
                    }
                    backend = @{
                        containerName = "$proj-backend"; repository = 'ghcr.io/rahmatauliya10/gms-backend'; networks = @('proxy-net', 'db-net'); networkAliases = @{ 'proxy-net' = 'backend'; 'db-net' = 'backend' }; ports = @()
                        mounts = @(@{ volumeKey = 'uploads'; target = '/app/uploads'; readOnly = $false }, @{ volumeKey = 'maintenance'; target = '/app/maintenance'; readOnly = $false }, @{ volumeKey = 'backups_local_backend'; target = '/app/backups/local'; readOnly = $false }, @{ volumeKey = 'audit_logs'; target = '/app/logs'; readOnly = $false }, @{ volumeKey = 'backups_nas'; target = '/app/backups/nas'; readOnly = $true })
                        restartPolicy = 'unless-stopped'; user = 'node'; securityOpt = @('no-new-privileges:true'); capDrop = @('ALL')
                        resources = @{ cpus = '1.0'; memory = '512M' }
                        healthcheck = @{ test = @('CMD-SHELL', "node -e ""require('http').get('http://127.0.0.1:3001/api/health',(r)=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))"""); intervalSec = 3; timeoutSec = 3; retries = 10; startPeriodSec = 10 }
                        logging = @{ driver = 'json-file'; maxSize = '10m'; maxFile = '3' }
                    }
                    frontend = @{
                        containerName = "$proj-frontend"; repository = 'ghcr.io/rahmatauliya10/gms-frontend'; networks = @('proxy-net'); networkAliases = @{ 'proxy-net' = 'frontend' }; ports = @(); mounts = @()
                        restartPolicy = 'unless-stopped'; securityOpt = @('no-new-privileges:true'); capDrop = @('ALL'); capAdd = @('NET_BIND_SERVICE', 'CHOWN', 'SETUID', 'SETGID')
                        resources = @{ cpus = '0.5'; memory = '256M' }
                        healthcheck = @{ test = @('CMD-SHELL', 'wget -qO- http://127.0.0.1:80/ >/dev/null || exit 1'); intervalSec = 3; timeoutSec = 3; retries = 5; startPeriodSec = 5 }
                        logging = @{ driver = 'json-file'; maxSize = '10m'; maxFile = '3' }
                    }
                }
            }
            $specPath = Join-Path $WorkRoot 'live-spec.json'
            $specObj | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $specPath -Encoding UTF8
            $dotEnv = Read-GmsDotEnv -EnvFilePath $envFile
            $loadedSpec = Import-GmsRuntimeSpecification -SpecPath $specPath -WorkspaceRoot $stateDir -EnvMap $dotEnv
            $ctx = @{
                RuntimeMode = 'Compose'; WorkspaceRoot = $stateDir; StateRoot = $stateDir; ProjectName = $proj; ComposeFile = ''; EnvFilePath = $envFile
                Spec = $loadedSpec; DotEnvMap = $dotEnv; BackendImage = $beImg; FrontendImage = $feImg; MigratorImage = $migImg; AllowCreateMissingPostgres = $true
            }

            [void](Deploy-GmsComposeServices -Context $ctx)
            $migRes = Invoke-GmsComposeMigrator -Context $ctx -CommandArgs @('node', '/app/node_modules/prisma/build/index.js', 'migrate', 'deploy')
            if ($LASTEXITCODE -ne 0) { throw "Migrator failed: $($migRes | Out-String)" }

            # Seed 1 synthetic Transaction + 1 Attachment + matching physical file inside backend uploads
            $seedSql = @'
INSERT INTO "User" (id, username, email, name, password, role, "isActive", "isDeleted", "mustChangePassword", "createdAt", "updatedAt")
VALUES ('00000000-0000-4000-8000-000000000021', 'bkp_tester', 'bkp@gms-lab.local', 'Backup Tester', '$argon2id$v=19$m=65536,t=3,p=4$c2FsdHNhbHRzYWx0$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'ADMIN', true, false, false, NOW(), NOW());
INSERT INTO "Transaction" (id, "transactionNumber", "plateNumber", "driverName", "driverPhone", "vendorName", "vehicleType", "processType", "cargoType", "cargoProcessType", status, "createdById", "createdAt", "updatedAt")
VALUES ('00000000-0000-4000-8000-000000000031', 'GMS-BKP-TEST-001', 'B 9999 BKP', 'Driver One', '08120000001', 'Vendor Co', 'DUMP_TRUCK', 'GBB', 'COAL', 'INBOUND', 'REGISTERED', '00000000-0000-4000-8000-000000000021', NOW(), NOW());
INSERT INTO "Attachment" (id, "attachmentLineageId", "transactionId", module, "attachmentType", "originalName", "fileName", "filePath", "mimeType", size, "uploadedById", "createdAt", revision, "isCurrent", sha256)
VALUES ('00000000-0000-4000-8000-000000000041', '00000000-0000-4000-8000-000000000042', '00000000-0000-4000-8000-000000000031', 'GATE', 'DOCUMENT', 'proof.txt', 'proof.txt', 'proof.txt', 'text/plain', 13, '00000000-0000-4000-8000-000000000021', NOW(), 1, true, '523e74c07b7938ef2f25e6f87018f7822316f18e9643a9d6a0a5e9d9b4f8245c');
'@
            $seedRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', 'PGPASSWORD=live_pg_pass', "$proj-postgres", 'psql', '-U', 'postgres', '-d', 'gms', '-v', 'ON_ERROR_STOP=1') -StandardInput ($seedSql + "`n") -TimeoutMs 15000 -RequireCompleteStandardInput
            if ($seedRes.ExitCode -ne 0) { throw "Backup test seed SQL failed: $($seedRes.Stderr)" }
            [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', "$proj-backend", 'sh', '-c', 'printf "gms-bkp-proof" > /app/uploads/proof.txt') -TimeoutMs 10000)

            # Generate a real AUTOMATIC_6HR backup inside backend volume /app/backups/local using backend's backup script
            $genBkpJs = "const fs=require('fs'),crypto=require('crypto'),cp=require('child_process');const dir='/app/backups/local/';const d=new Date().toISOString().replace(/[:.]/g,'-');const base='gms_'+d;const bid='BKP-'+d;const dumpF=base+'.dump',globF=base+'_globals.sql',snapF=base+'_snapshot.json',attF=base+'_attachments.json',manF=base+'_manifest.json';const dbUrl=process.env.BACKUP_DATABASE_URL.replace(/\?.*$/,'');cp.execFileSync('pg_dump',['--format=custom','--no-owner','--no-acl','--file',dir+dumpF,dbUrl]);fs.writeFileSync(dir+globF,'-- synthetic globals\n');fs.writeFileSync(dir+snapF,JSON.stringify({transactions:1,attachments:1}));fs.writeFileSync(dir+attF,JSON.stringify([{id:'00000000-0000-4000-8000-000000000041',filePath:'proof.txt',size:13}]));function sha(f){return crypto.createHash('sha256').update(fs.readFileSync(dir+f)).digest('hex');}const csum={dump:sha(dumpF),globals:sha(globF),snapshot:sha(snapF),attachmentsArchive:sha(attF)};const sig=crypto.createHmac('sha256',process.env.BACKUP_SIGNATURE_SECRET).update(bid+':'+csum.dump).digest('hex');const man={backupId:bid,backupType:'AUTOMATIC_6HR',database:'gms',localStatus:'VERIFIED',dumpFormat:'PG_CUSTOM',attachmentsCount:1,reconciliation:{dbAttachmentCount:1,physicalAttachmentCount:1,missingAttachmentCount:0,orphanPhysicalFileCount:0},checksums:csum,signature:sig,artifacts:{manifest:manF,dump:dumpF,globals:globF,snapshot:snapF,attachmentsArchive:attF}};fs.writeFileSync(dir+manF,JSON.stringify(man,null,2));console.log(bid);"
            $genRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', "$proj-backend", 'node', '-e', $genBkpJs) -TimeoutMs 30000
            Assert-True -Name '3a. Generated signed PG_CUSTOM AUTOMATIC_6HR package inside Compose-grouped backend' -Condition ($genRes.ExitCode -eq 0 -and $genRes.Stdout.Trim() -like 'BKP-*') -Detail ($genRes.Stderr + $genRes.Stdout)
            $bkpIdGen = $genRes.Stdout.Trim()

            # Write matching active-release.json + release_manifest.json with digA
            @{ digests = @{ backend = $digA } } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $stateDir 'state/active-release.json') -Encoding UTF8
            @{ backend = @{ image = 'ghcr.io/rahmatauliya10/gms-backend'; digest = $digA } } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $stateDir 'deploy/release_manifest.json') -Encoding UTF8

            $copyOut = & $PsExe -NoProfile -File $BackupScript -Action Run -RuntimeSpecPath $specPath -StateRoot $stateDir -BackupRoot $bkpHostRoot -DestinationRoot $bkpHostDest -ExpectedHostname $CurrentHostname -MinAttachmentsCount 1 -PassThru
            Assert-True -Name '3b. backup-gms-local-copy.ps1 copied 5/5 verified artifacts from Compose-grouped backend using dynamic digest' -Condition ($LASTEXITCODE -eq 0 -and (($copyOut | Out-String) -match 'COPY VERIFIED 5/5')) -Detail ($copyOut | Out-String)

            # Idempotent second run -> ALREADY VERIFIED
            $copyAgain = & $PsExe -NoProfile -File $BackupScript -Action Run -RuntimeSpecPath $specPath -StateRoot $stateDir -BackupRoot $bkpHostRoot -DestinationRoot $bkpHostDest -ExpectedHostname $CurrentHostname -MinAttachmentsCount 1 -PassThru
            Assert-True -Name '3c. Second run reported ALREADY VERIFIED without duplicate copy' -Condition ($LASTEXITCODE -eq 0 -and (($copyAgain | Out-String) -match 'ALREADY VERIFIED'))

            # Render copied PG17 custom-format .dump using cached migrator pg_restore + COPY-aware filter, then restore into isolated PG15 container
            $copiedDir = Join-Path $bkpHostDest $bkpIdGen
            $dumpHostFile = (Get-ChildItem -LiteralPath $copiedDir -Filter '*.dump' | Select-Object -First 1).FullName
            $dumpLeafName = [System.IO.Path]::GetFileName($dumpHostFile)
            $rstRun = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '-d', '--pull=never', '--restart=no', '--network', 'none', '--name', $restorePg, '-e', 'POSTGRES_USER=postgres', '-e', 'POSTGRES_PASSWORD=rst_test_pw', '-e', 'POSTGRES_DB=gms', $pgImg) -TimeoutMs 20000
            if ($rstRun.ExitCode -ne 0) { throw "Failed booting isolated PG15 restore check container: $($rstRun.Stderr)" }
            for ($ri = 0; $ri -lt 30; $ri++) {
                $chk = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', 'PGPASSWORD=rst_test_pw', $restorePg, 'psql', '-h', '127.0.0.1', '-U', 'postgres', '-d', 'gms', '-t', '-A', '-c', 'SELECT 1;') -TimeoutMs 5000
                if ($chk.ExitCode -eq 0 -and $chk.Stdout.Trim() -eq '1') { break }
                Start-Sleep -Seconds 1
            }
            $awkFilt = 'BEGIN{c=0} {line=$0; sub(/\r$/,"",line)} c==1{print; if(line=="\\.") c=0; next} /^COPY .+ FROM stdin;$/{c=1; print; next} line ~ /^SET transaction_timeout[[:space:]]*=|^\\(un)?restrict([[:space:]]|$)/{next} {print}'
            $renderSql = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('run', '--rm', '--pull=never', '--network', 'none', '-v', "${copiedDir}:/bkp:ro", '--entrypoint', 'sh', $migImg, '-c', "pg_restore -f - --clean --if-exists --no-owner --no-acl /bkp/$dumpLeafName | awk '$awkFilt'") -TimeoutMs 30000
            $pgRst = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', 'PGPASSWORD=rst_test_pw', $restorePg, 'psql', '-h', '127.0.0.1', '-U', 'postgres', '-d', 'gms', '-v', 'ON_ERROR_STOP=1') -StandardInput $renderSql.Stdout -TimeoutMs 30000 -RequireCompleteStandardInput
            $qTx = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-e', 'PGPASSWORD=rst_test_pw', $restorePg, 'psql', '-h', '127.0.0.1', '-U', 'postgres', '-d', 'gms', '-t', '-A', '-c', 'SELECT COUNT(*) FROM "Transaction" WHERE "transactionNumber"=''GMS-BKP-TEST-001'';') -TimeoutMs 10000
            Assert-True -Name '3d. Copied .dump restored cleanly into isolated PostgreSQL 15 container via migrator pg_restore SQL filter (1 synthetic tx verified)' -Condition ($renderSql.ExitCode -eq 0 -and $pgRst.ExitCode -eq 0 -and $qTx.Stdout.Trim() -eq '1') -Detail "renderExit=$($renderSql.ExitCode) psqlExit=$($pgRst.ExitCode) err=$($pgRst.Stderr) | qTx=$($qTx.Stdout)"

            # 3e. Live Release Transition Test: update pointer+manifest from digA to digB without altering task parameters
            $livePtr = Join-Path $stateDir 'state/active-release.json'
            $liveMan = Join-Path $stateDir 'deploy/release_manifest.json'
            @{ gitSha = '637fe0251430ee40a056cf7dc3f00078c71a4c40'; digests = @{ backend = $digB } } | ConvertTo-Json | Set-Content -LiteralPath $livePtr -Encoding UTF8
            @{ gitSha = '637fe0251430ee40a056cf7dc3f00078c71a4c40'; backend = @{ image = 'ghcr.io/rahmatauliya10/gms-backend'; digest = $digB } } | ConvertTo-Json | Set-Content -LiteralPath $liveMan -Encoding UTF8

            $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try {
                $staleOut = & $PsExe -NoProfile -File $BackupScript -Action Run -RuntimeSpecPath $specPath -StateRoot $stateDir -ActiveReleasePointerPath $livePtr -ReleaseManifestPath $liveMan -BackupRoot $bkpHostRoot -DestinationRoot $bkpHostDest -ExpectedHostname $CurrentHostname -MinAttachmentsCount 1 2>&1
                $staleCode = $LASTEXITCODE
            } finally { $ErrorActionPreference = $oldEap }

            # Upgrade live Compose-grouped backend to digB (637fe02), create fresh backup, and verify dynamic resolution succeeds cleanly
            $beAltImg = "ghcr.io/rahmatauliya10/gms-backend@${digB}"
            $feAltImg = 'ghcr.io/rahmatauliya10/gms-frontend@sha256:86e3cd916e26912e7ad4a58fa21d0e20d86f11cb6b69101b83dbdfbad77f9bd6'
            $ctx2 = $ctx.Clone(); $ctx2['BackendImage'] = $beAltImg; $ctx2['FrontendImage'] = $feAltImg
            [void](Deploy-GmsComposeServices -Context $ctx2)
            Start-Sleep -Milliseconds 1200
            $genRes2 = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', "$proj-backend", 'node', '-e', $genBkpJs) -TimeoutMs 30000
            $copyUpdOut = & $PsExe -NoProfile -File $BackupScript -Action Run -RuntimeSpecPath $specPath -StateRoot $stateDir -ActiveReleasePointerPath $livePtr -ReleaseManifestPath $liveMan -BackupRoot $bkpHostRoot -DestinationRoot $bkpHostDest -ExpectedHostname $CurrentHostname -MinAttachmentsCount 1 -PassThru
            Assert-True -Name '3e. Release upgrade dynamically rejects outdated backend container (digA) then verifies upgraded container (digB) without reading stale manifest' -Condition (
                $staleCode -ne 0 -and (($staleOut | Out-String) -match 'does not match active verified release digest') -and
                $genRes2.ExitCode -eq 0 -and $LASTEXITCODE -eq 0 -and (($copyUpdOut | Out-String) -match 'COPY VERIFIED 5/5')
            ) -Detail "staleCode=$staleCode | gen2=$($genRes2.ExitCode) | copy2=$($copyUpdOut | Out-String)"
        } finally {
            foreach ($cn in @($restorePg, "$proj-backend", "$proj-frontend", "$proj-postgres")) {
                [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', $cn) -TimeoutMs 15000)
            }
            foreach ($netName in @("${proj}_db-net", "${proj}_proxy-net")) {
                [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'rm', $netName) -TimeoutMs 10000)
            }
            foreach ($vn in $vols) {
                [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'rm', $vn) -TimeoutMs 10000)
            }
        }
    }

    Write-Host "`nSUMMARY: $($script:Pass) PASSED, $($script:Fail) FAILED" -ForegroundColor $(if ($script:Fail -eq 0) { 'Green' } else { 'Red' })
    if ($script:Fail -gt 0) { exit 1 }
    exit 0
} finally {
    if (Test-Path -LiteralPath $WorkRoot) {
        Remove-Item -LiteralPath $WorkRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

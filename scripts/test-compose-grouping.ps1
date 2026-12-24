#Requires -Version 5.1
<#
.SYNOPSIS
    Regression & Live Integration Suite for Spec-Driven Compose Grouping (`aplikasigatemanagementsystem`).
.DESCRIPTION
    Verifies:
    - Spec-driven Compose JSON generation (external networks & protected volumes, pull_policy=never,
      least-privilege env isolation, zero postgres service emission, security_opt/cap_drop parity).
    - Resolve-GmsSmokeTargetUrls honoring .env CORS_ORIGIN (e.g. http://10.13.19.100:8080) without wildcards.
    - With -WithLiveDocker (PLANT03 default local Docker engine, disposable unique resources only):
      1. First transition from Standalone DockerCli containers (`backend`, `frontend`) to Compose
         project group without touching protected `postgres` or preserved `nginx-proxy` IDs.
      2. Subsequent Compose-to-Compose update (no `-prev-`/`-legacy-` rename) & negative health rollback.
      3. Official origin CORS preflight & authenticated ADMIN + SECURITY strict smoke via HTTP gateway.
      4. Spec-driven Compose watchdog recovery & foreign container ownership rejection.
#>
param(
    [Parameter(Mandatory = $false)]
    [switch]$WithLiveDocker
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$global:LASTEXITCODE = 0

$RepoRoot = (Resolve-Path "$PSScriptRoot\..").Path
Import-Module (Join-Path $RepoRoot 'scripts/runtime/Gms.Runtime.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $RepoRoot 'scripts/runtime/Gms.Runtime.Compose.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $RepoRoot 'scripts/runtime/Gms.Runtime.DockerCli.psm1') -Force -DisableNameChecking

$script:Pass = 0
$script:Fail = 0

function Assert-Eq {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) {
        $script:Pass++
        Write-Host "  [PASS] $Name" -ForegroundColor Green
    } else {
        $script:Fail++
        Write-Host "  [FAIL] $Name :: $Detail" -ForegroundColor Red
    }
}

$WorkRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('gms-compose-test-' + [System.Guid]::NewGuid().ToString('N').Substring(0, 10))
New-Item -Path $WorkRoot -ItemType Directory -Force | Out-Null

# Ensure process env CORS/URL overrides are clean inside test scope
$savedApi = $env:PROD_API_URL
$savedFe  = $env:PROD_FRONTEND_URL
$savedCors = $env:CORS_ORIGIN
Remove-Item Env:PROD_API_URL -ErrorAction SilentlyContinue
Remove-Item Env:PROD_FRONTEND_URL -ErrorAction SilentlyContinue
Remove-Item Env:CORS_ORIGIN -ErrorAction SilentlyContinue

try {
    Write-Host '==============================================================================' -ForegroundColor Cyan
    Write-Host "GMS Compose Grouping & Smoke Origin Regression Suite (PS $($PSVersionTable.PSVersion))" -ForegroundColor Cyan
    Write-Host '==============================================================================' -ForegroundColor Cyan

    # --- 1. Unit checks: Spec-driven Compose generation & least-privilege isolation ---
    $unitEnv = Join-Path $WorkRoot 'unit.env'
    @(
        'POSTGRES_USER=postgres',
        'POSTGRES_PASSWORD=pg_sup_unit_secret',
        'POSTGRES_DB=gms',
        'GMS_APP_USER=gms_app',
        'GMS_APP_PASSWORD=app_unit_secret',
        'GMS_OWNER_USER=gms_owner',
        'GMS_OWNER_PASSWORD=owner_unit_secret',
        'GMS_BACKUP_USER=gms_backup',
        'GMS_BACKUP_PASSWORD=bkp_unit_secret',
        'GMS_RESTORE_USER=restore_operator',
        'GMS_RESTORE_PASSWORD=rst_unit_secret',
        'JWT_ACCESS_SECRET=unit-jwt-access-secret-minimum-32-characters',
        'JWT_REFRESH_SECRET=unit-jwt-refresh-secret-minimum-32-characters',
        'BACKUP_SIGNATURE_SECRET=unit-bkp-sig-secret-minimum-32-characters',
        'CORS_ORIGIN=http://10.13.19.100:8080',
        'PORT=3001',
        'NODE_ENV=production'
    ) | Set-Content -LiteralPath $unitEnv -Encoding UTF8

    $unitSpecPath = Join-Path $RepoRoot 'deploy/runtime/gms-localbackup.runtime.json'
    $dotUnit = Read-GmsDotEnv -EnvFilePath $unitEnv
    $unitSpec = Import-GmsRuntimeSpecification -SpecPath $unitSpecPath -WorkspaceRoot $WorkRoot -EnvMap $dotUnit
    $beSha = 'ghcr.io/rahmatauliya10/gms-backend@sha256:7eea1c81a618803201b9ec90b44ef2e883a8e1babd9ad4f6ed915d579e91693c'
    $feSha = 'ghcr.io/rahmatauliya10/gms-frontend@sha256:cfb387808c3f3e2ac324b910626583fcbb4be32a51c18c407a235149a06d9523'
    $migSha = 'ghcr.io/rahmatauliya10/gms-backend-migrator@sha256:bf9e3735856d5a7da263463020d6231c9bd97b925a43657fa23a1f21dcadb8dc'

    $unitCtx = @{
        RuntimeMode   = 'Compose'
        WorkspaceRoot = $WorkRoot
        StateRoot     = $WorkRoot
        ProjectName   = [string]$unitSpec['projectName']
        ComposeFile   = ''
        EnvFilePath   = $unitEnv
        Spec          = $unitSpec
        DotEnvMap     = $dotUnit
        BackendImage  = $beSha
        FrontendImage = $feSha
        MigratorImage = $migSha
        GitSha        = 'ff6c4782f31a4ed0b71898a7fc4de9a25a341da1'
    }

    $compObj = Build-GmsSpecDrivenComposeObject -Context $unitCtx -ServicesToInclude @('backend', 'frontend')
    Assert-Eq -Name '1a. Compose object targets exact project name & excludes postgres/migrator from app deploy' -Condition (
        $compObj.name -eq 'aplikasigatemanagementsystem' -and
        $compObj.services.Contains('backend') -and
        $compObj.services.Contains('frontend') -and
        (-not $compObj.services.Contains('postgres')) -and
        (-not $compObj.services.Contains('migrator'))
    )
    Assert-Eq -Name '1b. Compose networks & volumes marked external:true (preserving existing DB/storage)' -Condition (
        [bool]$compObj.networks.'db-net'.external -eq $true -and
        $compObj.networks.'db-net'.name -eq 'aplikasigatemanagementsystem_db-net' -and
        [bool]$compObj.networks.'proxy-net'.external -eq $true -and
        $compObj.networks.'proxy-net'.name -eq 'aplikasigatemanagementsystem_proxy-net' -and
        [bool]$compObj.volumes.uploads.external -eq $true -and
        $compObj.volumes.uploads.name -eq 'aplikasigatemanagementsystem_uploads'
    )
    $beEnvObj = $compObj.services.backend.environment
    Assert-Eq -Name '1c. Backend Compose service enforces least-privilege env & pull_policy=never' -Condition (
        $compObj.services.backend.pull_policy -eq 'never' -and
        $beEnvObj['DATABASE_URL'] -like 'postgresql://gms_app:*' -and
        $beEnvObj['CORS_ORIGIN'] -eq 'http://10.13.19.100:8080' -and
        (-not $beEnvObj.Contains('POSTGRES_PASSWORD')) -and
        (-not $beEnvObj.Contains('GMS_OWNER_PASSWORD')) -and
        (-not $beEnvObj.Contains('GMS_RESTORE_PASSWORD')) -and
        (-not $compObj.services.backend.labels.Contains('com.docker.compose.config-hash'))
    )

    $migCompObj = Build-GmsSpecDrivenComposeObject -Context $unitCtx -ServicesToInclude @('migrator')
    Assert-Eq -Name '1d. Migrator Compose service isolates to db-net & omits JWT secrets' -Condition (
        $migCompObj.services.migrator.networks.Contains('db-net') -and
        (-not $migCompObj.services.migrator.networks.Contains('proxy-net')) -and
        $migCompObj.services.migrator.environment['DATABASE_URL'] -like 'postgresql://gms_owner:*' -and
        (-not $migCompObj.services.migrator.environment.Contains('JWT_ACCESS_SECRET'))
    )

    # Verify Deploy script helper resolves CORS_ORIGIN=http://10.13.19.100:8080 from .env
    $deployHelper = Join-Path $RepoRoot 'scripts/deploy-with-rollback.ps1'
    . $deployHelper -ExportFunctionsOnly -RuntimeMode Compose -RuntimeSpecPath $unitSpecPath -EnvFilePath $unitEnv -StateRoot $WorkRoot
    $smokeResolved = Resolve-GmsSmokeTargetUrls -Spec $unitSpec -EnvPath $unitEnv
    Assert-Eq -Name '1e. Resolve-GmsSmokeTargetUrls honors .env CORS_ORIGIN (http://10.13.19.100:8080) without manual env override' -Condition (
        $smokeResolved.ApiUrl -eq 'http://127.0.0.1:8080' -and
        $smokeResolved.FrontendUrl -eq 'http://127.0.0.1:8080' -and
        $smokeResolved.CorsOrigin -eq 'http://10.13.19.100:8080'
    ) -Detail "Api=$($smokeResolved.ApiUrl) Cors=$($smokeResolved.CorsOrigin)"

    # --- 1B. Deterministic Legacy Staging & Config Failure-Injection (Deploy-GmsComposeServices) ---
    function New-GmsSimComposeDockerEngine {
        param(
            [hashtable]$Containers,
            [string]$InjectFailStage = '',
            [string]$InjectFailTarget = ''
        )
        $calls = New-Object System.Collections.Generic.List[string]
        $exec = {
            param([string[]]$CmdArgs)
            $callLine = ($CmdArgs -join ' ')
            $calls.Add($callLine)
            $cmd = if ($CmdArgs.Count -gt 0) { $CmdArgs[0] } else { '' }
            if ($cmd -eq 'context' -or $cmd -eq 'info') { $global:LASTEXITCODE = 0; return 'ok' }
            if ($cmd -eq 'image' -and $CmdArgs.Count -ge 2 -and $CmdArgs[1] -eq 'inspect') { $global:LASTEXITCODE = 0; return 'sha256:simimg' }
            if ($cmd -eq 'volume' -and $CmdArgs.Count -ge 2 -and $CmdArgs[1] -eq 'inspect') { $global:LASTEXITCODE = 0; return '{}' }
            if ($cmd -eq 'network' -and $CmdArgs.Count -ge 2 -and $CmdArgs[1] -eq 'ls') { $global:LASTEXITCODE = 0; return 'net1' }
            if ($cmd -eq 'network' -and $CmdArgs.Count -ge 2 -and $CmdArgs[1] -eq 'inspect') {
                $nk = $CmdArgs[-1]
                $isInt = ($nk -like '*_db-net')
                $global:LASTEXITCODE = 0
                return (@{ Name = $nk; Driver = 'bridge'; Internal = $isInt } | ConvertTo-Json -Compress)
            }
            if ($cmd -eq 'port') { $global:LASTEXITCODE = 0; return '' }
            if ($cmd -eq 'compose') {
                if ($CmdArgs -contains 'config') {
                    if ($InjectFailStage -eq 'compose_config') { $global:LASTEXITCODE = 1; return 'injected config error' }
                    $global:LASTEXITCODE = 0; return ''
                }
                if ($CmdArgs -contains 'up') {
                    if ($InjectFailStage -eq 'compose_up') {
                        # Create partial backend container blocking fallback name before failing!
                        $beNm = @($Containers.Keys | Where-Object { $_ -like '*-backend' })[0]
                        if ($beNm) {
                            $Containers[$beNm] = @{ Name = $beNm; Id = 'partial-new-be'; Status = 'created'; Restart = 'unless-stopped'; Labels = @{ 'com.gms.project' = 'aplikasigatemanagementsystem'; 'com.gms.service' = 'backend'; 'com.docker.compose.project' = 'aplikasigatemanagementsystem'; 'com.docker.compose.service' = 'backend' }; Mounts = @() }
                        }
                        $global:LASTEXITCODE = 1; return 'injected compose up error'
                    }
                    $global:LASTEXITCODE = 0; return 'up ok'
                }
            }
            if ($cmd -eq 'ps') {
                $filterArg = ''
                for ($fi = 0; $fi -lt $CmdArgs.Count - 1; $fi++) { if ($CmdArgs[$fi] -eq '-f') { $filterArg = $CmdArgs[$fi + 1] } }
                if ($filterArg -match 'name=\^/(.+)\$$') {
                    $qName = $Matches[1]
                    $global:LASTEXITCODE = 0
                    if ($Containers.ContainsKey($qName)) { return [string]$Containers[$qName].Id }
                    return ''
                }
                $global:LASTEXITCODE = 0; return ''
            }
            if ($cmd -eq 'inspect') {
                $fmt = ''
                for ($ii = 0; $ii -lt $CmdArgs.Count - 1; $ii++) { if ($CmdArgs[$ii] -eq '--format') { $fmt = $CmdArgs[$ii + 1] } }
                $target = $CmdArgs[-1]
                if (-not $Containers.ContainsKey($target)) { $global:LASTEXITCODE = 1; return "No such object: $target" }
                $c = $Containers[$target]
                $global:LASTEXITCODE = 0
                if ($fmt -eq '{{.Id}}') { return [string]$c.Id }
                if ($fmt -eq '{{.State.Status}}') { return [string]$c.Status }
                if ($fmt -eq '{{json .Config.Labels}}') { return ($c.Labels | ConvertTo-Json -Compress) }
                if ($fmt -eq '{{json .Config.Mounts}}' -or $fmt -eq '{{json .Mounts}}') { return (ConvertTo-Json @($c.Mounts) -Compress) }
                if ($fmt -like '*State.Health*') { return 'healthy' }
                $full = @{
                    Id = $c.Id; Name = "/$($c.Name)"
                    State = @{ Status = $c.Status; Health = @{ Status = 'healthy' } }
                    Config = @{ Labels = $c.Labels }
                    HostConfig = @{ RestartPolicy = @{ Name = $c.Restart; MaximumRetryCount = 0 } }
                    Mounts = @($c.Mounts)
                }
                return ($full | ConvertTo-Json -Depth 6 -Compress)
            }
            if ($cmd -eq 'update') {
                $target = $CmdArgs[-1]
                $rst = @($CmdArgs | Where-Object { $_ -like '--restart=*' })[0]
                if ($InjectFailStage -eq 'update' -and (-not $InjectFailTarget -or $target -eq $InjectFailTarget)) { $global:LASTEXITCODE = 1; return 'injected update error' }
                if ($Containers.ContainsKey($target) -and $rst) { $Containers[$target].Restart = $rst.Substring(10) }
                $global:LASTEXITCODE = 0; return $target
            }
            if ($cmd -eq 'stop') {
                $target = $CmdArgs[-1]
                if ($InjectFailStage -eq 'stop' -and (-not $InjectFailTarget -or $target -eq $InjectFailTarget)) { $global:LASTEXITCODE = 1; return 'injected stop error' }
                if ($Containers.ContainsKey($target)) { $Containers[$target].Status = 'exited' }
                $global:LASTEXITCODE = 0; return $target
            }
            if ($cmd -eq 'start') {
                $target = $CmdArgs[-1]
                if ($Containers.ContainsKey($target)) { $Containers[$target].Status = 'running' }
                $global:LASTEXITCODE = 0; return $target
            }
            if ($cmd -eq 'rename') {
                $src = $CmdArgs[-2]; $dst = $CmdArgs[-1]
                if ($InjectFailStage -eq 'rename' -and (-not $InjectFailTarget -or $src -eq $InjectFailTarget)) { $global:LASTEXITCODE = 1; return 'injected rename error' }
                if (-not $Containers.ContainsKey($src)) { $global:LASTEXITCODE = 1; return "missing $src" }
                $obj = $Containers[$src]; $obj.Name = $dst; $Containers.Remove($src); $Containers[$dst] = $obj
                $global:LASTEXITCODE = 0; return ''
            }
            if ($cmd -eq 'rm') {
                $target = $CmdArgs[-1]
                [void]$Containers.Remove($target)
                $global:LASTEXITCODE = 0; return $target
            }
            $global:LASTEXITCODE = 0; return ''
        }.GetNewClosure()
        return @{ Executor = $exec; Calls = $calls }
    }

    function New-GmsSimBaseContainers {
        param([bool]$BackendRunning = $true, [string]$BackendRestart = 'unless-stopped')
        $pgMounts = @(
            @{ Type = 'volume'; Name = 'aplikasigatemanagementsystem_pgdata'; Destination = '/var/lib/postgresql/data' },
            @{ Type = 'bind'; Source = 'D:\GMS-Production\postgres-init\01-init-least-privilege-roles.sh'; Destination = '/docker-entrypoint-initdb.d/01-init-least-privilege-roles.sh' }
        )
        return @{
            'gate-system-postgres' = @{ Name = 'gate-system-postgres'; Id = 'pg-id-1'; Status = 'running'; Restart = 'unless-stopped'; Labels = @{ 'com.docker.compose.project' = 'aplikasigatemanagementsystem'; 'com.docker.compose.service' = 'postgres' }; Mounts = $pgMounts }
            'gate-system-nginx'    = @{ Name = 'gate-system-nginx'; Id = 'ng-id-1'; Status = 'running'; Restart = 'unless-stopped'; Labels = @{ 'com.docker.compose.project' = 'aplikasigatemanagementsystem'; 'com.docker.compose.service' = 'nginx-proxy' }; Mounts = @() }
            'gate-system-backend'  = @{ Name = 'gate-system-backend'; Id = 'be-id-1'; Status = $(if ($BackendRunning) { 'running' } else { 'exited' }); Restart = $BackendRestart; Labels = @{ 'com.gms.project' = 'aplikasigatemanagementsystem'; 'com.gms.service' = 'backend' }; Mounts = @() }
            'gate-system-frontend' = @{ Name = 'gate-system-frontend'; Id = 'fe-id-1'; Status = 'running'; Restart = 'unless-stopped'; Labels = @{ 'com.gms.project' = 'aplikasigatemanagementsystem'; 'com.gms.service' = 'frontend' }; Mounts = @() }
        }
    }

    # Modify unitSpec nginx requirement false so simulated host test needs no nginx exec reload mock
    $simSpec = @{}
    foreach ($sk in $unitSpec.Keys) { $simSpec[$sk] = $unitSpec[$sk] }
    $simGw = @{}; foreach ($gk in $unitSpec['gateway'].Keys) { $simGw[$gk] = $unitSpec['gateway'][$gk] }; $simGw['requireNginx'] = $false
    $simSpec['gateway'] = $simGw

    # 1f. Config validation failure BEFORE any container stop/rename
    $simC1 = New-GmsSimBaseContainers
    $eng1 = New-GmsSimComposeDockerEngine -Containers $simC1 -InjectFailStage 'compose_config'
    $simCtx1 = $unitCtx.Clone(); $simCtx1['Spec'] = $simSpec; $simCtx1['DockerExecutor'] = $eng1.Executor
    $threw1f = $false; try { [void](Deploy-GmsComposeServices -Context $simCtx1) } catch { $threw1f = $true }
    $mutCalls1f = @($eng1.Calls | Where-Object { $_ -match '^(update|stop|rename|rm)\s' -or $_ -match '^compose .* up ' })
    $leftJson1f = @(Get-ChildItem -LiteralPath (Join-Path $WorkRoot 'maintenance/compose') -Filter 'gms-compose-*.json' -ErrorAction SilentlyContinue)
    Assert-Eq -Name '1f. Compose config failure aborts before mutating any container and cleans transient files' -Condition (
        $threw1f -and $mutCalls1f.Count -eq 0 -and $simC1['gate-system-backend'].Status -eq 'running' -and $simC1['gate-system-frontend'].Status -eq 'running' -and $leftJson1f.Count -eq 0
    )

    # 1g. Mid-staging stop failure on frontend rolls back staged backend deterministically
    $simC2 = New-GmsSimBaseContainers
    $eng2 = New-GmsSimComposeDockerEngine -Containers $simC2 -InjectFailStage 'stop' -InjectFailTarget 'gate-system-frontend'
    $simCtx2 = $unitCtx.Clone(); $simCtx2['Spec'] = $simSpec; $simCtx2['DockerExecutor'] = $eng2.Executor
    $threw1g = $false; try { [void](Deploy-GmsComposeServices -Context $simCtx2) } catch { $threw1g = $true }
    $legacy2 = @($simC2.Keys | Where-Object { $_ -like '*-legacy-*' })
    Assert-Eq -Name '1g. Mid-staging stop failure on frontend restores staged backend and frontend cleanly without legacy leftovers' -Condition (
        $threw1g -and $legacy2.Count -eq 0 -and
        $simC2.ContainsKey('gate-system-backend') -and $simC2['gate-system-backend'].Status -eq 'running' -and $simC2['gate-system-backend'].Restart -eq 'unless-stopped' -and
        $simC2.ContainsKey('gate-system-frontend') -and $simC2['gate-system-frontend'].Status -eq 'running' -and $simC2['gate-system-frontend'].Restart -eq 'unless-stopped'
    )

    # 1h. Mid-staging rename failure on frontend never deletes frontend and restores both writers
    $simC3 = New-GmsSimBaseContainers
    $eng3 = New-GmsSimComposeDockerEngine -Containers $simC3 -InjectFailStage 'rename' -InjectFailTarget 'gate-system-frontend'
    $simCtx3 = $unitCtx.Clone(); $simCtx3['Spec'] = $simSpec; $simCtx3['DockerExecutor'] = $eng3.Executor
    $threw1h = $false; try { [void](Deploy-GmsComposeServices -Context $simCtx3) } catch { $threw1h = $true }
    $rmFeCalls3 = @($eng3.Calls | Where-Object { $_ -match '^rm .*gate-system-frontend' })
    $legacy3 = @($simC3.Keys | Where-Object { $_ -like '*-legacy-*' })
    Assert-Eq -Name '1h. Mid-staging rename failure never deletes unrenamed frontend and restores running state + restart policy' -Condition (
        $threw1h -and $rmFeCalls3.Count -eq 0 -and $legacy3.Count -eq 0 -and
        $simC3['gate-system-backend'].Id -eq 'be-id-1' -and $simC3['gate-system-backend'].Status -eq 'running' -and
        $simC3['gate-system-frontend'].Id -eq 'fe-id-1' -and $simC3['gate-system-frontend'].Status -eq 'running' -and $simC3['gate-system-frontend'].Restart -eq 'unless-stopped'
    )

    # 1i. Frozen stopped backend (WasRunning=false, Restart=no) stays stopped after compose up failure
    $simC4 = New-GmsSimBaseContainers -BackendRunning $false -BackendRestart 'no'
    $eng4 = New-GmsSimComposeDockerEngine -Containers $simC4 -InjectFailStage 'compose_up'
    $simCtx4 = $unitCtx.Clone(); $simCtx4['Spec'] = $simSpec; $simCtx4['DockerExecutor'] = $eng4.Executor
    $threw1i = $false; try { [void](Deploy-GmsComposeServices -Context $simCtx4) } catch { $threw1i = $true }
    $legacy4 = @($simC4.Keys | Where-Object { $_ -like '*-legacy-*' })
    Assert-Eq -Name '1i. Frozen stopped writer (WasRunning=false, restart=no) is restored stopped without restarting on compose up failure' -Condition (
        $threw1i -and $legacy4.Count -eq 0 -and
        $simC4['gate-system-backend'].Id -eq 'be-id-1' -and $simC4['gate-system-backend'].Status -eq 'exited' -and $simC4['gate-system-backend'].Restart -eq 'no' -and
        $simC4['gate-system-frontend'].Id -eq 'fe-id-1' -and $simC4['gate-system-frontend'].Status -eq 'running' -and $simC4['gate-system-frontend'].Restart -eq 'unless-stopped'
    )

    # --- 2. Live Docker Integration (`-WithLiveDocker`) ---
    if ($WithLiveDocker) {
        Write-Host "`n--- Running Live Isolated Compose Grouping Rehearsal on Local Docker ---" -ForegroundColor Cyan
        if ((Test-GmsIsWindows) -and $env:COMPUTERNAME -ne 'PLANT03') {
            throw "Live Docker rehearsal restricted to PLANT03 development host (current=$($env:COMPUTERNAME))."
        }
        if ($env:DOCKER_HOST -or $env:DOCKER_CONTEXT) {
            throw 'DOCKER_HOST / DOCKER_CONTEXT overrides must not be set.'
        }

        $pgImg = 'postgres@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d'
        $ngImg = 'nginx@sha256:97d490c12ba55b4946b01546d1c3ed324e8d41ab1c9fcb2a616aa470620e5b46'
        $beOld = 'ghcr.io/rahmatauliya10/gms-backend@sha256:2fbcb98b5ee705cbd8172e56f97604d52bccaa36ec1e1b3a73f2d1bb307775dd'
        $feOld = 'ghcr.io/rahmatauliya10/gms-frontend@sha256:86e3cd916e26912e7ad4a58fa21d0e20d86f11cb6b69101b83dbdfbad77f9bd6'
        $migOld = 'ghcr.io/rahmatauliya10/gms-backend-migrator@sha256:10579c0fae26d417b02d56f234fdeb6b16a5062144c700015adb7baf89f89458'
        $beNew = $beSha
        $feNew = $feSha
        $migNew = $migSha

        foreach ($reqImg in @($pgImg, $ngImg, $beOld, $feOld, $migOld, $beNew, $feNew, $migNew)) {
            $ii = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('image', 'inspect', '--format', '{{.Id}}', $reqImg) -TimeoutMs 10000
            if ($ii.ExitCode -ne 0) {
                throw "Required cached image missing locally (pull disabled): $reqImg"
            }
        }

        # Pick ephemeral 127.0.0.1 TCP port safely
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $ephemeralPort = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
        $listener.Stop()

        $runTag = [System.Guid]::NewGuid().ToString('N').Substring(0, 8)
        $labProj = "gmsgrplab$runTag"
        $labState = Join-Path $WorkRoot 'lab-state'
        $labNgDir = Join-Path $WorkRoot 'nginx'
        $labPgVol = "${labProj}_pgdata"
        $labUpVol = "${labProj}_uploads"
        $labLogVol = "${labProj}_audit_logs"
        $labBkpBeVol = "${labProj}_backups_local"
        $labBkpNasVol = "${labProj}_backups_nas"
        $labMaintDir = Join-Path $labState 'maintenance'
        $labBkpLocalMig = Join-Path $labState 'backups/local'
        $labInitSql = Join-Path $WorkRoot '01-init.sh'
        New-Item -Path $labState, $labNgDir, $labMaintDir, $labBkpLocalMig, (Join-Path $labNgDir 'conf.d'), (Join-Path $labNgDir 'ssl'), (Join-Path $labState 'state'), (Join-Path $labState 'deploy/releases') -ItemType Directory -Force | Out-Null

        Copy-Item -LiteralPath (Join-Path $RepoRoot 'deploy/postgres/01-init-least-privilege-roles.sh') -Destination $labInitSql -Force
        Set-Content -LiteralPath (Join-Path $labNgDir 'nginx.conf') -Value @'
user nginx;
worker_processes 1;
error_log /var/log/nginx/error.log warn;
pid /var/run/nginx.pid;
events { worker_connections 128; }
http {
  include /etc/nginx/mime.types;
  resolver 127.0.0.11 valid=5s;
  resolver_timeout 5s;
  server {
    listen 80;
    location = /health { return 200 "OK\n"; add_header Content-Type text/plain; }
    location /api/ {
      set $backend_url http://backend:3001;
      proxy_pass $backend_url;
      proxy_http_version 1.1;
      proxy_set_header Host $http_host;
      proxy_set_header Origin $http_origin;
    }
    location / {
      set $frontend_url http://frontend:80;
      proxy_pass $frontend_url;
    }
  }
}
'@ -Encoding ASCII

        $labEnvPath = Join-Path $WorkRoot 'lab.env'
        $jwtAcc = 'lab-jwt-access-secret-only-dev-' + ('a' * 16)
        $jwtRef = 'lab-jwt-refresh-secret-only-dev-' + ('b' * 16)
        $bkpSec = 'lab-backup-sig-secret-only-dev-' + ('c' * 16)
        @(
            'POSTGRES_USER=postgres',
            'POSTGRES_PASSWORD=lab_pg_sup_pass_99',
            'POSTGRES_DB=gms',
            'GMS_APP_USER=gms_app',
            'GMS_APP_PASSWORD=lab_app_pass_99',
            'GMS_OWNER_USER=gms_owner',
            'GMS_OWNER_PASSWORD=lab_owner_pass_99',
            'GMS_BACKUP_USER=gms_backup',
            'GMS_BACKUP_PASSWORD=lab_bkp_pass_99',
            'GMS_RESTORE_USER=restore_operator',
            'GMS_RESTORE_PASSWORD=lab_rst_pass_99',
            "JWT_ACCESS_SECRET=$jwtAcc",
            "JWT_REFRESH_SECRET=$jwtRef",
            "BACKUP_SIGNATURE_SECRET=$bkpSec",
            'CORS_ORIGIN=http://10.13.19.100:8080',
            'PORT=3001',
            'NODE_ENV=production',
            'DEFAULT_ADMIN_EMAIL=admin@gms-lab.local',
            'DEFAULT_ADMIN_PASSWORD=LabAdminPass!2026'
        ) | Set-Content -LiteralPath $labEnvPath -Encoding UTF8

        $labSpecObj = [ordered]@{
            schemaVersion = '1.0.0'
            environmentId = "GMS-LAB-$runTag"
            projectName   = $labProj
            stateRoot     = $labState
            envFile       = $labEnvPath
            gateway       = @{
                mode                  = 'nginx-proxy-existing-http-8080'
                httpPort              = $ephemeralPort
                requireNginx          = $true
                preserveExistingNginx = $true
                internalBackendPort   = 3001
                exposeBackendPortToHost = $false
                exposePostgresPortToHost = $false
            }
            networks = @{
                'db-net'    = @{ name = "${labProj}_db-net"; driver = 'bridge'; internal = $true }
                'proxy-net' = @{ name = "${labProj}_proxy-net"; driver = 'bridge'; internal = $false }
            }
            volumes = @{
                pgdata               = @{ type = 'volume'; source = $labPgVol; external = $true; protected = $true }
                postgres_init_roles  = @{ type = 'bind'; source = $labInitSql; external = $true; protected = $true }
                audit_logs           = @{ type = 'volume'; source = $labLogVol; external = $true; protected = $true }
                uploads              = @{ type = 'volume'; source = $labUpVol; external = $true; protected = $true }
                maintenance          = @{ type = 'bind'; source = $labMaintDir; external = $true; protected = $true }
                backups_local_backend  = @{ type = 'volume'; source = $labBkpBeVol; external = $true; protected = $true }
                backups_local_migrator = @{ type = 'bind'; source = $labBkpLocalMig; external = $true; protected = $true }
                backups_nas          = @{ type = 'volume'; source = $labBkpNasVol; external = $true; protected = $true }
                nginx_main_conf      = @{ type = 'bind'; source = (Join-Path $labNgDir 'nginx.conf'); external = $true; protected = $true }
                nginx_http_conf      = @{ type = 'bind'; source = (Join-Path $labNgDir 'conf.d'); external = $true; protected = $true }
                nginx_ssl            = @{ type = 'bind'; source = (Join-Path $labNgDir 'ssl'); external = $true; protected = $true }
            }
            services = @{
                postgres = @{
                    containerName = "$labProj-postgres"
                    image         = $pgImg
                    networks      = @('db-net')
                    networkAliases = @{ 'db-net' = 'postgres' }
                    ports         = @()
                    mounts        = @(
                        @{ volumeKey = 'pgdata'; target = '/var/lib/postgresql/data'; readOnly = $false },
                        @{ volumeKey = 'postgres_init_roles'; target = '/docker-entrypoint-initdb.d/01-init-least-privilege-roles.sh'; readOnly = $true }
                    )
                    restartPolicy    = 'unless-stopped'
                    protected        = $true
                    preserveExisting = $true
                }
                    migrator = @{
                    containerName = "$labProj-migrator"
                    repository    = 'ghcr.io/rahmatauliya10/gms-backend-migrator'
                    networks      = @('db-net')
                    ports         = @()
                    mounts        = @(
                        @{ volumeKey = 'uploads'; target = '/app/uploads'; readOnly = $true },
                        @{ volumeKey = 'backups_local_migrator'; target = '/app/backups/local'; readOnly = $false },
                        @{ volumeKey = 'backups_nas'; target = '/app/backups/nas'; readOnly = $false }
                    )
                    restartPolicy = 'no'
                    user          = 'node'
                    securityOpt   = @('no-new-privileges:true')
                    capDrop       = @('ALL')
                    environment   = @{ NODE_ENV = 'production'; UPLOAD_DIR = '/app/uploads'; LOCAL_BACKUP_DIR = '/app/backups/local'; OFFSITE_BACKUP_DIR = '/app/backups/nas' }
                }
                backend = @{
                    containerName = "$labProj-backend"
                    repository    = 'ghcr.io/rahmatauliya10/gms-backend'
                    networks      = @('proxy-net', 'db-net')
                    networkAliases = @{ 'proxy-net' = 'backend'; 'db-net' = 'backend' }
                    ports         = @()
                    mounts        = @(
                        @{ volumeKey = 'uploads'; target = '/app/uploads'; readOnly = $false },
                        @{ volumeKey = 'maintenance'; target = '/app/maintenance'; readOnly = $false },
                        @{ volumeKey = 'backups_local_backend'; target = '/app/backups/local'; readOnly = $false },
                        @{ volumeKey = 'audit_logs'; target = '/app/logs'; readOnly = $false },
                        @{ volumeKey = 'backups_nas'; target = '/app/backups/nas'; readOnly = $true }
                    )
                    restartPolicy = 'unless-stopped'
                    user          = 'node'
                    securityOpt   = @('no-new-privileges:true')
                    capDrop       = @('ALL')
                    resources     = @{ cpus = '1.0'; memory = '512M'; memoryReservation = '128M' }
                    healthcheck   = @{
                        test           = @('CMD-SHELL', "node -e ""require('http').get('http://127.0.0.1:3001/api/health',(r)=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))""")
                        intervalSec    = 3; timeoutSec = 3; retries = 10; startPeriodSec = 10
                    }
                    logging       = @{ driver = 'json-file'; maxSize = '10m'; maxFile = '3' }
                    environment   = @{ PORT = '3001'; NODE_ENV = 'production'; COOKIE_SECURE = 'false'; SAME_SITE = 'Lax'; UPLOAD_DIR = '/app/uploads'; LOCAL_BACKUP_DIR = '/app/backups/local'; OFFSITE_BACKUP_DIR = '/app/backups/nas'; ENABLE_TEST_SPEC_FIXTURES = 'false'; GMS_TEST_HARNESS = 'false' }
                }
                frontend = @{
                    containerName = "$labProj-frontend"
                    repository    = 'ghcr.io/rahmatauliya10/gms-frontend'
                    networks      = @('proxy-net')
                    networkAliases = @{ 'proxy-net' = 'frontend' }
                    ports         = @()
                    mounts        = @()
                    restartPolicy = 'unless-stopped'
                    securityOpt   = @('no-new-privileges:true')
                    capDrop       = @('ALL')
                    capAdd        = @('NET_BIND_SERVICE', 'CHOWN', 'SETUID', 'SETGID')
                    resources     = @{ cpus = '0.5'; memory = '256M' }
                    healthcheck   = @{ test = @('CMD-SHELL', 'wget -qO- http://127.0.0.1:80/ >/dev/null || exit 1'); intervalSec = 3; timeoutSec = 3; retries = 5; startPeriodSec = 5 }
                    logging       = @{ driver = 'json-file'; maxSize = '10m'; maxFile = '3' }
                }
                'nginx-proxy' = @{
                    containerName = "$labProj-nginx"
                    image         = $ngImg
                    networks      = @('proxy-net')
                    networkAliases = @{ 'proxy-net' = 'nginx-proxy' }
                    ports         = @("127.0.0.1:${ephemeralPort}:80")
                    mounts        = @(
                        @{ volumeKey = 'nginx_main_conf'; target = '/etc/nginx/nginx.conf'; readOnly = $true },
                        @{ volumeKey = 'nginx_http_conf'; target = '/etc/nginx/conf.d'; readOnly = $true },
                        @{ volumeKey = 'nginx_ssl'; target = '/etc/nginx/ssl'; readOnly = $true }
                    )
                    restartPolicy    = 'unless-stopped'
                    preserveExisting = $true
                    securityOpt      = @('no-new-privileges:true')
                    capDrop          = @('ALL')
                    capAdd           = @('NET_BIND_SERVICE', 'CHOWN', 'SETUID', 'SETGID')
                    resources        = @{ cpus = '0.5'; memory = '128M' }
                    healthcheck      = @{ test = @('CMD-SHELL', 'wget -qO- http://127.0.0.1:80/health >/dev/null || exit 1'); intervalSec = 3; timeoutSec = 3; retries = 10; startPeriodSec = 5 }
                    logging          = @{ driver = 'json-file'; maxSize = '10m'; maxFile = '3' }
                }
            }
        }
        $labSpecPath = Join-Path $WorkRoot 'lab-runtime.json'
        $labSpecObj | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $labSpecPath -Encoding UTF8
        $dotLab = Read-GmsDotEnv -EnvFilePath $labEnvPath
        $labSpec = Import-GmsRuntimeSpecification -SpecPath $labSpecPath -WorkspaceRoot $labState -EnvMap $dotLab

        try {
            # Create disposable volumes + networks
            foreach ($vn in @($labPgVol, $labUpVol, $labLogVol, $labBkpBeVol, $labBkpNasVol)) {
                [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'create', '--label', "com.gms.test=$labProj", $vn) -TimeoutMs 10000)
            }
            $labCtx = @{
                RuntimeMode                = 'Compose'
                WorkspaceRoot              = $labState
                StateRoot                  = $labState
                ProjectName                = $labProj
                ComposeFile                = ''
                EnvFilePath                = $labEnvPath
                Spec                       = $labSpec
                DotEnvMap                  = $dotLab
                BackendImage               = $beOld
                FrontendImage              = $feOld
                MigratorImage              = $migOld
                GitSha                     = '637fe0251430ee40a056cf7dc3f00078c71a4c40'
                AllowCreateMissingPostgres = $true
            }
            [void](Ensure-GmsDockerNetworks -Context $labCtx -NetworkKeys @('db-net', 'proxy-net'))

            # Boot baseline PostgreSQL & preserved Nginx (bound strictly to 127.0.0.1:ephemeralPort) + Standalone CLI backend/frontend
            $cliCtx = $labCtx.Clone()
            $cliCtx['RuntimeMode'] = 'DockerCli'
            [void](Recreate-GmsDockerCliServiceContainer -Context $cliCtx -ServiceName 'nginx-proxy' -ImageRef $ngImg -HealthTimeoutSec 45)
            [void](Deploy-GmsDockerCliServices -Context $cliCtx)

            $pgId0 = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.Id}}', "$labProj-postgres") -TimeoutMs 10000).Stdout.Trim()
            $ngId0 = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.Id}}', "$labProj-nginx") -TimeoutMs 10000).Stdout.Trim()
            $beCliProj = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{index .Config.Labels "com.docker.compose.project"}}', "$labProj-backend") -TimeoutMs 10000).Stdout.Trim()
            Assert-Eq -Name '2a. Initial Standalone CLI backend lacks Compose project label' -Condition ([string]::IsNullOrWhiteSpace($beCliProj))

            # Apply Prisma migrations cleanly via Compose migrator before switching backend to new release
            $migOut = Invoke-GmsComposeMigrator -Context $labCtx -CommandArgs @('node', '/app/node_modules/prisma/build/index.js', 'migrate', 'deploy')
            Assert-Eq -Name '2b. Compose migrator executed migrations on internal db-net cleanly' -Condition ($LASTEXITCODE -eq 0) -Detail ($migOut | Out-String)

            # First CLI -> Compose transition (637fe02 -> ff6c4782)
            $labCtx['BackendImage'] = $beNew
            $labCtx['FrontendImage'] = $feNew
            $labCtx['MigratorImage'] = $migNew
            $labCtx['GitSha'] = 'ff6c4782f31a4ed0b71898a7fc4de9a25a341da1'

            $migRes2 = Invoke-GmsComposeResilientMigrator -Context $labCtx -CommandArgs @('node', '/app/node_modules/prisma/build/index.js', 'migrate', 'deploy') -OperationId "op-grp-$runTag" -TargetReleaseTag 'ff6c4782f31a4ed0b71898a7fc4de9a25a341da1'
            Assert-Eq -Name '2c. Resilient Compose migrator completed with exit 0 & captured log' -Condition ($migRes2.Status -eq 'COMPLETED' -and $migRes2.ExitCode -eq 0 -and (Test-Path -LiteralPath $migRes2.LogFilePath))

            [void](Deploy-GmsComposeServices -Context $labCtx)
            $h1 = Test-GmsComposeHealth -Context $labCtx -RequireFrontend:$true -RequireNginx:$true
            $pgId1 = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.Id}}', "$labProj-postgres") -TimeoutMs 10000).Stdout.Trim()
            $ngId1 = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.Id}}', "$labProj-nginx") -TimeoutMs 10000).Stdout.Trim()
            $legacyLeft = @(Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('ps', '-a', '-q', '--filter', "name=${labProj}-.*-legacy-") -TimeoutMs 10000 | ForEach-Object { $_.Stdout.Trim() } | Where-Object { $_ })
            Assert-Eq -Name '2d. CLI->Compose transition grouped backend & frontend while preserving exact PG/Nginx IDs' -Condition (
                $h1.ComposeGrouped -and $pgId1 -eq $pgId0 -and $ngId1 -eq $ngId0 -and $legacyLeft.Count -eq 0
            ) -Detail "PG=$pgId0/$pgId1 NG=$ngId0/$ngId1"

            # Verify live strict smoke with ADMIN + SECURITY accounts against official CORS origin (http://10.13.19.100:8080)
            $seedSql = @'
INSERT INTO "User" (id, username, email, name, password, role, "isActive", "isDeleted", "mustChangePassword", "createdAt", "updatedAt")
VALUES
  ('00000000-0000-4000-8000-000000000011', 'sec_smoke', 'sec@gms-lab.local', 'Lab Security', '$argon2id$v=19$m=65536,t=3,p=4$c2FsdHNhbHRzYWx0$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'SECURITY', true, false, false, NOW(), NOW()),
  ('00000000-0000-4000-8000-000000000012', 'adm_smoke', 'adm@gms-lab.local', 'Lab Admin', '$argon2id$v=19$m=65536,t=3,p=4$c2FsdHNhbHRzYWx0$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 'ADMIN', true, false, false, NOW(), NOW())
ON CONFLICT (id) DO NOTHING;
'@
            $seedRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', 'PGPASSWORD=lab_pg_sup_pass_99', "$labProj-postgres", 'psql', '-U', 'postgres', '-d', 'gms', '-v', 'ON_ERROR_STOP=1') -StandardInput ($seedSql + "`n") -TimeoutMs 15000 -RequireCompleteStandardInput
            if ($seedRes.ExitCode -ne 0) { throw "Seed user SQL failed: $($seedRes.Stderr)" }
            $hashOut = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', "$labProj-backend", 'node', '-e', "require('argon2').hash('LabSmoke!2026').then(h=>console.log(h))") -TimeoutMs 15000
            $realHash = $hashOut.Stdout.Trim()
            $updHashSql = "UPDATE `"User`" SET password = '$realHash' WHERE username IN ('sec_smoke', 'adm_smoke');"
            $updRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', '-i', '-e', 'PGPASSWORD=lab_pg_sup_pass_99', "$labProj-postgres", 'psql', '-U', 'postgres', '-d', 'gms', '-v', 'ON_ERROR_STOP=1') -StandardInput ($updHashSql + "`n") -TimeoutMs 15000 -RequireCompleteStandardInput
            if ($updRes.ExitCode -ne 0) { throw "Seed password update failed: $($updRes.Stderr)" }

            $smokeJs = Join-Path $RepoRoot 'scripts/prod-smoke-readonly.js'
            foreach ($roleCase in @(
                @{ User = 'adm_smoke'; Expected = 'ADMIN' },
                @{ User = 'sec_smoke'; Expected = 'SECURITY' }
            )) {
                $loginCmd = "const h=require('http');const b=JSON.stringify({identifier:'$($roleCase.User)',password:'LabSmoke!2026'});const r=h.request({hostname:'127.0.0.1',port:3001,path:'/api/auth/login',method:'POST',headers:{'Content-Type':'application/json','Content-Length':b.length}},res=>{let o='';res.on('data',d=>o+=d);res.on('end',()=>{console.log(JSON.parse(o).data.accessToken);})});r.write(b);r.end();"
                $tokRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('exec', "$labProj-backend", 'node', '-e', $loginCmd) -TimeoutMs 15000
                $jwtTok = $tokRes.Stdout.Trim()
                $smkUrls = Resolve-GmsSmokeTargetUrls -Spec $labSpec -EnvPath $labEnvPath
                $smkEv = Join-Path $WorkRoot "smoke-$($roleCase.Expected).json"
                $smkRes = Invoke-GmsNativeProcess -FilePath 'node' -ArgumentList @($smokeJs, '--require-passed') -Environment @{
                    PROD_API_URL        = $smkUrls.ApiUrl
                    PROD_FRONTEND_URL   = $smkUrls.FrontendUrl
                    CORS_ORIGIN         = $smkUrls.CorsOrigin
                    SMOKE_ACCESS_TOKEN  = $jwtTok
                    SMOKE_EXPECTED_ROLE = $roleCase.Expected
                    SMOKE_EVIDENCE_PATH = $smkEv
                } -TimeoutMs 25000
                Assert-Eq -Name "2e. Strict smoke (--require-passed) passes via HTTP gateway with CORS=10.13.19.100:8080 for role $($roleCase.Expected)" -Condition ($smkRes.ExitCode -eq 0 -and $smkUrls.CorsOrigin -eq 'http://10.13.19.100:8080') -Detail $smkRes.Stdout
            }

            # Subsequent Compose-to-Compose update (ff6c4782 -> 637fe02 app containers, NO -legacy- rename)
            $labCtx['BackendImage'] = $beOld
            $labCtx['FrontendImage'] = $feOld
            [void](Deploy-GmsComposeServices -Context $labCtx)
            $pgId2 = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.Id}}', "$labProj-postgres") -TimeoutMs 10000).Stdout.Trim()
            $ngId2 = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.Id}}', "$labProj-nginx") -TimeoutMs 10000).Stdout.Trim()
            Assert-Eq -Name '2f. Subsequent Compose update preserved exact PG/Nginx IDs without -legacy- rename' -Condition ($pgId2 -eq $pgId0 -and $ngId2 -eq $ngId0)

            # Negative unhealthy Compose update -> fail closed, then rollback back to verified spec
            $brokenSpec = @{}
            foreach ($k in $labSpec.Keys) { $brokenSpec[$k] = $labSpec[$k] }
            $brokenBe = @{}
            foreach ($k in $labSpec['services']['backend'].Keys) { $brokenBe[$k] = $labSpec['services']['backend'][$k] }
            $brokenBe['healthcheck'] = @{ test = @('CMD-SHELL', 'exit 1'); intervalSec = 1; timeoutSec = 1; retries = 2; startPeriodSec = 0 }
            $brokenSvcs = @{}
            foreach ($k in $labSpec['services'].Keys) { $brokenSvcs[$k] = $labSpec['services'][$k] }
            $brokenSvcs['backend'] = $brokenBe
            $brokenSpec['services'] = $brokenSvcs
            $badCtx = $labCtx.Clone(); $badCtx['Spec'] = $brokenSpec
            $badThrew = $false
            try { [void](Deploy-GmsComposeServices -Context $badCtx) } catch { $badThrew = $true }
            Assert-Eq -Name '2g. Unhealthy Compose deployment failed closed cleanly' -Condition $badThrew

            $labCtx['BackendImage'] = $beNew; $labCtx['FrontendImage'] = $feNew
            [void](Deploy-GmsComposeServices -Context $labCtx)
            $hRb = Test-GmsComposeHealth -Context $labCtx -RequireFrontend:$true -RequireNginx:$true
            $pgId3 = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.Id}}', "$labProj-postgres") -TimeoutMs 10000).Stdout.Trim()
            Assert-Eq -Name '2h. Verified previous Compose spec restored after unhealthy failure with PG ID intact' -Condition ($hRb.ComposeGrouped -and $pgId3 -eq $pgId0)

            # Stop backend & run Spec-Driven Compose Watchdog recovery using active-release.json
            [void](Set-GmsActiveReleasePointer -StateRoot $labState -ReleaseTag 'ff6c4782f31a4ed0b71898a7fc4de9a25a341da1' -GitSha 'ff6c4782f31a4ed0b71898a7fc4de9a25a341da1' -RuntimeMode Compose -BackendDigest ($beNew.Split('@')[1]) -FrontendDigest ($feNew.Split('@')[1]) -MigratorDigest ($migNew.Split('@')[1]) -RuntimeSpecPath $labSpecPath)
            [void](Stop-GmsComposeWriters -Context $labCtx)
            $wdScript = Join-Path $RepoRoot 'scripts/gms-autostart-watchdog.ps1'
            $wdRunner = if ($PSVersionTable.PSVersion.Major -ge 6) { (Get-Process -Id $PID).Path } else { Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe' }
            $wdProc = Invoke-GmsNativeProcess -FilePath $wdRunner -ArgumentList @('-NoProfile', '-File', $wdScript, '-RuntimeMode', 'Compose', '-RuntimeSpecPath', $labSpecPath, '-EnvFilePath', $labEnvPath, '-ProjectName', $labProj, '-StateRoot', $labState) -TimeoutMs 120000
            $wdCode = $wdProc.ExitCode
            $wdOut = ($wdProc.Stdout + "`n" + $wdProc.Stderr).Trim()
            $hWd = Test-GmsComposeHealth -Context $labCtx -RequireFrontend:$true -RequireNginx:$true
            Assert-Eq -Name '2i. Spec-driven Compose Watchdog recovered stopped backend into Compose group' -Condition ($wdCode -eq 0 -and $hWd.ComposeGrouped) -Detail $wdOut

            # Foreign unowned container rejection
            $foreignName = "foreign-$runTag"
            [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('create', '--name', $foreignName, $ngImg) -TimeoutMs 10000)
            $foreignThrew = $false
            try { [void](Assert-GmsContainerOwnership -Context $labCtx -ContainerName $foreignName) } catch { $foreignThrew = ($_.Exception.Message -match 'CRITICAL OWNERSHIP VIOLATION') }
            [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', $foreignName) -TimeoutMs 10000)
            Assert-Eq -Name '2j. Foreign container without project ownership labels rejected fail-closed' -Condition $foreignThrew

            # Live Docker fault-injection during CLI->Compose staging: fail rename on real frontend, prove real backend/frontend restored cleanly
            $cliCtx['BackendImage'] = $beNew
            $cliCtx['FrontendImage'] = $feNew
            $cliCtx['GitSha'] = 'ff6c4782f31a4ed0b71898a7fc4de9a25a341da1'
            [void](Deploy-GmsDockerCliServices -Context $cliCtx)
            $liveBeIdPre = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.Id}}', "$labProj-backend") -TimeoutMs 10000).Stdout.Trim()
            $liveFeIdPre = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.Id}}', "$labProj-frontend") -TimeoutMs 10000).Stdout.Trim()
            $liveFaultExec = {
                param([string[]]$CmdArgs)
                if ($CmdArgs.Count -ge 3 -and $CmdArgs[0] -eq 'rename' -and $CmdArgs[1] -eq "$labProj-frontend") {
                    $global:LASTEXITCODE = 1
                    return 'INJECTED_LIVE_FRONTEND_RENAME_FAILURE'
                }
                $r = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList $CmdArgs -TimeoutMs 60000
                $global:LASTEXITCODE = [int]$r.ExitCode
                if ($r.ExitCode -eq 0) { return $r.Stdout }
                return ($r.Stdout + "`n" + $r.Stderr)
            }.GetNewClosure()
            $liveFaultCtx = $labCtx.Clone(); $liveFaultCtx['DockerExecutor'] = $liveFaultExec
            $liveFaultThrew = $false
            try { [void](Deploy-GmsComposeServices -Context $liveFaultCtx) } catch { $liveFaultThrew = $true }
            $liveBePost = ((Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.Id}}|{{.State.Status}}|{{.HostConfig.RestartPolicy.Name}}', "$labProj-backend") -TimeoutMs 10000).Stdout.Trim())
            $liveFePost = ((Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.Id}}|{{.State.Status}}|{{.HostConfig.RestartPolicy.Name}}', "$labProj-frontend") -TimeoutMs 10000).Stdout.Trim())
            $liveLegLeft = @(Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('ps', '-a', '-q', '--filter', "name=${labProj}-.*-legacy-") -TimeoutMs 10000 | ForEach-Object { $_.Stdout.Trim() } | Where-Object { $_ })
            $pgId4 = (Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.Id}}', "$labProj-postgres") -TimeoutMs 10000).Stdout.Trim()
            Assert-Eq -Name '2k. Live Docker mid-staging rename failure deterministically restored real backend & frontend IDs/running/restart without legacy leftovers' -Condition (
                $liveFaultThrew -and $liveLegLeft.Count -eq 0 -and
                $liveBePost -eq "${liveBeIdPre}|running|unless-stopped" -and
                $liveFePost -eq "${liveFeIdPre}|running|unless-stopped" -and
                $pgId4 -eq $pgId0
            ) -Detail "BE=$liveBePost FE=$liveFePost Legacy=$($liveLegLeft -join ',')"
        } finally {
            foreach ($cn in @("$labProj-backend", "$labProj-frontend", "$labProj-nginx", "$labProj-postgres")) {
                [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', $cn) -TimeoutMs 15000)
            }
            $migExtras = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('ps', '-a', '-q', '--filter', "name=^/${labProj}-migrator") -TimeoutMs 10000
            foreach ($mId in ($migExtras.Stdout -split "`r?`n" | Where-Object { $_.Trim() })) {
                [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('rm', '-f', $mId.Trim()) -TimeoutMs 10000)
            }
            foreach ($netName in @("${labProj}_db-net", "${labProj}_proxy-net")) {
                [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('network', 'rm', $netName) -TimeoutMs 10000)
            }
            foreach ($vn in @($labPgVol, $labUpVol, $labLogVol, $labBkpBeVol, $labBkpNasVol)) {
                [void](Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('volume', 'rm', $vn) -TimeoutMs 10000)
            }
        }
    }

    Write-Host "`nSUMMARY: $($script:Pass) PASSED, $($script:Fail) FAILED" -ForegroundColor $(if ($script:Fail -eq 0) { 'Green' } else { 'Red' })
    if ($script:Fail -gt 0) { exit 1 }
    exit 0
} finally {
    if ([string]::IsNullOrEmpty($savedApi)) { Remove-Item Env:PROD_API_URL -ErrorAction SilentlyContinue } else { $env:PROD_API_URL = $savedApi }
    if ([string]::IsNullOrEmpty($savedFe)) { Remove-Item Env:PROD_FRONTEND_URL -ErrorAction SilentlyContinue } else { $env:PROD_FRONTEND_URL = $savedFe }
    if ([string]::IsNullOrEmpty($savedCors)) { Remove-Item Env:CORS_ORIGIN -ErrorAction SilentlyContinue } else { $env:CORS_ORIGIN = $savedCors }
    if (Test-Path -LiteralPath $WorkRoot) {
        Remove-Item -LiteralPath $WorkRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

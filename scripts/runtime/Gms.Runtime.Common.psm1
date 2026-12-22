# ==============================================================================
# GMS Dual-Runtime Common Module (PS 5.1 & PowerShell 7+ Compatible)
# ==============================================================================
# Provides declarative runtime specification validation, explicit adapter
# selection (fail-closed, zero silent fallback), shared deployment locks,
# secret-sanitized ACL-restricted rollback snapshots, crash-recovery ledgers,
# protected volume/postgres validation, and preflight/plan helpers.
# ==============================================================================

Set-StrictMode -Version Latest

function Test-GmsIsWindows {
    if ($PSVersionTable.PSEdition -eq 'Desktop') { return $true }
    if ($env:OS -and $env:OS -match 'Windows') { return $true }
    if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT) { return $true }
    return $false
}

function Get-GmsFirstJsonItem {
    param([Parameter(Mandatory = $false)][string]$JsonText = '')
    if ([string]::IsNullOrWhiteSpace($JsonText)) { return $null }
    $parsed = $JsonText | ConvertFrom-Json
    while ($parsed -is [System.Array]) {
        if ($parsed.Length -eq 0) { return $null }
        $parsed = $parsed[0]
    }
    return $parsed
}

function ConvertTo-GmsRedactedDiagnostic {
    param([Parameter(Mandatory = $false)][string]$Text = '')
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $out = $Text
    $out = [regex]::Replace($out, '(?i)(PGPASSWORD=)([^\s"'';]+)', '$1***REDACTED***')
    $out = [regex]::Replace($out, '(?i)((?:POSTGRES|GMS_[A-Z0-9_]+|SMOKE_OPERATOR)_PASSWORD=)([^\s"'';]+)', '$1***REDACTED***')
    $out = [regex]::Replace($out, '(?i)(JWT_[A-Z0-9_]*SECRET=|BACKUP_SIGNATURE_SECRET=|SMOKE_ACCESS_TOKEN=)([^\s"'';]+)', '$1***REDACTED***')
    $out = [regex]::Replace($out, '(?i)(postgres(?:ql)?://[^:\s/@]+:)([^@\s]+)(@)', '$1***REDACTED***$3')
    $out = [regex]::Replace($out, '(?i)(Bearer\s+)([A-Za-z0-9\-_\.=]+)', '$1***REDACTED***')
    $out = [regex]::Replace($out, '(?i)("?(?:accessToken|refreshToken|password|passwordHash|jwtSecret)"?\s*[:=]\s*)"[^"]*"', '$1"***REDACTED***"')
    return $out
}

function Resolve-GmsNodeBinary {
    param([Parameter(Mandatory = $false)][string]$PreferredPath = '')
    $cand = if (-not [string]::IsNullOrWhiteSpace($PreferredPath)) { $PreferredPath } else { 'node' }
    if (Test-Path -LiteralPath $cand -PathType Leaf) {
        return [System.IO.Path]::GetFullPath($cand)
    }
    $cmd = Get-Command -Name $cand -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd -or [string]::IsNullOrWhiteSpace($cmd.Source)) {
        throw "CRITICAL PRE-MUTATION TOOLCHAIN FAILURE: Host Node.js ('$cand') is missing or unreachable on PATH. Verification requires Node.js before any container or database mutation."
    }
    return [string]$cmd.Source
}

function Assert-GmsSmokeToolchainReady {
    param(
        [Parameter(Mandatory = $true)][string]$SmokeScriptPath,
        [Parameter(Mandatory = $false)][string]$NodeBinaryPath = ''
    )
    $resolvedNode = Resolve-GmsNodeBinary -PreferredPath $NodeBinaryPath
    $verRes = Invoke-GmsNativeProcess -FilePath $resolvedNode -ArgumentList @('-v') -TimeoutMs 10000
    if ($verRes.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($verRes.Stdout)) {
        throw "CRITICAL PRE-MUTATION TOOLCHAIN FAILURE: Node.js binary '$resolvedNode' failed version check (Exit=$($verRes.ExitCode)): $(ConvertTo-GmsRedactedDiagnostic -Text $verRes.Stderr)"
    }
    if (-not (Test-Path -LiteralPath $SmokeScriptPath -PathType Leaf)) {
        throw "CRITICAL PRE-MUTATION TOOLCHAIN FAILURE: Required smoke verification script '$SmokeScriptPath' is missing."
    }
    $syntaxRes = Invoke-GmsNativeProcess -FilePath $resolvedNode -ArgumentList @('--check', $SmokeScriptPath) -TimeoutMs 15000
    if ($syntaxRes.ExitCode -ne 0) {
        throw "CRITICAL PRE-MUTATION TOOLCHAIN FAILURE: Smoke script syntax verification failed (Exit=$($syntaxRes.ExitCode)): $(ConvertTo-GmsRedactedDiagnostic -Text $syntaxRes.Stderr)"
    }
    return [PSCustomObject]@{
        NodeBinary = $resolvedNode
        NodeVersion = $verRes.Stdout.Trim()
        SmokeScriptPath = $SmokeScriptPath
    }
}

function Decode-GmsBase64UrlToUtf8 {
    param([Parameter(Mandatory = $true)][string]$Segment)
    $padded = $Segment.Replace('-', '+').Replace('_', '/')
    $mod = $padded.Length % 4
    if ($mod -eq 2) { $padded += '==' }
    elseif ($mod -eq 3) { $padded += '=' }
    elseif ($mod -eq 1) { throw 'Invalid base64url segment length' }
    $bytes = [System.Convert]::FromBase64String($padded)
    return [System.Text.Encoding]::UTF8.GetString($bytes)
}

function Test-GmsJwtTokenStructure {
    param(
        [Parameter(Mandatory = $false)][string]$Token = '',
        [Parameter(Mandatory = $false)][int]$MinRemainingSeconds = 60
    )
    if ([string]::IsNullOrWhiteSpace($Token)) {
        return [PSCustomObject]@{ Valid = $false; Reason = 'Token is empty'; Role = ''; ExpiresAtUtc = '' }
    }
    $trimmed = $Token.Trim()
    if ($trimmed -notmatch '^[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+$') {
        return [PSCustomObject]@{ Valid = $false; Reason = 'Token is not a valid 3-segment compact JWS'; Role = ''; ExpiresAtUtc = '' }
    }
    $parts = $trimmed.Split('.')
    try {
        $hdr = (Decode-GmsBase64UrlToUtf8 -Segment $parts[0]) | ConvertFrom-Json
        $pay = (Decode-GmsBase64UrlToUtf8 -Segment $parts[1]) | ConvertFrom-Json
    } catch {
        return [PSCustomObject]@{ Valid = $false; Reason = "Malformed JWT JSON segment: $($_.Exception.Message)"; Role = ''; ExpiresAtUtc = '' }
    }
    if (-not $hdr -or -not $hdr.PSObject.Properties['alg'] -or [string]::IsNullOrWhiteSpace([string]$hdr.alg)) {
        return [PSCustomObject]@{ Valid = $false; Reason = 'JWT header missing alg'; Role = ''; ExpiresAtUtc = '' }
    }
    if ([string]$hdr.alg -eq 'none') {
        return [PSCustomObject]@{ Valid = $false; Reason = 'Unsecured JWT alg=none rejected'; Role = ''; ExpiresAtUtc = '' }
    }
    $sub = if ($pay.PSObject.Properties['sub']) { [string]$pay.sub } else { '' }
    $role = if ($pay.PSObject.Properties['role']) { [string]$pay.role } else { '' }
    if ([string]::IsNullOrWhiteSpace($sub) -or [string]::IsNullOrWhiteSpace($role)) {
        return [PSCustomObject]@{ Valid = $false; Reason = 'JWT payload missing mandatory sub or role claim'; Role = $role; ExpiresAtUtc = '' }
    }
    if (-not $pay.PSObject.Properties['exp']) {
        return [PSCustomObject]@{ Valid = $false; Reason = 'JWT payload missing mandatory exp claim'; Role = $role; ExpiresAtUtc = '' }
    }
    [long]$expSec = 0
    if (-not [long]::TryParse([string]$pay.exp, [ref]$expSec)) {
        return [PSCustomObject]@{ Valid = $false; Reason = 'JWT exp claim is not a valid epoch timestamp'; Role = $role; ExpiresAtUtc = '' }
    }
    $expUtc = [System.DateTimeOffset]::FromUnixTimeSeconds($expSec).UtcDateTime
    $minCutoff = (Get-Date).ToUniversalTime().AddSeconds($MinRemainingSeconds)
    if ($expUtc -le $minCutoff) {
        return [PSCustomObject]@{ Valid = $false; Reason = "JWT token expired or expires within ${MinRemainingSeconds}s (exp=$($expUtc.ToString('o')))"; Role = $role; ExpiresAtUtc = $expUtc.ToString('o') }
    }
    return [PSCustomObject]@{
        Valid        = $true
        Reason       = ''
        Role         = $role
        ExpiresAtUtc = $expUtc.ToString('o')
    }
}

function Assert-GmsSmokeAuthReadiness {
    param(
        [Parameter(Mandatory = $false)][string]$SmokeAccessToken = '',
        [Parameter(Mandatory = $false)][bool]$AllowRecoveryAuthBootstrap = $false,
        [Parameter(Mandatory = $false)][string]$SmokeOperatorUser = '',
        [Parameter(Mandatory = $false)][string]$SmokeOperatorPassword = '',
        [Parameter(Mandatory = $false)][bool]$IsRollbackOrRecover = $false,
        [Parameter(Mandatory = $false)][string]$PreviousBackendImageRef = '',
        [Parameter(Mandatory = $false)][string]$DbContainer = '',
        [Parameter(Mandatory = $false)][string]$EnvFilePath = '',
        [Parameter(Mandatory = $false)][string]$DockerBinary = 'docker',
        [Parameter(Mandatory = $false)][int]$MinTokenTtlSeconds = 60
    )

    if (-not [string]::IsNullOrWhiteSpace($SmokeAccessToken)) {
        $tok = Test-GmsJwtTokenStructure -Token $SmokeAccessToken -MinRemainingSeconds $MinTokenTtlSeconds
        if (-not $tok.Valid) {
            throw "CRITICAL PRE-MUTATION AUTH FAILURE: Provided SMOKE_ACCESS_TOKEN is invalid or expired ($($tok.Reason)). Zero database or container mutations executed."
        }
        return [PSCustomObject]@{
            Mode         = 'ProvidedToken'
            Role         = $tok.Role
            ExpiresAtUtc = $tok.ExpiresAtUtc
        }
    }

    if (-not $IsRollbackOrRecover) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: SMOKE_ACCESS_TOKEN is unavailable for strict pre-mutation readiness verification. Zero database or container mutations executed."
    }
    if (-not $AllowRecoveryAuthBootstrap) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: SMOKE_ACCESS_TOKEN is unavailable and recovery authentication bootstrap is not explicitly authorized (-AllowRecoveryAuthBootstrap). Zero database or container mutations executed."
    }
    if ([string]::IsNullOrWhiteSpace($SmokeOperatorUser) -or [string]::IsNullOrWhiteSpace($SmokeOperatorPassword)) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Authorized recovery smoke bootstrap requires explicit non-empty SMOKE_OPERATOR_USER and SMOKE_OPERATOR_PASSWORD. Zero database or container mutations executed."
    }
    if ([string]::IsNullOrWhiteSpace($PreviousBackendImageRef)) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Immutable previous backend image reference is missing for recovery auth bootstrap. Zero database mutations executed."
    }

    $imgCheck = Invoke-GmsNativeProcess -FilePath $DockerBinary -ArgumentList @('image', 'inspect', '--format', '{{.Id}}', $PreviousBackendImageRef) -TimeoutMs 15000
    if ($imgCheck.ExitCode -ne 0 -or $imgCheck.Stdout.Trim() -notmatch '^sha256:[a-fA-F0-9]{64}$') {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Previous stable backend image '$PreviousBackendImageRef' is missing or unverified locally. Zero database mutations executed."
    }

    [string]$verifiedRole = ''
    if ([string]::IsNullOrWhiteSpace($DbContainer)) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Target database container is required."
    }
    $envMap = Read-GmsDotEnv -EnvFilePath $EnvFilePath
    $pgDb = if ($envMap.Contains('POSTGRES_DB') -and -not [string]::IsNullOrWhiteSpace([string]$envMap['POSTGRES_DB'])) { [string]$envMap['POSTGRES_DB'] } else { 'gms' }
    $pgUser = if ($envMap.Contains('POSTGRES_USER') -and -not [string]::IsNullOrWhiteSpace([string]$envMap['POSTGRES_USER'])) { [string]$envMap['POSTGRES_USER'] } else { 'postgres' }
    $pgPass = if ($envMap.Contains('POSTGRES_PASSWORD')) { [string]$envMap['POSTGRES_PASSWORD'] } else { '' }

    $identB64 = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($SmokeOperatorUser.Trim()))
    $userSql = @"
SELECT u.id || '|' || u.role::text || '|' || u."isActive"::text || '|' || u."mustChangePassword"::text || '|' || COALESCE((u."temporaryPasswordExpiresAt" < (now() AT TIME ZONE 'UTC')), false)::text || '|' || u."password" || '|' || COALESCE((SELECT COUNT(*) FROM "ActivityLog" a WHERE a."userId" = u.id AND a.action = 'LOGIN_FAILED' AND a."createdAt" >= (NOW() AT TIME ZONE 'UTC') - INTERVAL '15 minutes'), 0)::text
FROM "User" u
WHERE u."isDeleted" = false
  AND (LOWER(u.email) = LOWER(convert_from(decode('$identB64', 'base64'), 'UTF8')) OR LOWER(u.username) = LOWER(convert_from(decode('$identB64', 'base64'), 'UTF8')))
LIMIT 2;
"@
    $qEnv = @{}
    if (-not [string]::IsNullOrWhiteSpace($pgPass)) { $qEnv['PGPASSWORD'] = $pgPass }
    $qRes = Invoke-GmsNativeProcess -FilePath $DockerBinary -ArgumentList @('exec', '-i', '-e', 'PGPASSWORD', $DbContainer, 'psql', '-X', '-t', '-A', '-U', $pgUser, '-d', $pgDb, '-v', 'ON_ERROR_STOP=1') -Environment $qEnv -StandardInput ($userSql + "`n") -TimeoutMs 15000 -RequireCompleteStandardInput
    if ($qRes.ExitCode -ne 0) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Failed read-only pre-check of smoke operator user in database '$DbContainer' (psql exit $($qRes.ExitCode))."
    }
    $rowLine = @($qRes.Stdout -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($rowLine.Count -eq 0 -or [string]::IsNullOrWhiteSpace($rowLine[0])) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Smoke operator account '$($SmokeOperatorUser.Trim())' was not found (or is deleted) in live database '$DbContainer'. Zero database mutations executed."
    }
    $cols = $rowLine[0].Split('|')
    if ($rowLine.Count -ne 1 -or $cols.Count -ne 7) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Unexpected User lookup response shape from database '$DbContainer'."
    }
    $verifiedRole = $cols[1].Trim()
    if ($verifiedRole -notin @('ADMIN', 'SECURITY', 'WAREHOUSE', 'QC')) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Unsupported smoke operator role '$verifiedRole'."
    }
    $isActive = ($cols[2].Trim() -in @('true', 't', '1'))
    $mustChange = ($cols[3].Trim() -in @('true', 't', '1'))
    $expired = $cols[4].Trim()
    $pwHash = $cols[5].Trim()
    [int]$failedAttempts = 0
    if (-not [int]::TryParse($cols[6].Trim(), [ref]$failedAttempts) -or $failedAttempts -lt 0 -or
        $expired -notin @('true','false') -or $cols[3].Trim() -notin @('true','false')) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Invalid account status response."
    }

    if (-not $isActive) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Smoke operator account '$($SmokeOperatorUser.Trim())' is INACTIVE. Zero database mutations executed."
    }
    if ($failedAttempts -ge 5) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Smoke operator account '$($SmokeOperatorUser.Trim())' is locked out ($failedAttempts failed login attempts in last 15m). Zero database mutations executed."
    }
    if ($mustChange -and $expired -eq 'true') {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Smoke operator temporary password has expired."
    }
    if ($mustChange) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Smoke operator account '$($SmokeOperatorUser.Trim())' requires password change (mustChangePassword=true), which blocks GET /api/transactions/active with HTTP 403 PASSWORD_CHANGE_REQUIRED."
    }
    if ($verifiedRole -in @('WAREHOUSE', 'QC')) {
        $scopeSql = "SELECT CASE WHEN to_regclass('public.`"UserWarehouseAccess`"') IS NULL THEN -1 ELSE (SELECT COUNT(*) FROM `"UserWarehouseAccess`" uwa JOIN `"User`" u ON u.id = uwa.`"userId`" WHERE u.`"isDeleted`" = false AND (LOWER(u.email) = LOWER(convert_from(decode('$identB64', 'base64'), 'UTF8')) OR LOWER(u.username) = LOWER(convert_from(decode('$identB64', 'base64'), 'UTF8')))) END;"
        $scopeRes = Invoke-GmsNativeProcess -FilePath $DockerBinary -ArgumentList @('exec', '-i', '-e', 'PGPASSWORD', $DbContainer, 'psql', '-X', '-t', '-A', '-U', $pgUser, '-d', $pgDb, '-v', 'ON_ERROR_STOP=1') -Environment $qEnv -StandardInput ($scopeSql + "`n") -TimeoutMs 15000 -RequireCompleteStandardInput
        if ($scopeRes.ExitCode -ne 0) {
            throw "CRITICAL PRE-MUTATION AUTH FAILURE: Failed checking UserWarehouseAccess scope for $verifiedRole operator (psql exit $($scopeRes.ExitCode))."
        }
        [int]$scopeCount = -1
        if (-not [int]::TryParse($scopeRes.Stdout.Trim(), [ref]$scopeCount) -or $scopeCount -eq 0) {
            throw "CRITICAL PRE-MUTATION AUTH FAILURE: $verifiedRole smoke operator '$($SmokeOperatorUser.Trim())' has no assigned UserWarehouseAccess process scope and would fail GET /api/transactions/active (403/500)."
        }
    }
    if ($verifiedRole -ceq 'ADMIN') {
        Write-Warning "Smoke operator '$($SmokeOperatorUser.Trim())' has role ADMIN (over-privileged for read-only smoke verification; least-privilege SECURITY or scoped WAREHOUSE/QC is recommended)."
    }

    if ([string]::IsNullOrWhiteSpace($pwHash)) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Smoke operator has no usable password hash."
    }
    $verifyJs = "let d='';process.stdin.setEncoding('utf8');process.stdin.on('data',c=>d+=c);process.stdin.on('end',async()=>{try{const {h,p}=JSON.parse(d);const a=require('argon2');const ok=await a.verify(h,p);process.exit(ok?0:11);}catch(e){process.stderr.write(e&&e.code?String(e.code):'ARGON2_ERR');process.exit(12);}});"
    $verifyPayload = (@{ h = $pwHash; p = $SmokeOperatorPassword } | ConvertTo-Json -Compress) + "`n"
    $argonRes = Invoke-GmsNativeProcess -FilePath $DockerBinary -ArgumentList @('run', '--rm', '--pull=never', '-i', '--network', 'none', '--entrypoint', 'node', $PreviousBackendImageRef, '-e', $verifyJs) -StandardInput $verifyPayload -TimeoutMs 30000 -RequireCompleteStandardInput
    if ($argonRes.ExitCode -eq 11) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Smoke operator password failed read-only Argon2 verification before live DB mutation. Zero database mutations executed."
    } elseif ($argonRes.ExitCode -ne 0) {
        throw "CRITICAL PRE-MUTATION AUTH FAILURE: Read-only password verifier exited $($argonRes.ExitCode). Zero database mutations executed."
    }

    return [PSCustomObject]@{
        Mode         = 'AuthorizedRecoveryBootstrap'
        Role         = $verifiedRole
        ExpiresAtUtc = ''
    }
}

function Format-GmsWin32ProcessArgument {
    param([Parameter(Mandatory = $false)][string]$Value = '')
    if ($null -eq $Value) { return '""' }
    if ($Value.Length -eq 0) { return '""' }
    if ($Value -notmatch '[\s"\x09]') { return $Value }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $bsCount = 0
    for ($i = 0; $i -lt $Value.Length; $i++) {
        $ch = $Value[$i]
        if ($ch -eq '\') {
            $bsCount++
        } elseif ($ch -eq '"') {
            [void]$sb.Append('\', ($bsCount * 2) + 1)
            [void]$sb.Append('"')
            $bsCount = 0
        } else {
            if ($bsCount -gt 0) {
                [void]$sb.Append('\', $bsCount)
                $bsCount = 0
            }
            [void]$sb.Append($ch)
        }
    }
    if ($bsCount -gt 0) {
        [void]$sb.Append('\', ($bsCount * 2))
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-GmsNativeProcess {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $false)][string[]]$ArgumentList = @(),
        [Parameter(Mandatory = $false)][string]$StandardInput = $null,
        [Parameter(Mandatory = $false)][string]$WorkingDirectory = '',
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$Environment = $null,
        [Parameter(Mandatory = $false)][int]$TimeoutMs = 0,
        [Parameter(Mandatory = $false)][int]$StreamDrainTimeoutMs = 5000,
        [Parameter(Mandatory = $false)][switch]$RequireCompleteStandardInput
    )

    $resolvedBin = $FilePath
    if (-not (Test-Path -LiteralPath $resolvedBin -PathType Leaf)) {
        $cmdObj = Get-Command -Name $FilePath -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $cmdObj) {
            $cmdObj = Get-Command -Name $FilePath -ErrorAction SilentlyContinue | Select-Object -First 1
        }
        if (-not $cmdObj -or [string]::IsNullOrWhiteSpace($cmdObj.Source)) {
            throw "Native executable not found: '$FilePath'."
        }
        $resolvedBin = $cmdObj.Source
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $resolvedBin
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = ($PSBoundParameters.ContainsKey('StandardInput') -and $null -ne $StandardInput)
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) {
        $psi.WorkingDirectory = $WorkingDirectory
    }

    $cleanArgs = @()
    if ($null -ne $ArgumentList) {
        $cleanArgs = @($ArgumentList | ForEach-Object { [string]$_ })
    }

    if ($PSVersionTable.PSVersion.Major -ge 6 -and $psi.PSObject.Properties['ArgumentList']) {
        foreach ($a in $cleanArgs) {
            [void]$psi.ArgumentList.Add($a)
        }
    } else {
        $quotedArgs = @($cleanArgs | ForEach-Object { Format-GmsWin32ProcessArgument -Value $_ })
        $psi.Arguments = ($quotedArgs -join ' ')
    }

    if ($Environment) {
        foreach ($ek in $Environment.Keys) {
            $psi.EnvironmentVariables[[string]$ek] = [string]$Environment[$ek]
        }
    }

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $timedOut = $false
    $stdinMemStream = $null
    $stdinTask = $null
    $stdinWriteError = ''
    try {
        if (-not $proc.Start()) {
            throw "Failed starting native executable '$resolvedBin'."
        }

        # Start async stdout/stderr draining BEFORE writing StandardInput to prevent
        # pipe-buffer deadlocks on large stdin with concurrent stdout/stderr output.
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()

        $stdinClosed = (-not $psi.RedirectStandardInput)
        $stdinDeliveredCompletely = (-not $psi.RedirectStandardInput)
        if ($psi.RedirectStandardInput) {
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $stdinBytes = $utf8NoBom.GetBytes($StandardInput)
            if ($stdinBytes.Length -eq 0) {
                try { $proc.StandardInput.BaseStream.Flush() } catch {}
                try { $proc.StandardInput.Close() } catch {}
                $stdinClosed = $true
                $stdinDeliveredCompletely = $true
            } else {
                $stdinMemStream = New-Object System.IO.MemoryStream(, $stdinBytes)
                $stdinTask = $stdinMemStream.CopyToAsync($proc.StandardInput.BaseStream)
            }
        }

        $hasTimeout = ($TimeoutMs -gt 0)
        $deadline = if ($hasTimeout) { [DateTime]::UtcNow.AddMilliseconds($TimeoutMs) } else { [DateTime]::MaxValue }
        while ($true) {
            if (-not $stdinClosed -and $stdinTask -and $stdinTask.IsCompleted) {
                if ($stdinTask.IsFaulted) {
                    $stdinWriteError = if ($stdinTask.Exception) { ($stdinTask.Exception.InnerExceptions | ForEach-Object { $_.Message }) -join '; ' } else { 'StandardInput async write faulted' }
                } elseif ($stdinTask.IsCanceled) {
                    $stdinWriteError = 'StandardInput async write was canceled'
                } else {
                    try {
                        $proc.StandardInput.BaseStream.Flush()
                        $stdinDeliveredCompletely = $true
                    } catch {
                        $stdinWriteError = $_.Exception.Message
                    }
                }
                try { $proc.StandardInput.Close() } catch {}
                $stdinClosed = $true
            }

            $sliceMs = if (-not $stdinClosed) { 25 } else { 250 }
            if ($hasTimeout) {
                $remMs = [int][Math]::Max(1, ($deadline - [DateTime]::UtcNow).TotalMilliseconds)
                $sliceMs = [Math]::Min($sliceMs, $remMs)
            }

            if ($proc.WaitForExit($sliceMs)) {
                $proc.WaitForExit()
                break
            }

            if ($hasTimeout -and ([DateTime]::UtcNow -ge $deadline)) {
                $timedOut = $true
                try {
                    if ($PSVersionTable.PSVersion.Major -ge 6) {
                        $proc.Kill($true)
                    } else {
                        $proc.Kill()
                        if (Test-GmsIsWindows) {
                            $tkPsi = New-Object System.Diagnostics.ProcessStartInfo
                            $tkPsi.FileName = 'taskkill.exe'
                            $tkPsi.Arguments = "/PID $($proc.Id) /T /F"
                            $tkPsi.UseShellExecute = $false
                            $tkPsi.CreateNoWindow = $true
                            $tkPsi.RedirectStandardOutput = $true
                            $tkPsi.RedirectStandardError = $true
                            $tkProc = [System.Diagnostics.Process]::Start($tkPsi)
                            if ($tkProc) {
                                [void]$tkProc.WaitForExit(3000)
                                $tkProc.Dispose()
                            }
                        }
                    }
                } catch {}
                try { [void]$proc.WaitForExit(3000) } catch {}
                break
            }
        }

        if (-not $stdinClosed) {
            try { $proc.StandardInput.Close() } catch {}
            if ($stdinTask -and (-not $stdinTask.IsCompleted)) {
                try { [void]$stdinTask.Wait(1000) } catch {}
            }
            if ($stdinTask -and $stdinTask.IsFaulted -and [string]::IsNullOrEmpty($stdinWriteError)) {
                $stdinWriteError = if ($stdinTask.Exception) { ($stdinTask.Exception.InnerExceptions | ForEach-Object { $_.Message }) -join '; ' } else { 'StandardInput async write faulted' }
            } elseif (-not $timedOut -and [string]::IsNullOrEmpty($stdinWriteError)) {
                $stdinWriteError = 'StandardInput delivery did not complete before process exited'
            }
            $stdinClosed = $true
        }

        $drainMs = if ($StreamDrainTimeoutMs -gt 0) { $StreamDrainTimeoutMs } else { 5000 }
        $stdoutText = ''
        $stderrText = ''
        $streamErrors = [System.Collections.Generic.List[string]]::new()

        $stdoutDone = $false
        try {
            $stdoutDone = $stdoutTask.Wait($drainMs)
        } catch {
            $streamErrors.Add("stdout read failed: $($_.Exception.Message)")
        }
        if ($stdoutTask.IsFaulted) {
            $msg = if ($stdoutTask.Exception) { ($stdoutTask.Exception.InnerExceptions | ForEach-Object { $_.Message }) -join '; ' } else { 'unknown stdout read fault' }
            $streamErrors.Add("stdout read faulted: $msg")
        } elseif ($stdoutTask.IsCanceled) {
            $streamErrors.Add('stdout read canceled')
        } elseif (-not $stdoutDone) {
            $streamErrors.Add("stdout read timed out after ${drainMs}ms waiting for EOF")
        } else {
            $stdoutText = [string]$stdoutTask.Result
        }

        $stderrDone = $false
        try {
            $stderrDone = $stderrTask.Wait($drainMs)
        } catch {
            $streamErrors.Add("stderr read failed: $($_.Exception.Message)")
        }
        if ($stderrTask.IsFaulted) {
            $msg = if ($stderrTask.Exception) { ($stderrTask.Exception.InnerExceptions | ForEach-Object { $_.Message }) -join '; ' } else { 'unknown stderr read fault' }
            $streamErrors.Add("stderr read faulted: $msg")
        } elseif ($stderrTask.IsCanceled) {
            $streamErrors.Add('stderr read canceled')
        } elseif (-not $stderrDone) {
            $streamErrors.Add("stderr read timed out after ${drainMs}ms waiting for EOF")
        } else {
            $stderrText = [string]$stderrTask.Result
        }

        $safeStreamErr = (ConvertTo-GmsRedactedDiagnostic -Text ($streamErrors -join '; ')).Trim()
        $safeStdinErr = (ConvertTo-GmsRedactedDiagnostic -Text $stdinWriteError).Trim()
        if ((-not $timedOut) -and ($streamErrors.Count -gt 0)) {
            throw (New-Object System.IO.IOException ("Native process stream read failure for '$resolvedBin': $safeStreamErr"))
        }
        if ($RequireCompleteStandardInput -and (-not $timedOut) -and ((-not $stdinDeliveredCompletely) -or (-not [string]::IsNullOrWhiteSpace($safeStdinErr)))) {
            $stdinReason = if (-not [string]::IsNullOrWhiteSpace($safeStdinErr)) { $safeStdinErr } else { 'partial or unconsumed StandardInput delivery' }
            throw (New-Object System.IO.IOException ("Native process incomplete StandardInput delivery for '$resolvedBin': $stdinReason"))
        }

        $exitCode = if ($timedOut) { 124 } else { [int]$proc.ExitCode }
        $global:LASTEXITCODE = $exitCode

        return [PSCustomObject]@{
            ExitCode        = $exitCode
            Stdout          = $stdoutText
            Stderr          = $stderrText
            TimedOut        = $timedOut
            StreamReadError = $safeStreamErr
            StdinError      = $safeStdinErr
            BinaryPath      = $resolvedBin
            RedactedCmd     = (ConvertTo-GmsRedactedDiagnostic -Text ("$resolvedBin " + ($cleanArgs -join ' ')))
        }
    } finally {
        if ($stdinMemStream) { $stdinMemStream.Dispose() }
        if ($proc) { $proc.Dispose() }
    }
}

function Test-GmsDockerDaemonReady {
    param(
        [Parameter(Mandatory = $false)][string]$DockerBinary = 'docker',
        [Parameter(Mandatory = $false)][int]$TimeoutMs = 15000,
        [Parameter(Mandatory = $false)][scriptblock]$DockerExecutor = $null
    )
    $probeArgs = @('version', '--format', '{{.Server.Version}}')
    $exitCode = 1
    $stdoutText = ''
    $stderrText = ''
    $timedOut = $false

    if ($DockerExecutor) {
        $global:LASTEXITCODE = 0
        $rawOut = & $DockerExecutor ([string[]]$probeArgs)
        $exitCode = [int]$LASTEXITCODE
        $stdoutText = ($rawOut | Out-String)
    } else {
        try {
            $res = Invoke-GmsNativeProcess -FilePath $DockerBinary -ArgumentList $probeArgs -TimeoutMs $TimeoutMs
            $exitCode = [int]$res.ExitCode
            $stdoutText = [string]$res.Stdout
            $stderrText = [string]$res.Stderr
            $timedOut = [bool]$res.TimedOut
        } catch {
            return [PSCustomObject]@{
                Ready         = $false
                ServerVersion = ''
                ExitCode      = 1
                TimedOut      = $false
                Stdout        = ''
                Stderr        = (ConvertTo-GmsRedactedDiagnostic -Text $_.Exception.Message)
                Reason        = (ConvertTo-GmsRedactedDiagnostic -Text $_.Exception.Message)
            }
        }
    }

    $serverVersion = ($stdoutText -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -First 1)
    if ($null -eq $serverVersion) { $serverVersion = '' }

    $validVersion = ($serverVersion -match '^\d+\.\d+(?:\.\d+)?(?:[-+][A-Za-z0-9._-]+)?$')
    $ready = ((-not $timedOut) -and ($exitCode -eq 0) -and $validVersion)
    $reason = if ($ready) {
        'OK'
    } elseif ($timedOut) {
        "Docker daemon version probe timed out after ${TimeoutMs}ms."
    } elseif ($exitCode -ne 0) {
        $diagErr = ConvertTo-GmsRedactedDiagnostic -Text ($(if ($stderrText.Trim()) { $stderrText.Trim() } else { $stdoutText.Trim() }))
        "Docker daemon probe failed (Exit=$exitCode): $diagErr"
    } else {
        "Docker daemon returned invalid or empty server version: '$serverVersion'"
    }

    return [PSCustomObject]@{
        Ready         = $ready
        ServerVersion = $serverVersion
        ExitCode      = $exitCode
        TimedOut      = $timedOut
        Stdout        = $stdoutText
        Stderr        = (ConvertTo-GmsRedactedDiagnostic -Text $stderrText)
        Reason        = $reason
    }
}

function ConvertTo-GmsNormalizedBindPath {
    param([Parameter(Mandatory = $false)][string]$BindPath = '')
    if ([string]::IsNullOrWhiteSpace($BindPath)) { return '' }
    $p = $BindPath.Trim().Replace('\', '/').TrimEnd('/')
    if ($p -match '^/(?:host_mnt|mnt)/([a-zA-Z])/(.*)$') {
        $drive = $Matches[1].ToLowerInvariant()
        $rest = $Matches[2]
        return "${drive}:/$rest".ToLowerInvariant()
    }
    if ($p -match '^([a-zA-Z]):/(.*)$') {
        $drive = $Matches[1].ToLowerInvariant()
        $rest = $Matches[2]
        return "${drive}:/$rest".ToLowerInvariant()
    }
    return $p.ToLowerInvariant()
}

function ConvertFrom-GmsHashtable {
    param([Parameter(Mandatory = $false)]$InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $out = [ordered]@{}
        foreach ($k in $InputObject.Keys) {
            $out[$k] = ConvertFrom-GmsHashtable -InputObject $InputObject[$k]
        }
        return $out
    }
    if ($InputObject -is [PSCustomObject]) {
        $out = [ordered]@{}
        foreach ($prop in $InputObject.PSObject.Properties) {
            $out[$prop.Name] = ConvertFrom-GmsHashtable -InputObject $prop.Value
        }
        return $out
    }
    if ($InputObject -is [System.Collections.IEnumerable] -and -not ($InputObject -is [string])) {
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($item in $InputObject) {
            [void]$list.Add((ConvertFrom-GmsHashtable -InputObject $item))
        }
        return ,([object[]]$list.ToArray())
    }
    return $InputObject
}

function Read-GmsDotEnv {
    param(
        [Parameter(Mandatory = $true)][string]$EnvFilePath
    )
    $map = [ordered]@{}
    if (-not (Test-Path -LiteralPath $EnvFilePath -PathType Leaf)) {
        return $map
    }
    $lines = Get-Content -LiteralPath $EnvFilePath -Encoding UTF8
    foreach ($rawLine in $lines) {
        if ($null -eq $rawLine) { continue }
        $line = $rawLine.Trim()
        if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith("#")) { continue }
        if ($line.StartsWith("export ")) { $line = $line.Substring(7).Trim() }
        $eqIdx = $line.IndexOf("=")
        if ($eqIdx -le 0) { continue }
        $key = $line.Substring(0, $eqIdx).Trim()
        $val = $line.Substring($eqIdx + 1).Trim()
        if ($val.Length -ge 2) {
            if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
                $val = $val.Substring(1, $val.Length - 2)
            }
        }
        $map[$key] = $val
    }
    return $map
}

function Resolve-GmsPlaceholders {
    param(
        [Parameter(Mandatory = $false)][string]$Value = "",
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$EnvMap = @{},
        [Parameter(Mandatory = $false)][switch]$AllowUnresolved
    )
    if ([string]::IsNullOrEmpty($Value)) { return $Value }
    $resolved = [regex]::Replace($Value, '\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}', {
        param($m)
        $varName = $m.Groups[1].Value
        $hasDefault = $m.Groups[2].Success
        $defaultVal = if ($hasDefault) { $m.Groups[2].Value } else { $null }
        $procVal = [System.Environment]::GetEnvironmentVariable($varName)
        if (-not [string]::IsNullOrEmpty($procVal)) { return $procVal }
        if ($EnvMap -and $EnvMap.Contains($varName) -and -not [string]::IsNullOrEmpty([string]$EnvMap[$varName])) {
            return [string]$EnvMap[$varName]
        }
        if ($hasDefault) { return $defaultVal }
        if ($AllowUnresolved) { return $m.Value }
        throw "Unresolved runtime specification variable `${$varName}` in '$Value'."
    })
    return $resolved
}

function Resolve-GmsMountHostSource {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$VolumeDef,
        [Parameter(Mandatory = $true)][string]$WorkspaceRoot,
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$EnvMap = @{},
        [Parameter(Mandatory = $false)][switch]$AllowUnresolved
    )
    $rawSource = [string]$VolumeDef['source']
    $expanded = Resolve-GmsPlaceholders -Value $rawSource -EnvMap $EnvMap -AllowUnresolved:$AllowUnresolved
    if ([string]$VolumeDef['type'] -eq 'bind') {
        if ($expanded -match '^\$\{[^}]+\}') {
            return $expanded
        }
        if (-not [System.IO.Path]::IsPathRooted($expanded)) {
            $normRel = $expanded.TrimStart('.').TrimStart('/', '\')
            if ([string]::IsNullOrWhiteSpace($normRel)) {
                return [System.IO.Path]::GetFullPath($WorkspaceRoot)
            }
            return [System.IO.Path]::GetFullPath((Join-Path -Path $WorkspaceRoot -ChildPath $normRel))
        }
        return [System.IO.Path]::GetFullPath($expanded)
    }
    return $expanded
}

function Test-GmsRuntimeSpecificationSchema {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Spec
    )
    $errors = New-Object System.Collections.Generic.List[string]

    $requiredTop = @('schemaVersion', 'projectName', 'gateway', 'networks', 'volumes', 'services')
    foreach ($req in $requiredTop) {
        if (-not $Spec.Contains($req) -or $null -eq $Spec[$req]) {
            $errors.Add("Missing required root field '$req'.")
        }
    }

    $allowedTop = @('schemaVersion', 'environmentId', 'projectName', 'composeFileReference', 'stateRoot', 'runtimeDirectory', 'envFile', 'gateway', 'networks', 'volumes', 'services')
    foreach ($k in $Spec.Keys) {
        if ($allowedTop -notcontains $k) {
            $errors.Add("Unexpected top-level property '$k' (additionalProperties=false).")
        }
    }

    if ($Spec.Contains('schemaVersion') -and ([string]$Spec['schemaVersion'] -ne '1.0.0')) {
        $errors.Add("schemaVersion must equal '1.0.0', got '$($Spec['schemaVersion'])'.")
    }
    if ($Spec.Contains('projectName') -and ([string]$Spec['projectName'] -notmatch '^[a-z0-9][a-z0-9_-]*$')) {
        $errors.Add("projectName '$($Spec['projectName'])' violates pattern '^[a-z0-9][a-z0-9_-]*$'.")
    }

    if ($Spec.Contains('gateway') -and $Spec['gateway'] -is [System.Collections.IDictionary]) {
        $gw = $Spec['gateway']
        $validModes = @('nginx-proxy-http-8080', 'nginx-proxy-existing-http-8080', 'nginx-proxy-tls-and-8080', 'frontend-http-8080')
        if (-not $gw.Contains('mode') -or ($validModes -notcontains [string]$gw['mode'])) {
            $errors.Add("gateway.mode must be one of: $($validModes -join ', ').")
        }
        if (-not $gw.Contains('httpPort') -or ([int]$gw['httpPort'] -lt 80) -or ([int]$gw['httpPort'] -gt 65535)) {
            $errors.Add("gateway.httpPort must be an integer between 80 and 65535.")
        }
        if (-not $gw.Contains('internalBackendPort') -or ([int]$gw['internalBackendPort'] -ne 3001)) {
            $errors.Add("gateway.internalBackendPort must equal 3001.")
        }
        if ($gw.Contains('exposeBackendPortToHost') -and [bool]$gw['exposeBackendPortToHost']) {
            $errors.Add("Security invariant violated: gateway.exposeBackendPortToHost must be false.")
        }
        if ($gw.Contains('exposePostgresPortToHost') -and [bool]$gw['exposePostgresPortToHost']) {
            $errors.Add("Security invariant violated: gateway.exposePostgresPortToHost must be false.")
        }
        $gwAllowed = @('mode', 'httpPort', 'httpsPort', 'requireNginx', 'preserveExistingNginx', 'internalBackendPort', 'exposeBackendPortToHost', 'exposePostgresPortToHost')
        foreach ($gk in $gw.Keys) {
            if ($gwAllowed -notcontains $gk) { $errors.Add("Unexpected gateway property '$gk'.") }
        }
    }

    if ($Spec.Contains('networks') -and $Spec['networks'] -is [System.Collections.IDictionary]) {
        $nets = $Spec['networks']
        foreach ($reqNet in @('db-net', 'proxy-net')) {
            if (-not $nets.Contains($reqNet)) {
                $errors.Add("networks must define '$reqNet'.")
            }
        }
        foreach ($nk in $nets.Keys) {
            if (@('db-net', 'proxy-net') -notcontains $nk) {
                $errors.Add("Unexpected network '$nk' (only db-net and proxy-net allowed).")
            }
        }
        if ($nets.Contains('db-net')) {
            $dbNet = $nets['db-net']
            if ([string]$dbNet['driver'] -ne 'bridge') { $errors.Add("networks.db-net.driver must be 'bridge'.") }
            if (-not $dbNet.Contains('internal') -or -not [bool]$dbNet['internal']) {
                $errors.Add("Security invariant violated: networks.db-net.internal must be true.")
            }
            if ([string]::IsNullOrWhiteSpace([string]$dbNet['name'])) { $errors.Add("networks.db-net.name is required.") }
        }
        if ($nets.Contains('proxy-net')) {
            $pxNet = $nets['proxy-net']
            if ([string]$pxNet['driver'] -ne 'bridge') { $errors.Add("networks.proxy-net.driver must be 'bridge'.") }
            if ([string]::IsNullOrWhiteSpace([string]$pxNet['name'])) { $errors.Add("networks.proxy-net.name is required.") }
        }
    }

    $volKeys = @()
    if ($Spec.Contains('volumes') -and $Spec['volumes'] -is [System.Collections.IDictionary]) {
        $volKeys = @($Spec['volumes'].Keys)
        foreach ($vk in $volKeys) {
            $vDef = $Spec['volumes'][$vk]
            if (@('volume', 'bind') -notcontains [string]$vDef['type']) {
                $errors.Add("volumes.$vk.type must be 'volume' or 'bind'.")
            }
            if ([string]::IsNullOrWhiteSpace([string]$vDef['source'])) {
                $errors.Add("volumes.$vk.source must be non-empty.")
            }
            if (-not $vDef.Contains('protected')) {
                $errors.Add("volumes.$vk.protected boolean is required.")
            }
        }
    }

    if ($Spec.Contains('services') -and $Spec['services'] -is [System.Collections.IDictionary]) {
        $svcs = $Spec['services']
        foreach ($reqSvc in @('postgres', 'migrator', 'backend', 'frontend')) {
            if (-not $svcs.Contains($reqSvc)) {
                $errors.Add("services must define '$reqSvc'.")
            }
        }
        $allowedSvcs = @('postgres', 'migrator', 'backend', 'frontend', 'nginx-proxy')
        foreach ($sk in $svcs.Keys) {
            if ($allowedSvcs -notcontains $sk) {
                $errors.Add("Unexpected service '$sk'.")
            }
        }

        if ($Spec.Contains('gateway') -and [bool]$Spec['gateway']['requireNginx'] -and -not $svcs.Contains('nginx-proxy')) {
            $errors.Add("gateway.requireNginx is true but services.nginx-proxy is missing.")
        }

        if ($svcs.Contains('postgres')) {
            $pg = $svcs['postgres']
            $pgNets = @($pg['networks'])
            $pgPorts = @($pg['ports'])
            $pgMounts = @($pg['mounts'])
            if (-not $pg.Contains('protected') -or -not [bool]$pg['protected']) { $errors.Add("services.postgres.protected must be true.") }
            if (-not $pg.Contains('networks') -or $pgNets.Count -ne 1 -or [string]$pgNets[0] -ne 'db-net') {
                $errors.Add("services.postgres.networks must strictly be ['db-net'].")
            }
            if ($pg.Contains('ports') -and $pgPorts.Count -gt 0) {
                $errors.Add("Security invariant violated: services.postgres.ports must be empty.")
            }
            if (-not $pg.Contains('mounts') -or $pgMounts.Count -lt 1) {
                $errors.Add("services.postgres must declare pgdata mount.")
            }
            if (@('unless-stopped', 'always') -notcontains [string]$pg['restartPolicy']) {
                $errors.Add("services.postgres.restartPolicy must be 'unless-stopped' or 'always'.")
            }
        }

        if ($svcs.Contains('migrator')) {
            $mig = $svcs['migrator']
            $migNets = @($mig['networks'])
            $migPorts = @($mig['ports'])
            if (-not $mig.Contains('networks') -or $migNets.Count -ne 1 -or [string]$migNets[0] -ne 'db-net') {
                $errors.Add("services.migrator.networks must strictly be ['db-net'] (isolated from proxy-net).")
            }
            if ($mig.Contains('ports') -and $migPorts.Count -gt 0) {
                $errors.Add("Security invariant violated: services.migrator.ports must be empty.")
            }
            if ([string]$mig['restartPolicy'] -ne 'no') {
                $errors.Add("services.migrator.restartPolicy must be 'no'.")
            }
            if ([string]::IsNullOrWhiteSpace([string]$mig['user'])) {
                $errors.Add("services.migrator.user must be specified.")
            }
            if (-not $mig.Contains('securityOpt') -or ($mig['securityOpt'] -notcontains 'no-new-privileges:true')) {
                $errors.Add("services.migrator.securityOpt must contain 'no-new-privileges:true'.")
            }
            if (-not $mig.Contains('capDrop') -or ($mig['capDrop'] -notcontains 'ALL')) {
                $errors.Add("services.migrator.capDrop must contain 'ALL'.")
            }
        }

        foreach ($appName in @('backend', 'frontend', 'nginx-proxy')) {
            if (-not $svcs.Contains($appName)) { continue }
            $app = $svcs[$appName]
            if (-not $app.Contains('securityOpt') -or ($app['securityOpt'] -notcontains 'no-new-privileges:true')) {
                $errors.Add("services.$appName.securityOpt must contain 'no-new-privileges:true'.")
            }
            if (-not $app.Contains('capDrop') -or ($app['capDrop'] -notcontains 'ALL')) {
                $errors.Add("services.$appName.capDrop must contain 'ALL'.")
            }
            if (-not $app.Contains('healthcheck') -or -not $app['healthcheck'].Contains('test') -or @($app['healthcheck']['test']).Count -lt 2) {
                $errors.Add("services.$appName requires a valid healthcheck.")
            }
            if (-not $app.Contains('logging') -or [string]$app['logging']['driver'] -ne 'json-file') {
                $errors.Add("services.$appName requires logging.driver = 'json-file'.")
            }
            if ($appName -eq 'backend' -and $app.Contains('ports') -and @($app['ports']).Count -gt 0) {
                $errors.Add("Security invariant violated: services.backend.ports must be empty (do not expose 3001 to host).")
            }
            if ($appName -eq 'frontend' -and $Spec.Contains('gateway') -and [bool]$Spec['gateway']['requireNginx'] -and $app.Contains('ports') -and @($app['ports']).Count -gt 0) {
                $errors.Add("Gateway conflict: services.frontend.ports must be empty when gateway.requireNginx is true (Nginx owns host ports).")
            }
            if ($app.Contains('ports')) {
                foreach ($pMap in $app['ports']) {
                    if ([string]$pMap -match ':(3001|5432|5433)(\b|/)') {
                        $errors.Add("Security invariant violated: service '$appName' attempts to publish protected internal port via '$pMap'.")
                    }
                }
            }
            if ($app.Contains('mounts')) {
                $seenTargets = @{}
                foreach ($m in $app['mounts']) {
                    $vk = [string]$m['volumeKey']
                    $tgt = [string]$m['target']
                    if ($volKeys -notcontains $vk) {
                        $errors.Add("services.$appName references undefined volumeKey '$vk'.")
                    }
                    if ([string]::IsNullOrWhiteSpace($tgt) -or -not $tgt.StartsWith('/')) {
                        $errors.Add("services.$appName mount target '$tgt' must be an absolute container path.")
                    }
                    if ($seenTargets.ContainsKey($tgt)) {
                        $errors.Add("services.$appName defines duplicate mount target '$tgt'.")
                    }
                    $seenTargets[$tgt] = $true
                }
            }
        }

        if ($svcs.Contains('migrator') -and $svcs['migrator'].Contains('mounts')) {
            $seenMigTargets = @{}
            foreach ($m in $svcs['migrator']['mounts']) {
                $vk = [string]$m['volumeKey']
                $tgt = [string]$m['target']
                if ($volKeys -notcontains $vk) {
                    $errors.Add("services.migrator references undefined volumeKey '$vk'.")
                }
                if ($seenMigTargets.ContainsKey($tgt)) {
                    $errors.Add("services.migrator defines duplicate mount target '$tgt'.")
                }
                $seenMigTargets[$tgt] = $true
            }
        }
    }

    return [PSCustomObject]@{
        Valid  = ($errors.Count -eq 0)
        Errors = @($errors)
    }
}

function Import-GmsRuntimeSpecification {
    param(
        [Parameter(Mandatory = $true)][string]$SpecPath,
        [Parameter(Mandatory = $true)][string]$WorkspaceRoot,
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$EnvMap = $null,
        [Parameter(Mandatory = $false)][switch]$AllowUnresolvedOptionalVars
    )
    if (-not (Test-Path -LiteralPath $SpecPath -PathType Leaf)) {
        throw "Runtime specification file not found: $SpecPath"
    }
    $rawJson = Get-Content -LiteralPath $SpecPath -Raw -Encoding UTF8
    $parsed = $rawJson | ConvertFrom-Json
    $spec = ConvertFrom-GmsHashtable -InputObject $parsed

    $schemaResult = Test-GmsRuntimeSpecificationSchema -Spec $spec
    if (-not $schemaResult.Valid) {
        throw ("Runtime specification validation failed ($SpecPath): " + ($schemaResult.Errors -join "; "))
    }

    if ($null -eq $EnvMap) {
        $relEnv = if ($spec.Contains('envFile') -and $spec['envFile']) { [string]$spec['envFile'] } else { 'backend/.env' }
        $fullEnvPath = if ([System.IO.Path]::IsPathRooted($relEnv)) { $relEnv } else { Join-Path -Path $WorkspaceRoot -ChildPath ($relEnv.Replace('/', [System.IO.Path]::DirectorySeparatorChar)) }
        $EnvMap = Read-GmsDotEnv -EnvFilePath $fullEnvPath
    }

    # Resolve concrete volume mount sources
    $resolvedVolumes = [ordered]@{}
    foreach ($vk in $spec['volumes'].Keys) {
        $vDef = $spec['volumes'][$vk]
        $resolvedSrc = Resolve-GmsMountHostSource -VolumeDef $vDef -WorkspaceRoot $WorkspaceRoot -EnvMap $EnvMap -AllowUnresolved:$AllowUnresolvedOptionalVars
        $resolvedVolumes[$vk] = [ordered]@{
            key       = $vk
            type      = [string]$vDef['type']
            rawSource = [string]$vDef['source']
            source    = $resolvedSrc
            external  = [bool]$vDef['external']
            protected = [bool]$vDef['protected']
        }
    }
    $spec['resolvedVolumes'] = $resolvedVolumes
    $spec['specPath'] = [System.IO.Path]::GetFullPath($SpecPath)
    $spec['workspaceRoot'] = [System.IO.Path]::GetFullPath($WorkspaceRoot)
    return $spec
}

function Test-GmsBinaryAuthenticodeSignature {
    param(
        [Parameter(Mandatory = $true)][string]$BinaryPath,
        [Parameter(Mandatory = $false)][scriptblock]$SignatureInspector = $null
    )
    if (-not (Test-GmsIsWindows)) {
        return [PSCustomObject]@{ Valid = $true; Status = 'NotApplicableOnLinux'; Signer = ''; Path = $BinaryPath }
    }
    if ($SignatureInspector) {
        return (& $SignatureInspector $BinaryPath)
    }
    if (-not (Get-Module -Name Microsoft.PowerShell.Security -ErrorAction SilentlyContinue)) {
        $secModPath = Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1'
        if (Test-Path -LiteralPath $secModPath -PathType Leaf) {
            Import-Module $secModPath -ErrorAction SilentlyContinue | Out-Null
        }
    }
    $sig = Get-AuthenticodeSignature -LiteralPath $BinaryPath
    $signer = if ($sig.SignerCertificate) { $sig.SignerCertificate.Subject } else { '' }
    return [PSCustomObject]@{
        Valid  = ($sig.Status -eq [System.Management.Automation.SignatureStatus]::Valid)
        Status = [string]$sig.Status
        Signer = $signer
        Path   = $BinaryPath
    }
}

function Select-GmsRuntimeAdapter {
    param(
        [Parameter(Mandatory = $true)][string]$RuntimeMode,
        [Parameter(Mandatory = $false)][switch]$SkipBinaryChecks,
        [Parameter(Mandatory = $false)][switch]$SkipComposeBinarySignatureCheck,
        [Parameter(Mandatory = $false)][scriptblock]$DockerExecutor = $null,
        [Parameter(Mandatory = $false)][scriptblock]$SignatureInspector = $null
    )
    if (@('Compose', 'DockerCli') -notcontains $RuntimeMode) {
        throw "CRITICAL RUNTIME ADAPTER ERROR: Invalid RuntimeMode '$RuntimeMode'. Explicit 'Compose' or 'DockerCli' required; implicit fallback is prohibited."
    }

    if ($RuntimeMode -eq 'DockerCli') {
        $dockerCmd = if ($DockerExecutor) { 'docker' } else {
            $cmd = Get-Command docker.exe -ErrorAction SilentlyContinue
            if (-not $cmd) { $cmd = Get-Command docker -ErrorAction SilentlyContinue }
            if (-not $cmd) { throw "DockerCli adapter selected, but docker executable was not found in PATH." }
            $cmd.Source
        }
        if (-not $SkipBinaryChecks -and (Test-GmsIsWindows)) {
            $sigInfo = Test-GmsBinaryAuthenticodeSignature -BinaryPath $dockerCmd -SignatureInspector $SignatureInspector
            if (-not $sigInfo.Valid) {
                throw "CRITICAL SECURITY VIOLATION: DockerCli executable '$dockerCmd' failed Authenticode signature verification (Status: $($sigInfo.Status)). Refusing execution."
            }
        }
        return [PSCustomObject]@{
            Mode         = 'DockerCli'
            DockerBinary = $dockerCmd
            ExplicitOnly = $true
        }
    }

    # Compose mode (strict: no silent fallback to DockerCli if blocked by policy or unavailable!)
    if (-not $SkipBinaryChecks) {
        if ($DockerExecutor) {
            $verRes = & $DockerExecutor ([string[]]@('compose', 'version'))
            if ($LASTEXITCODE -ne 0) {
                throw "Compose adapter selected explicitly, but 'docker compose version' failed (Exit=$LASTEXITCODE). Re-run with explicit -RuntimeMode DockerCli after operator review; silent fallback is disabled."
            }
        } else {
            try {
                $verRes = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('compose', 'version') -TimeoutMs 15000
                if ($verRes.ExitCode -ne 0) {
                    $errDetail = ConvertTo-GmsRedactedDiagnostic -Text ($(if ($verRes.Stderr.Trim()) { $verRes.Stderr.Trim() } else { $verRes.Stdout.Trim() }))
                    throw "docker compose version exited with $($verRes.ExitCode) ($errDetail)"
                }
            } catch {
                throw "Compose adapter failed to invoke 'docker compose' ($($_.Exception.Message)). Silent fallback is disabled; explicitly invoke with -RuntimeMode DockerCli."
            }
        }
    }

    return [PSCustomObject]@{
        Mode         = 'Compose'
        DockerBinary = 'docker'
        ExplicitOnly = $true
    }
}

function Get-GmsLockDirectory {
    param([Parameter(Mandatory = $true)][string]$WorkspaceRoot)
    return (Join-Path -Path $WorkspaceRoot -ChildPath 'maintenance')
}

function Get-GmsFileSha256Safe {
    param([Parameter(Mandatory = $false)][string]$FilePath = '')
    if ([string]::IsNullOrWhiteSpace($FilePath) -or -not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        return ''
    }
    try {
        return (Get-FileHash -LiteralPath $FilePath -Algorithm SHA256).Hash.ToLowerInvariant()
    } catch {
        return ''
    }
}

function Get-GmsStateRootMutexName {
    param([Parameter(Mandatory = $true)][string]$WorkspaceRoot)
    $norm = [System.IO.Path]::GetFullPath($WorkspaceRoot).TrimEnd('\', '/').ToLowerInvariant()
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($norm))
        $hex = ([System.BitConverter]::ToString($hashBytes) -replace '-', '').Substring(0, 16)
        return "Local\GMS_Runtime_OpLock_$hex"
    } finally {
        $sha.Dispose()
    }
}

$script:GmsHeldLockRegistry = @{}

function Enter-GmsDeploymentLock {
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceRoot,
        [Parameter(Mandatory = $true)][string]$Operation,
        [Parameter(Mandatory = $false)][string]$TargetReleaseTag = '',
        [Parameter(Mandatory = $false)][string]$RuntimeMode = '',
        [Parameter(Mandatory = $false)][string]$OperationId = ''
    )
    $maintDir = Get-GmsLockDirectory -WorkspaceRoot $WorkspaceRoot
    if (-not (Test-Path -LiteralPath $maintDir -PathType Container)) {
        New-Item -Path $maintDir -ItemType Directory -Force | Out-Null
    }
    $lockPath = Join-Path -Path $maintDir -ChildPath 'deployment.lock'
    $normLockPath = [System.IO.Path]::GetFullPath($lockPath)
    if (-not (Test-GmsIsWindows)) {
        $keyPath = $normLockPath
    } else {
        $keyPath = $normLockPath.ToLowerInvariant()
    }
    $effectiveOpId = if (-not [string]::IsNullOrWhiteSpace($OperationId)) { $OperationId } else { [System.Guid]::NewGuid().ToString('N') }

    if ($script:GmsHeldLockRegistry.ContainsKey($keyPath)) {
        $inProcHolder = [string]$script:GmsHeldLockRegistry[$keyPath].Payload
        throw "CRITICAL CONCURRENCY VIOLATION: Shared deployment lock '$lockPath' is actively held ($inProcHolder). Concurrent deploy, rollback, restore, or watchdog writer startup rejected."
    }

    $mutexName = Get-GmsStateRootMutexName -WorkspaceRoot $WorkspaceRoot
    $mutex = $null
    $mutexOwned = $false
    if (Test-GmsIsWindows) {
        try {
            $mutex = New-Object System.Threading.Mutex($false, $mutexName)
            $mutexOwned = $mutex.WaitOne(0)
            if (-not $mutexOwned) {
                $mutex.Dispose()
                $mutex = $null
                throw "CRITICAL CONCURRENCY VIOLATION: Shared runtime mutex '$mutexName' is actively held. Concurrent deploy, rollback, restore, or watchdog mutation rejected."
            }
        } catch [System.Threading.AbandonedMutexException] {
            $mutexOwned = $true
        }
    }

    $stream = $null
    $byteLocked = $false
    try {
        $stream = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read)
        if (-not (Test-GmsIsWindows)) {
            try {
                $stream.Lock(0, 1)
                $byteLocked = $true
            } catch [System.PlatformNotSupportedException] {
                $byteLocked = $false
            }
        }
        $payload = [ordered]@{
            state            = 'LOCKED'
            operationId      = $effectiveOpId
            operation        = $Operation
            pid              = $PID
            targetReleaseTag = $TargetReleaseTag
            runtimeMode      = $RuntimeMode
            startedAtUtc     = (Get-Date).ToUniversalTime().ToString('o')
        } | ConvertTo-Json -Compress
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload + "`n")
        $stream.SetLength(0)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush()
        $script:GmsHeldLockRegistry[$keyPath] = @{ OperationId = $effectiveOpId; Payload = $payload }
        return [PSCustomObject]@{
            LockPath     = $lockPath
            LockKeyPath  = $keyPath
            Stream       = $stream
            ByteLocked   = $byteLocked
            Mutex        = $mutex
            MutexOwned   = $mutexOwned
            OperationId  = $effectiveOpId
            Acquired     = $true
        }
    } catch {
        if ($stream) {
            if ($byteLocked) { try { $stream.Unlock(0, 1) } catch {} }
            try { $stream.Close() } catch {}
            try { $stream.Dispose() } catch {}
        }
        if ($mutex -and $mutexOwned) {
            try { $mutex.ReleaseMutex() } catch {}
        }
        if ($mutex) {
            try { $mutex.Dispose() } catch {}
        }
        $holderInfo = ""
        try {
            $fsRead = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            $sr = New-Object System.IO.StreamReader($fsRead)
            $holderInfo = $sr.ReadToEnd().Trim()
            $sr.Close()
            $fsRead.Close()
        } catch {}
        throw "CRITICAL CONCURRENCY VIOLATION: Shared deployment lock '$lockPath' is actively held ($holderInfo). Concurrent deploy, rollback, restore, or watchdog writer startup rejected."
    }
}

function Exit-GmsDeploymentLock {
    param([Parameter(Mandatory = $false)]$LockHandle)
    if ($null -eq $LockHandle) { return }
    if ($LockHandle.PSObject.Properties['LockKeyPath'] -and $LockHandle.LockKeyPath -and $script:GmsHeldLockRegistry.ContainsKey([string]$LockHandle.LockKeyPath)) {
        [void]$script:GmsHeldLockRegistry.Remove([string]$LockHandle.LockKeyPath)
    }
    # Preserve persistent lockfile identity (avoid unlink race while waiting processes attempt open)
    if ($LockHandle.Stream) {
        try {
            $relPayload = [ordered]@{
                state         = 'RELEASED'
                operationId   = if ($LockHandle.PSObject.Properties['OperationId']) { [string]$LockHandle.OperationId } else { '' }
                pid           = $PID
                releasedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
            } | ConvertTo-Json -Compress
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($relPayload + "`n")
            $LockHandle.Stream.Position = 0
            $LockHandle.Stream.SetLength(0)
            $LockHandle.Stream.Write($bytes, 0, $bytes.Length)
            $LockHandle.Stream.Flush()
        } catch {}
        if ($LockHandle.PSObject.Properties['ByteLocked'] -and $LockHandle.ByteLocked) {
            try { $LockHandle.Stream.Unlock(0, 1) } catch {}
        }
        try { $LockHandle.Stream.Close() } catch {}
        try { $LockHandle.Stream.Dispose() } catch {}
    }
    if ($LockHandle.PSObject.Properties['Mutex'] -and $LockHandle.Mutex) {
        if ($LockHandle.PSObject.Properties['MutexOwned'] -and $LockHandle.MutexOwned) {
            try { $LockHandle.Mutex.ReleaseMutex() } catch {}
        }
        try { $LockHandle.Mutex.Dispose() } catch {}
    }
}

function Test-GmsDeploymentLockOwner {
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceRoot,
        [Parameter(Mandatory = $true)][string]$OperationId
    )
    if ([string]::IsNullOrWhiteSpace($OperationId)) { return $false }
    $lockPath = Join-Path -Path (Get-GmsLockDirectory -WorkspaceRoot $WorkspaceRoot) -ChildPath 'deployment.lock'
    if (-not (Test-Path -LiteralPath $lockPath -PathType Leaf)) { return $false }

    $normLockPath = [System.IO.Path]::GetFullPath($lockPath)
    $keyPath = if (Test-GmsIsWindows) { $normLockPath.ToLowerInvariant() } else { $normLockPath }
    if ($script:GmsHeldLockRegistry.ContainsKey($keyPath)) {
        return ([string]$script:GmsHeldLockRegistry[$keyPath].OperationId -eq $OperationId)
    }

    $activelyLocked = $false
    $probeStream = $null
    try {
        $probeStream = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        if (-not (Test-GmsIsWindows)) {
            $probeStream.Lock(0, 1)
            $probeStream.Unlock(0, 1)
        }
        $probeStream.Close()
        $probeStream.Dispose()
        $probeStream = $null
    } catch {
        if ($probeStream) { try { $probeStream.Dispose() } catch {} }
        $activelyLocked = $true
    }
    if (-not $activelyLocked) { return $false }

    try {
        $fsRead = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $sr = New-Object System.IO.StreamReader($fsRead)
        $raw = $sr.ReadToEnd().Trim()
        $sr.Close()
        $fsRead.Close()
        $obj = $raw | ConvertFrom-Json
        return ($obj.state -eq 'LOCKED' -and $obj.operationId -eq $OperationId)
    } catch {
        return $false
    }
}

function Test-GmsActiveOperationFreeze {
    param([Parameter(Mandatory = $true)][string]$WorkspaceRoot)
    $maintDir = Get-GmsLockDirectory -WorkspaceRoot $WorkspaceRoot
    $maintActive = Join-Path -Path $maintDir -ChildPath 'active'
    $maintFlag = Join-Path -Path $WorkspaceRoot -ChildPath 'maintenance.flag'
    $deployLock = Join-Path -Path $maintDir -ChildPath 'deployment.lock'
    $recoveryLock = Join-Path -Path $maintDir -ChildPath 'recovery.lock'

    $reasons = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $maintActive -PathType Leaf) {
        $reasons.Add("maintenance/active=$(Get-Content -LiteralPath $maintActive -Raw -ErrorAction SilentlyContinue)")
    }
    if (Test-Path -LiteralPath $maintFlag -PathType Leaf) {
        $reasons.Add("maintenance.flag=$(Get-Content -LiteralPath $maintFlag -Raw -ErrorAction SilentlyContinue)")
    }
    foreach ($lk in @($deployLock, $recoveryLock)) {
        if (Test-Path -LiteralPath $lk -PathType Leaf) {
            $normLk = [System.IO.Path]::GetFullPath($lk)
            $keyLk = if (Test-GmsIsWindows) { $normLk.ToLowerInvariant() } else { $normLk }
            if ($script:GmsHeldLockRegistry.ContainsKey($keyLk)) {
                $reasons.Add("active_lock=$([System.IO.Path]::GetFileName($lk))")
                continue
            }
            $testOpen = $null
            try {
                $testOpen = [System.IO.File]::Open($lk, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                if (-not (Test-GmsIsWindows)) {
                    $testOpen.Lock(0, 1)
                    $testOpen.Unlock(0, 1)
                }
                $testOpen.Close()
                $testOpen.Dispose()
                $testOpen = $null
            } catch {
                if ($testOpen) { try { $testOpen.Dispose() } catch {} }
                $reasons.Add("active_lock=$([System.IO.Path]::GetFileName($lk))")
            }
        }
    }

    return [PSCustomObject]@{
        Frozen  = ($reasons.Count -gt 0)
        Reasons = @($reasons)
    }
}

$script:GmsOrderedDeploymentCheckpoints = @(
    'PREPARATION_COMPLETED',
    'MAINTENANCE_ACTIVE',
    'WRITERS_DRAINED',
    'BACKUP_VERIFIED',
    'MIGRATION_STARTED',
    'MIGRATION_COMPLETED',
    'MIGRATION_VERIFIED',
    'BACKEND_HEALTHY',
    'FRONTEND_HEALTHY',
    'AUTH_VERIFIED',
    'SMOKE_VERIFIED',
    'RELEASE_METADATA_COMMITTED',
    'COMPLETED',
    'TRAFFIC_OPENED'
)

function Write-GmsAtomicJsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][object]$Data,
        [Parameter(Mandatory = $false)][int]$Depth = 10,
        [Parameter(Mandatory = $false)][switch]$RestrictAcl
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir -PathType Container)) {
        New-Item -Path $dir -ItemType Directory -Force | Out-Null
    }
    $tmpPath = "$Path.tmp.$([System.Guid]::NewGuid().ToString('N').Substring(0, 8))"
    $json = $Data | ConvertTo-Json -Depth $Depth
    [System.IO.File]::WriteAllText($tmpPath, $json, [System.Text.UTF8Encoding]::new($false))
    $moved = $false
    $lastErr = $null
    for ($attempt = 0; $attempt -lt 8; $attempt++) {
        try {
            if (Test-Path -LiteralPath $Path -PathType Leaf) {
                try {
                    [System.IO.File]::Replace($tmpPath, $Path, $null, $true)
                    $moved = $true
                    break
                } catch {
                    Move-Item -LiteralPath $tmpPath -Destination $Path -Force -ErrorAction Stop
                    $moved = $true
                    break
                }
            } else {
                Move-Item -LiteralPath $tmpPath -Destination $Path -Force -ErrorAction Stop
                $moved = $true
                break
            }
        } catch {
            $lastErr = $_
            Start-Sleep -Milliseconds 60
        }
    }
    if (-not $moved) {
        if (Test-Path -LiteralPath $tmpPath -PathType Leaf) { Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue }
        if ($null -ne $lastErr) { throw $lastErr }
        throw "Failed atomically writing JSON file '$Path'."
    }
    if ($RestrictAcl) {
        Protect-GmsRestrictedFileAcl -FilePath $Path
    }
    return $Path
}

function Test-GmsDeploymentCheckpointTransition {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$CurrentCheckpoints,
        [Parameter(Mandatory = $true)][string]$TargetCheckpoint
    )
    if ($script:GmsOrderedDeploymentCheckpoints -notcontains $TargetCheckpoint) {
        throw "CRITICAL STATE MACHINE VIOLATION: Unknown deployment checkpoint '$TargetCheckpoint'."
    }
    $prereqs = @{
        'MAINTENANCE_ACTIVE'         = @()
        'WRITERS_DRAINED'            = @('MAINTENANCE_ACTIVE')
        'BACKUP_VERIFIED'            = @('MAINTENANCE_ACTIVE', 'WRITERS_DRAINED')
        'MIGRATION_STARTED'          = @('MAINTENANCE_ACTIVE', 'WRITERS_DRAINED', 'BACKUP_VERIFIED')
        'MIGRATION_COMPLETED'        = @('MIGRATION_STARTED')
        'MIGRATION_VERIFIED'         = @('MIGRATION_STARTED', 'MIGRATION_COMPLETED')
        'BACKEND_HEALTHY'            = @('MAINTENANCE_ACTIVE')
        'FRONTEND_HEALTHY'           = @('MAINTENANCE_ACTIVE')
        'AUTH_VERIFIED'              = @('BACKEND_HEALTHY')
        'SMOKE_VERIFIED'             = @('BACKEND_HEALTHY', 'AUTH_VERIFIED')
        'RELEASE_METADATA_COMMITTED' = @('SMOKE_VERIFIED')
        'COMPLETED'                  = @('RELEASE_METADATA_COMMITTED')
        'TRAFFIC_OPENED'             = @('SMOKE_VERIFIED', 'RELEASE_METADATA_COMMITTED', 'COMPLETED')
    }
    if ($prereqs.ContainsKey($TargetCheckpoint)) {
        foreach ($req in $prereqs[$TargetCheckpoint]) {
            if (-not ($CurrentCheckpoints.Contains($req) -and [bool]$CurrentCheckpoints[$req])) {
                throw "CRITICAL STATE MACHINE VIOLATION: Cannot transition to checkpoint '$TargetCheckpoint' before prerequisite '$req' is true."
            }
        }
    }
    if ($TargetCheckpoint -in @('BACKEND_HEALTHY', 'FRONTEND_HEALTHY') -and
        ($CurrentCheckpoints.Contains('MIGRATION_STARTED') -and [bool]$CurrentCheckpoints['MIGRATION_STARTED']) -and
        -not ($CurrentCheckpoints.Contains('MIGRATION_VERIFIED') -and [bool]$CurrentCheckpoints['MIGRATION_VERIFIED'])) {
        throw "CRITICAL MIGRATION GATE VIOLATION: Cannot start/verify application writers ('$TargetCheckpoint') until 'MIGRATION_VERIFIED' is durably recorded."
    }
    return $true
}

function Write-GmsRuntimeLedger {
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceRoot,
        [Parameter(Mandatory = $true)][string]$Operation,
        [Parameter(Mandatory = $true)][string]$Phase,
        [Parameter(Mandatory = $false)][string]$OperationId = '',
        [Parameter(Mandatory = $false)][string]$PreviousReleaseSha = '',
        [Parameter(Mandatory = $false)][string]$TargetReleaseTag = '',
        [Parameter(Mandatory = $false)][string]$RuntimeMode = '',
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$PreviousDigests = $null,
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$TargetDigests = $null,
        [Parameter(Mandatory = $false)][string]$RuntimeSpecPath = '',
        [Parameter(Mandatory = $false)][string]$RollbackManifestPath = '',
        [Parameter(Mandatory = $false)][string]$SnapshotPath = '',
        [Parameter(Mandatory = $false)][bool]$MutationStarted = $false,
        [Parameter(Mandatory = $false)][bool]$MigrationStarted = $false,
        [Parameter(Mandatory = $false)][string]$DbInstallationUuid = '',
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$Checkpoints = $null,
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$DeploymentCheckpoints = $null,
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$TimingsMs = $null,
        [Parameter(Mandatory = $false)][int]$PostDeployTxBaselineCount = -1,
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$PostDeployDbWatermark = $null,
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$SmokeVerificationBinding = $null,
        [Parameter(Mandatory = $false)][string]$MigrationVerificationMode = '',
        [Parameter(Mandatory = $false)][string]$Notes = ''
    )
    $maintDir = Get-GmsLockDirectory -WorkspaceRoot $WorkspaceRoot
    if (-not (Test-Path -LiteralPath $maintDir -PathType Container)) {
        New-Item -Path $maintDir -ItemType Directory -Force | Out-Null
    }
    $ledgerPath = Join-Path -Path $maintDir -ChildPath 'runtime-ledger.json'
    $prior = $null
    if (Test-Path -LiteralPath $ledgerPath -PathType Leaf) {
        try {
            $prior = Get-Content -LiteralPath $ledgerPath -Raw -Encoding UTF8 | ConvertFrom-Json
        } catch {
            throw "CRITICAL LEDGER CORRUPTION: Refusing to overwrite corrupt runtime ledger at '$ledgerPath': $($_.Exception.Message)"
        }
    }

    # Monotonic sticky invariant: incomplete migrationStarted & mutationStarted NEVER regress!
    $isPriorIncomplete = ($null -ne $prior -and ($prior.phase -notin @('COMPLETED', 'ROLLBACK_COMPLETED', '')))
    $stickyMigrationStarted = [bool]$MigrationStarted
    $stickyMutationStarted = [bool]$MutationStarted
    $mergedCheckpoints = [ordered]@{
        dbRestoreVerified         = $false
        dbRestoreVerifiedAtUtc    = ''
        imageSwitchCompleted      = $false
        imageSwitchCompletedAtUtc = ''
        healthVerified            = $false
        healthVerifiedAtUtc       = ''
        authBootstrapped          = $false
        authBootstrappedAtUtc     = ''
        smokeVerified             = $false
        smokeVerifiedAtUtc        = ''
        completed                 = $false
        completedAtUtc            = ''
    }
    $mergedDeployCheckpoints = [ordered]@{}
    foreach ($dcp in $script:GmsOrderedDeploymentCheckpoints) {
        $mergedDeployCheckpoints[$dcp] = $false
        $mergedDeployCheckpoints["${dcp}AtUtc"] = ''
    }
    $mergedTimingsMs = [ordered]@{}

    $sameOpPrior = ($null -ne $prior -and (
        ($isPriorIncomplete) -or
        (-not [string]::IsNullOrWhiteSpace($OperationId) -and $prior.PSObject.Properties['operationId'] -and [string]$prior.operationId -eq $OperationId)
    ))

    if ($isPriorIncomplete) {
        if ($Phase -notin @('COMPLETED', 'ROLLBACK_COMPLETED')) {
            if ($prior.PSObject.Properties['migrationStarted'] -and [bool]$prior.migrationStarted) {
                $stickyMigrationStarted = $true
            }
            if ($prior.PSObject.Properties['mutationStarted'] -and [bool]$prior.mutationStarted) {
                $stickyMutationStarted = $true
            }
        }
    }

    if ($sameOpPrior) {
        if ($prior.PSObject.Properties['checkpoints'] -and $null -ne $prior.checkpoints) {
            foreach ($cpKey in @('dbRestoreVerified','imageSwitchCompleted','healthVerified','authBootstrapped','smokeVerified','completed')) {
                if ($prior.checkpoints.PSObject.Properties[$cpKey] -and [bool]$prior.checkpoints.$cpKey) {
                    $mergedCheckpoints[$cpKey] = $true
                }
                $tsKey = "${cpKey}AtUtc"
                if ($prior.checkpoints.PSObject.Properties[$tsKey] -and -not [string]::IsNullOrWhiteSpace([string]$prior.checkpoints.$tsKey)) {
                    $mergedCheckpoints[$tsKey] = [string]$prior.checkpoints.$tsKey
                }
            }
        }
        if ($prior.PSObject.Properties['deploymentCheckpoints'] -and $null -ne $prior.deploymentCheckpoints) {
            foreach ($dcp in $script:GmsOrderedDeploymentCheckpoints) {
                if ($prior.deploymentCheckpoints.PSObject.Properties[$dcp] -and [bool]$prior.deploymentCheckpoints.$dcp) {
                    $mergedDeployCheckpoints[$dcp] = $true
                }
                $tsKey = "${dcp}AtUtc"
                if ($prior.deploymentCheckpoints.PSObject.Properties[$tsKey] -and -not [string]::IsNullOrWhiteSpace([string]$prior.deploymentCheckpoints.$tsKey)) {
                    $mergedDeployCheckpoints[$tsKey] = [string]$prior.deploymentCheckpoints.$tsKey
                }
            }
        } elseif ($isPriorIncomplete) {
            # Legacy 637fe02/pre-state-machine ledger backfill on Resume
            $updTs = if ($prior.PSObject.Properties['updatedAtUtc']) { [string]$prior.updatedAtUtc } else { (Get-Date).ToUniversalTime().ToString('o') }
            if ($stickyMutationStarted) {
                $mergedDeployCheckpoints['MAINTENANCE_ACTIVE'] = $true
                $mergedDeployCheckpoints['MAINTENANCE_ACTIVEAtUtc'] = $updTs
                $mergedDeployCheckpoints['WRITERS_DRAINED'] = $true
                $mergedDeployCheckpoints['WRITERS_DRAINEDAtUtc'] = $updTs
            }
            if ($stickyMigrationStarted) {
                $mergedDeployCheckpoints['BACKUP_VERIFIED'] = $true
                $mergedDeployCheckpoints['BACKUP_VERIFIEDAtUtc'] = $updTs
                $mergedDeployCheckpoints['MIGRATION_STARTED'] = $true
                $mergedDeployCheckpoints['MIGRATION_STARTEDAtUtc'] = $updTs
            }
        }
        if ($prior.PSObject.Properties['timingsMs'] -and $null -ne $prior.timingsMs) {
            foreach ($tp in $prior.timingsMs.PSObject.Properties) {
                $mergedTimingsMs[$tp.Name] = $tp.Value
            }
        }
    }

    if ($null -ne $Checkpoints) {
        $nowIso = (Get-Date).ToUniversalTime().ToString('o')
        foreach ($cpKey in @('dbRestoreVerified','imageSwitchCompleted','healthVerified','authBootstrapped','smokeVerified','completed')) {
            if ($Checkpoints.Contains($cpKey) -and [bool]$Checkpoints[$cpKey]) {
                $mergedCheckpoints[$cpKey] = $true
                $tsKey = "${cpKey}AtUtc"
                if ($Checkpoints.Contains($tsKey) -and -not [string]::IsNullOrWhiteSpace([string]$Checkpoints[$tsKey])) {
                    $mergedCheckpoints[$tsKey] = [string]$Checkpoints[$tsKey]
                } elseif ([string]::IsNullOrWhiteSpace([string]$mergedCheckpoints[$tsKey])) {
                    $mergedCheckpoints[$tsKey] = $nowIso
                }
            }
        }
    }

    if ($null -ne $DeploymentCheckpoints) {
        $nowIsoDcp = (Get-Date).ToUniversalTime().ToString('o')
        foreach ($dcp in $script:GmsOrderedDeploymentCheckpoints) {
            if ($DeploymentCheckpoints.Contains($dcp) -and [bool]$DeploymentCheckpoints[$dcp]) {
                [void](Test-GmsDeploymentCheckpointTransition -CurrentCheckpoints $mergedDeployCheckpoints -TargetCheckpoint $dcp)
                $mergedDeployCheckpoints[$dcp] = $true
                $tsKey = "${dcp}AtUtc"
                if ($DeploymentCheckpoints.Contains($tsKey) -and -not [string]::IsNullOrWhiteSpace([string]$DeploymentCheckpoints[$tsKey])) {
                    $mergedDeployCheckpoints[$tsKey] = [string]$DeploymentCheckpoints[$tsKey]
                } elseif ([string]::IsNullOrWhiteSpace([string]$mergedDeployCheckpoints[$tsKey])) {
                    $mergedDeployCheckpoints[$tsKey] = $nowIsoDcp
                }
            }
        }
    }

    if ($null -ne $TimingsMs) {
        foreach ($tk in $TimingsMs.Keys) {
            $mergedTimingsMs[[string]$tk] = $TimingsMs[$tk]
        }
    }

    if ($Phase -in @('COMPLETED', 'ROLLBACK_COMPLETED')) {
        $mergedCheckpoints['completed'] = $true
        if ([string]::IsNullOrWhiteSpace([string]$mergedCheckpoints['completedAtUtc'])) {
            $mergedCheckpoints['completedAtUtc'] = (Get-Date).ToUniversalTime().ToString('o')
        }
        if ($Phase -eq 'ROLLBACK_COMPLETED') {
            $mergedDeployCheckpoints['COMPLETED'] = $true
            if ([string]::IsNullOrWhiteSpace([string]$mergedDeployCheckpoints['COMPLETEDAtUtc'])) {
                $mergedDeployCheckpoints['COMPLETEDAtUtc'] = (Get-Date).ToUniversalTime().ToString('o')
            }
        }
    }
    $trafficOpenedFlag = [bool]$mergedDeployCheckpoints['TRAFFIC_OPENED']
    if ($sameOpPrior -and $prior.PSObject.Properties['trafficOpened'] -and [bool]$prior.trafficOpened) {
        $trafficOpenedFlag = $true
        $mergedDeployCheckpoints['TRAFFIC_OPENED'] = $true
    }
    $effTxWatermark = if ($PostDeployTxBaselineCount -ge 0) {
        $PostDeployTxBaselineCount
    } elseif ($sameOpPrior -and $prior.PSObject.Properties['postDeployTxBaselineCount']) {
        [int]$prior.postDeployTxBaselineCount
    } else {
        -1
    }
    $effDbWatermark = if ($null -ne $PostDeployDbWatermark) {
        $PostDeployDbWatermark
    } elseif ($sameOpPrior -and $prior.PSObject.Properties['postDeployDbWatermark'] -and $null -ne $prior.postDeployDbWatermark) {
        ConvertFrom-GmsHashtable -InputObject $prior.postDeployDbWatermark
    } else {
        $null
    }
    $effSmokeBinding = if ($null -ne $SmokeVerificationBinding) {
        $SmokeVerificationBinding
    } elseif ($sameOpPrior -and $prior.PSObject.Properties['smokeVerificationBinding'] -and $null -ne $prior.smokeVerificationBinding) {
        ConvertFrom-GmsHashtable -InputObject $prior.smokeVerificationBinding
    } else {
        $null
    }
    $effMigVerifyMode = if (-not [string]::IsNullOrWhiteSpace($MigrationVerificationMode)) {
        $MigrationVerificationMode
    } elseif ($sameOpPrior -and $prior.PSObject.Properties['migrationVerificationMode'] -and -not [string]::IsNullOrWhiteSpace([string]$prior.migrationVerificationMode)) {
        [string]$prior.migrationVerificationMode
    } else {
        ''
    }

    $effOpId = if ($OperationId) { $OperationId } elseif ($isPriorIncomplete -and $prior.PSObject.Properties['operationId'] -and $prior.operationId) { [string]$prior.operationId } else { [System.Guid]::NewGuid().ToString('N') }
    $effPrevSha = if ($PreviousReleaseSha) { $PreviousReleaseSha } elseif ($isPriorIncomplete -and $prior.PSObject.Properties['previousReleaseSha']) { [string]$prior.previousReleaseSha } else { '' }
    $effTgtTag = if ($TargetReleaseTag) { $TargetReleaseTag } elseif ($isPriorIncomplete -and $prior.PSObject.Properties['targetReleaseTag']) { [string]$prior.targetReleaseTag } else { '' }
    $effPrevDig = if ($PreviousDigests) { $PreviousDigests } elseif ($isPriorIncomplete -and $prior.PSObject.Properties['previousDigests']) { ConvertFrom-GmsHashtable -InputObject $prior.previousDigests } else { $null }
    $effTgtDig = if ($TargetDigests) { $TargetDigests } elseif ($isPriorIncomplete -and $prior.PSObject.Properties['targetDigests']) { ConvertFrom-GmsHashtable -InputObject $prior.targetDigests } else { $null }
    $effRbMan = if ($RollbackManifestPath) { $RollbackManifestPath } elseif ($isPriorIncomplete -and $prior.PSObject.Properties['rollbackManifestPath']) { [string]$prior.rollbackManifestPath } else { '' }
    $effSnap = if ($SnapshotPath) { $SnapshotPath } elseif ($isPriorIncomplete -and $prior.PSObject.Properties['snapshotPath']) { [string]$prior.snapshotPath } else { '' }
    $effSpecPath = if (-not [string]::IsNullOrWhiteSpace($RuntimeSpecPath)) { [System.IO.Path]::GetFullPath($RuntimeSpecPath) } elseif ($isPriorIncomplete -and $prior.PSObject.Properties['runtimeSpecPath'] -and $prior.runtimeSpecPath) { [string]$prior.runtimeSpecPath } else { '' }
    $effInstallUuid = if (-not [string]::IsNullOrWhiteSpace($DbInstallationUuid)) { $DbInstallationUuid.Trim() } elseif ($null -ne $prior -and $prior.PSObject.Properties['dbInstallationUuid'] -and -not [string]::IsNullOrWhiteSpace([string]$prior.dbInstallationUuid)) { [string]$prior.dbInstallationUuid } else { '' }

    $specSha = Get-GmsFileSha256Safe -FilePath $effSpecPath
    if (-not $specSha -and $isPriorIncomplete -and $prior.PSObject.Properties['runtimeSpecSha256']) { $specSha = [string]$prior.runtimeSpecSha256 }
    $rbManSha = Get-GmsFileSha256Safe -FilePath $effRbMan
    if (-not $rbManSha -and $isPriorIncomplete -and $prior.PSObject.Properties['rollbackManifestSha256']) { $rbManSha = [string]$prior.rollbackManifestSha256 }
    $snapSha = Get-GmsFileSha256Safe -FilePath $effSnap
    if (-not $snapSha -and $isPriorIncomplete -and $prior.PSObject.Properties['snapshotSha256']) { $snapSha = [string]$prior.snapshotSha256 }

    $obj = [ordered]@{
        schemaVersion             = '2.0.0'
        operationId               = $effOpId
        operation                 = $Operation
        phase                     = $Phase
        pid                       = $PID
        stateRoot                 = [System.IO.Path]::GetFullPath($WorkspaceRoot)
        previousReleaseSha        = $effPrevSha
        targetReleaseTag          = $effTgtTag
        previousDigests           = $effPrevDig
        targetDigests             = $effTgtDig
        runtimeMode               = $RuntimeMode
        runtimeSpecPath           = $effSpecPath
        runtimeSpecSha256         = $specSha
        rollbackManifestPath      = $effRbMan
        rollbackManifestSha256    = $rbManSha
        snapshotPath              = $effSnap
        snapshotSha256            = $snapSha
        mutationStarted           = $stickyMutationStarted
        migrationStarted          = $stickyMigrationStarted
        trafficOpened             = $trafficOpenedFlag
        postDeployTxBaselineCount = $effTxWatermark
        postDeployDbWatermark     = $effDbWatermark
        smokeVerificationBinding  = $effSmokeBinding
        migrationVerificationMode = $effMigVerifyMode
        dbInstallationUuid        = $effInstallUuid
        checkpoints               = $mergedCheckpoints
        deploymentCheckpoints     = $mergedDeployCheckpoints
        timingsMs                 = $mergedTimingsMs
        notes                     = (ConvertTo-GmsRedactedDiagnostic -Text $Notes)
        updatedAtUtc              = (Get-Date).ToUniversalTime().ToString('o')
    }
    return (Write-GmsAtomicJsonFile -Path $ledgerPath -Data $obj -Depth 10 -RestrictAcl)
}

function Write-GmsPreparedReleaseArtifact {
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceRoot,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$PreparedData
    )
    $path = Join-Path (Get-GmsLockDirectory -WorkspaceRoot $WorkspaceRoot) 'deploy-prepared.json'
    return (Write-GmsAtomicJsonFile -Path $path -Data $PreparedData -Depth 12 -RestrictAcl)
}

function Get-GmsPreparedReleaseArtifact {
    param([Parameter(Mandatory = $true)][string]$WorkspaceRoot)
    $path = Join-Path (Get-GmsLockDirectory -WorkspaceRoot $WorkspaceRoot) 'deploy-prepared.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try {
        return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch {
        throw "CRITICAL PREPARED ARTIFACT CORRUPTION: Unable to parse '$path': $($_.Exception.Message)"
    }
}

function Write-GmsMigratorExecutionState {
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceRoot,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$MigratorState
    )
    $path = Join-Path (Get-GmsLockDirectory -WorkspaceRoot $WorkspaceRoot) 'migrator-state.json'
    return (Write-GmsAtomicJsonFile -Path $path -Data $MigratorState -Depth 8 -RestrictAcl)
}

function Get-GmsMigratorExecutionState {
    param([Parameter(Mandatory = $true)][string]$WorkspaceRoot)
    $path = Join-Path (Get-GmsLockDirectory -WorkspaceRoot $WorkspaceRoot) 'migrator-state.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try {
        return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch {
        throw "CRITICAL MIGRATOR STATE CORRUPTION: Unable to parse '$path': $($_.Exception.Message)"
    }
}

function Resolve-GmsDeploymentRecoveryDecision {
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceRoot,
        [Parameter(Mandatory = $false)]$Ledger = $null,
        [Parameter(Mandatory = $false)]$MigratorState = $null,
        [Parameter(Mandatory = $false)][bool]$MigratorContainerRunning = $false,
        [Parameter(Mandatory = $false)][bool]$DbAdvisoryLockHeld = $false,
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$DbMigrationStatus = $null,
        [Parameter(Mandatory = $false)][int]$CurrentLiveTxCount = -1,
        [Parameter(Mandatory = $false)][System.Collections.IDictionary]$CurrentLiveDbWatermark = $null,
        [Parameter(Mandatory = $false)][bool]$MaintenanceActivePresent = $true
    )
    if ($null -eq $Ledger) {
        $Ledger = Get-GmsRuntimeLedger -WorkspaceRoot $WorkspaceRoot
    }
    if ($null -eq $MigratorState) {
        try { $MigratorState = Get-GmsMigratorExecutionState -WorkspaceRoot $WorkspaceRoot } catch { $MigratorState = $null }
    }

    if ($null -eq $Ledger) {
        if ($MigratorContainerRunning -or $DbAdvisoryLockHeld) {
            return [PSCustomObject]@{
                Scenario                  = 'MIGRATION_STILL_RUNNING'
                RecommendedAction         = 'MonitorMigrator'
                ProhibitAutoDbRestore     = $true
                ProhibitDuplicateMigrator = $true
                KeepMaintenanceActive     = $true
                Reason                    = 'Orphaned running migrator container or PostgreSQL advisory lock detected without runtime-ledger; monitor active process before taking action.'
            }
        }
        return [PSCustomObject]@{
            Scenario                  = 'NONE'
            RecommendedAction         = 'None'
            ProhibitAutoDbRestore     = $false
            ProhibitDuplicateMigrator = $false
            KeepMaintenanceActive     = $false
            Reason                    = 'No runtime ledger present.'
        }
    }

    $phase = if ($Ledger.PSObject.Properties['phase']) { [string]$Ledger.phase } else { '' }
    $mutStarted = ($Ledger.PSObject.Properties['mutationStarted'] -and [bool]$Ledger.mutationStarted)
    $migStarted = ($Ledger.PSObject.Properties['migrationStarted'] -and [bool]$Ledger.migrationStarted)
    $trafficOpenedLedger = ($Ledger.PSObject.Properties['trafficOpened'] -and [bool]$Ledger.trafficOpened)
    $txBaseline = if ($Ledger.PSObject.Properties['postDeployTxBaselineCount']) { [int]$Ledger.postDeployTxBaselineCount } else { -1 }

    $dcp = if ($Ledger.PSObject.Properties['deploymentCheckpoints']) { $Ledger.deploymentCheckpoints } else { $null }
    $getDcp = {
        param([string]$K)
        return ($null -ne $dcp -and $dcp.PSObject.Properties[$K] -and [bool]$dcp.$K)
    }

    $wmChangedReason = ''
    if ($Ledger.PSObject.Properties['postDeployDbWatermark'] -and $null -ne $Ledger.postDeployDbWatermark -and $null -ne $CurrentLiveDbWatermark) {
        $baseWm = $Ledger.postDeployDbWatermark
        foreach ($wmKey in @('transactionCount', 'maxTransactionUpdatedAt', 'statusHistoryCount', 'attachmentCount', 'maxAttachmentCreatedAt', 'activityLogCount', 'maxActivityLogCreatedAt')) {
            if ($baseWm.PSObject.Properties[$wmKey] -and $CurrentLiveDbWatermark.Contains($wmKey)) {
                $bVal = [string]$baseWm.$wmKey
                $cVal = [string]$CurrentLiveDbWatermark[$wmKey]
                if ($bVal -ne '' -and $cVal -ne '' -and $bVal -ne $cVal) {
                    $wmChangedReason = "$wmKey changed ('$bVal' -> '$cVal')"
                    break
                }
            }
        }
    }
    $effCurTx = if ($CurrentLiveTxCount -ge 0) {
        $CurrentLiveTxCount
    } elseif ($null -ne $CurrentLiveDbWatermark -and $CurrentLiveDbWatermark.Contains('transactionCount')) {
        [int]$CurrentLiveDbWatermark['transactionCount']
    } else {
        -1
    }
    $completedWithoutMaint = ((& $getDcp 'COMPLETED') -and (-not $MaintenanceActivePresent))
    $hasNewTxAfterResume = ($trafficOpenedLedger -or (& $getDcp 'TRAFFIC_OPENED') -or $completedWithoutMaint -or ($txBaseline -ge 0 -and $effCurTx -ge 0 -and $effCurTx -ne $txBaseline) -or (-not [string]::IsNullOrWhiteSpace($wmChangedReason)))
    if ($hasNewTxAfterResume) {
        $extraNote = if ($wmChangedReason) { "; $wmChangedReason" } elseif ($completedWithoutMaint) { "; maintenance marker released after COMPLETED checkpoint" } else { '' }
        return [PSCustomObject]@{
            Scenario                  = 'POST_TRAFFIC_FAILURE'
            RecommendedAction         = 'PreserveTransactionsNoRestore'
            ProhibitAutoDbRestore     = $true
            ProhibitDuplicateMigrator = $true
            KeepMaintenanceActive     = ($phase -notin @('COMPLETED', 'ROLLBACK_COMPLETED'))
            Reason                    = "Production traffic already opened or database activity/transactions changed (baseline=$txBaseline, current=$effCurTx$extraNote). Automatic pre-deployment database restoration is UNCONDITIONALLY PROHIBITED to preserve live transactions."
        }
    }

    if ($phase -in @('COMPLETED', 'ROLLBACK_COMPLETED')) {
        return [PSCustomObject]@{
            Scenario                  = 'ALREADY_COMPLETED'
            RecommendedAction         = 'None'
            ProhibitAutoDbRestore     = $false
            ProhibitDuplicateMigrator = $false
            KeepMaintenanceActive     = $false
            Reason                    = "Last operation already finalized cleanly (Phase=$phase)."
        }
    }

    if (-not $mutStarted -and -not (& $getDcp 'MAINTENANCE_ACTIVE')) {
        return [PSCustomObject]@{
            Scenario                  = 'PRE_MUTATION_FAILURE'
            RecommendedAction         = 'AbortClean'
            ProhibitAutoDbRestore     = $true
            ProhibitDuplicateMigrator = $false
            KeepMaintenanceActive     = $false
            Reason                    = 'Failure occurred before production mutation or maintenance activation; existing production remains operational.'
        }
    }

    if ($MigratorContainerRunning -or $DbAdvisoryLockHeld) {
        return [PSCustomObject]@{
            Scenario                  = 'MIGRATION_STILL_RUNNING'
            RecommendedAction         = 'MonitorMigrator'
            ProhibitAutoDbRestore     = $true
            ProhibitDuplicateMigrator = $true
            KeepMaintenanceActive     = $true
            Reason                    = 'Migration process or PostgreSQL advisory lock is still active; monitor running container rather than spawning a duplicate migrator or killing blindly.'
        }
    }

    $migCompletedCheckpoint = (& $getDcp 'MIGRATION_COMPLETED') -or ($phase -in @('MIGRATION_DONE', 'MIGRATION_COMPLETED', 'MIGRATION_VERIFIED', 'CONTAINERS_SWITCHED', 'HEALTH_VERIFIED'))
    $migVerifiedCheckpoint = (& $getDcp 'MIGRATION_VERIFIED')
    $dbExactTarget = ($null -ne $DbMigrationStatus -and $DbMigrationStatus.Contains('MatchesExpected') -and [bool]$DbMigrationStatus['MatchesExpected'] -and [int]$DbMigrationStatus['UnfinishedCount'] -eq 0)

    if (-not $migStarted -and -not $migCompletedCheckpoint) {
        return [PSCustomObject]@{
            Scenario                  = 'POST_FREEZE_PRE_MIGRATION'
            RecommendedAction         = 'ResumePreMigration'
            ProhibitAutoDbRestore     = $true
            ProhibitDuplicateMigrator = $false
            KeepMaintenanceActive     = $true
            Reason                    = 'Failure occurred after writer freeze but before database migration started; restore prior compatible app availability or re-run pre-migration commit without DB restore.'
        }
    }

    if (-not $migCompletedCheckpoint -and -not $dbExactTarget) {
        return [PSCustomObject]@{
            Scenario                  = 'MIGRATION_PARTIAL_OR_FAILED'
            RecommendedAction         = 'ReconcileOrRecover'
            ProhibitAutoDbRestore     = $false
            ProhibitDuplicateMigrator = $false
            KeepMaintenanceActive     = $true
            Reason                    = 'Database migration did not reach MIGRATION_COMPLETED and live _prisma_migrations does not match verified target inventory. Keep maintenance active; inspect DB state before forward completion or controlled DB recovery.'
        }
    }

    # From here forward, migration IS completed (either durable checkpoint or verified DB inventory)!
    if ((& $getDcp 'SMOKE_VERIFIED') -and -not (& $getDcp 'TRAFFIC_OPENED')) {
        return [PSCustomObject]@{
            Scenario                  = 'ALL_GATES_PASSED_FINALIZATION_INTERRUPTED'
            RecommendedAction         = 'ForwardResume'
            ProhibitAutoDbRestore     = $true
            ProhibitDuplicateMigrator = $true
            KeepMaintenanceActive     = $true
            Reason                    = 'All verification gates including strict smoke passed prior to interruption; resume release metadata reconciliation and controlled maintenance release without repeating migrations or restoring DB.'
        }
    }

    if ((& $getDcp 'BACKEND_HEALTHY') -and (& $getDcp 'FRONTEND_HEALTHY') -and -not (& $getDcp 'SMOKE_VERIFIED')) {
        return [PSCustomObject]@{
            Scenario                  = 'APP_HEALTHY_SMOKE_FAILED'
            RecommendedAction         = 'ForwardResume'
            ProhibitAutoDbRestore     = $true
            ProhibitDuplicateMigrator = $true
            KeepMaintenanceActive     = $true
            Reason                    = 'Application services became healthy but auth/strict smoke gate failed or was interrupted; retry non-destructive auth/smoke verification and finalization without repeating migrations or restoring DB.'
        }
    }

    $verNote = if ($migVerifiedCheckpoint) { 'MIGRATION_VERIFIED' } else { 'MIGRATION_COMPLETED' }
    return [PSCustomObject]@{
        Scenario                  = 'MIGRATION_COMPLETED_APP_PENDING'
        RecommendedAction         = 'ForwardResume'
        ProhibitAutoDbRestore     = $true
        ProhibitDuplicateMigrator = $true
        KeepMaintenanceActive     = $true
        Reason                    = "Database migration already completed ($verNote / DB inventory matches); prioritize forward-resume (-Action Resume) using compatible target images without unnecessary DB restore."
    }
}

function Set-GmsActiveReleasePointer {
    param(
        [Parameter(Mandatory = $true)][string]$StateRoot,
        [Parameter(Mandatory = $true)][string]$ReleaseTag,
        [Parameter(Mandatory = $true)][string]$GitSha,
        [Parameter(Mandatory = $true)][string]$RuntimeMode,
        [Parameter(Mandatory = $false)][string]$BackendDigest = '',
        [Parameter(Mandatory = $false)][string]$FrontendDigest = '',
        [Parameter(Mandatory = $false)][string]$MigratorDigest = '',
        [Parameter(Mandatory = $false)][string]$RuntimeSpecPath = ''
    )
    $stateDir = Join-Path -Path $StateRoot -ChildPath 'state'
    if (-not (Test-Path -LiteralPath $stateDir -PathType Container)) {
        New-Item -Path $stateDir -ItemType Directory -Force | Out-Null
    }
    $pointerPath = Join-Path -Path $stateDir -ChildPath 'active-release.json'
    $tmpPath = "$pointerPath.tmp"
    $obj = [ordered]@{
        schemaVersion     = '1.0.0'
        releaseTag        = $ReleaseTag
        gitSha            = $GitSha
        runtimeMode       = $RuntimeMode
        runtimeSpecSha256 = (Get-GmsFileSha256Safe -FilePath $RuntimeSpecPath)
        digests           = [ordered]@{
            backend  = $BackendDigest
            frontend = $FrontendDigest
            migrator = $MigratorDigest
        }
        updatedAtUtc      = (Get-Date).ToUniversalTime().ToString('o')
    }
    $json = $obj | ConvertTo-Json -Depth 6
    Set-Content -LiteralPath $tmpPath -Value $json -Encoding UTF8
    Move-Item -LiteralPath $tmpPath -Destination $pointerPath -Force
    return $pointerPath
}

function Get-GmsRuntimeLedger {
    param([Parameter(Mandatory = $true)][string]$WorkspaceRoot)
    $ledgerPath = Join-Path -Path (Get-GmsLockDirectory -WorkspaceRoot $WorkspaceRoot) -ChildPath 'runtime-ledger.json'
    if (-not (Test-Path -LiteralPath $ledgerPath -PathType Leaf)) {
        return $null
    }
    try {
        return (Get-Content -LiteralPath $ledgerPath -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch {
        throw "CRITICAL LEDGER CORRUPTION: Unable to parse runtime ledger '$ledgerPath': $($_.Exception.Message)"
    }
}

function Assert-GmsRecoveryLedgerBinding {
    param(
        [Parameter(Mandatory = $true)]$Ledger,
        [Parameter(Mandatory = $true)][string]$RuntimeSpecPath,
        [Parameter(Mandatory = $false)][string]$OperatorPreviousReleaseTag = '',
        [Parameter(Mandatory = $false)][string]$OperatorPreviousBackendDigest = '',
        [Parameter(Mandatory = $false)][string]$OperatorPreviousFrontendDigest = '',
        [Parameter(Mandatory = $false)][string]$OperatorPreviousMigratorDigest = '',
        [Parameter(Mandatory = $false)][string]$OperatorRollbackManifestPath = '',
        [Parameter(Mandatory = $false)][string]$OperatorExpectedInstallationUuid = ''
    )
    if ($null -eq $Ledger) {
        throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Runtime recovery ledger is missing."
    }
    $ledgerOpId = if ($Ledger.PSObject.Properties['operationId']) { [string]$Ledger.operationId } else { '' }
    if ([string]::IsNullOrWhiteSpace($ledgerOpId)) {
        throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Recovery ledger is missing mandatory 'operationId'."
    }

    # 1. Runtime specification checksum MUST exist on ledger and match active runtime spec on disk
    $ledgerSpecHash = if ($Ledger.PSObject.Properties['runtimeSpecSha256']) { [string]$Ledger.runtimeSpecSha256 } else { '' }
    if ([string]::IsNullOrWhiteSpace($ledgerSpecHash) -or $ledgerSpecHash -notmatch '^[a-fA-F0-9]{64}$') {
        throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Recovery ledger missing valid 'runtimeSpecSha256' checksum."
    }
    if ([string]::IsNullOrWhiteSpace($RuntimeSpecPath) -or -not (Test-Path -LiteralPath $RuntimeSpecPath -PathType Leaf)) {
        throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Runtime specification '$RuntimeSpecPath' missing during recovery."
    }
    $actualSpecHash = Get-GmsFileSha256Safe -FilePath $RuntimeSpecPath
    if ($actualSpecHash -ne $ledgerSpecHash.ToLowerInvariant()) {
        throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Runtime specification SHA-256 mismatch against ledger (Ledger='$ledgerSpecHash', Actual='$actualSpecHash' at '$RuntimeSpecPath')."
    }

    # 2. Previous release SHA MUST exist on ledger, cannot be mutable stable/latest, and operator override cannot diverge
    $ledgerPrevSha = if ($Ledger.PSObject.Properties['previousReleaseSha']) { [string]$Ledger.previousReleaseSha } else { '' }
    if ([string]::IsNullOrWhiteSpace($ledgerPrevSha) -or $ledgerPrevSha -in @('stable', 'latest')) {
        throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Recovery ledger previousReleaseSha ('$ledgerPrevSha') is missing or uses prohibited mutable tag."
    }
    if (-not [string]::IsNullOrWhiteSpace($OperatorPreviousReleaseTag)) {
        if ($OperatorPreviousReleaseTag -in @('stable', 'latest')) {
            throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Mutable fallback tag '$OperatorPreviousReleaseTag' is strictly forbidden during recovery."
        }
        if ($OperatorPreviousReleaseTag -ne $ledgerPrevSha) {
            throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Operator -PreviousReleaseTag '$OperatorPreviousReleaseTag' mismatches durable ledger previousReleaseSha '$ledgerPrevSha'."
        }
    }

    # 3. Previous immutable digests MUST exist in ledger and reject any mismatched operator override
    $resolvedDigs = @{}
    foreach ($svc in @('backend', 'frontend', 'migrator')) {
        $lDig = if ($Ledger.PSObject.Properties['previousDigests'] -and $Ledger.previousDigests -and $Ledger.previousDigests.PSObject.Properties[$svc]) { [string]$Ledger.previousDigests.$svc } else { '' }
        if ([string]::IsNullOrWhiteSpace($lDig) -or $lDig -notmatch '^sha256:[a-fA-F0-9]{64}$') {
            throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Recovery ledger missing valid immutable previousDigests.$svc ('$lDig')."
        }
        $resolvedDigs[$svc] = $lDig
    }
    if (-not [string]::IsNullOrWhiteSpace($OperatorPreviousBackendDigest) -and $OperatorPreviousBackendDigest -ne $resolvedDigs['backend']) {
        throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Operator -PreviousBackendDigest '$OperatorPreviousBackendDigest' mismatches ledger '$($resolvedDigs['backend'])'."
    }
    if (-not [string]::IsNullOrWhiteSpace($OperatorPreviousFrontendDigest) -and $OperatorPreviousFrontendDigest -ne $resolvedDigs['frontend']) {
        throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Operator -PreviousFrontendDigest '$OperatorPreviousFrontendDigest' mismatches ledger '$($resolvedDigs['frontend'])'."
    }
    if (-not [string]::IsNullOrWhiteSpace($OperatorPreviousMigratorDigest) -and $OperatorPreviousMigratorDigest -ne $resolvedDigs['migrator']) {
        throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Operator -PreviousMigratorDigest '$OperatorPreviousMigratorDigest' mismatches ledger '$($resolvedDigs['migrator'])'."
    }

    # 4. Rollback snapshot integrity check when snapshot recorded on ledger
    $ledgerSnapPath = if ($Ledger.PSObject.Properties['snapshotPath']) { [string]$Ledger.snapshotPath } else { '' }
    $ledgerSnapSha = if ($Ledger.PSObject.Properties['snapshotSha256']) { [string]$Ledger.snapshotSha256 } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($ledgerSnapPath)) {
        if ([string]::IsNullOrWhiteSpace($ledgerSnapSha) -or $ledgerSnapSha -notmatch '^[a-fA-F0-9]{64}$') {
            throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Recovery ledger snapshotPath '$ledgerSnapPath' is missing valid snapshotSha256."
        }
        if (-not (Test-Path -LiteralPath $ledgerSnapPath -PathType Leaf)) {
            throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Rollback snapshot '$ledgerSnapPath' referenced by ledger is missing on disk."
        }
        $actualSnapSha = Get-GmsFileSha256Safe -FilePath $ledgerSnapPath
        if ($actualSnapSha -ne $ledgerSnapSha.ToLowerInvariant()) {
            throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Rollback snapshot SHA-256 mismatch (Ledger='$ledgerSnapSha', Actual='$actualSnapSha')."
        }
    }

    # 5. DB Installation UUID mismatch rejection
    $ledgerUuid = if ($Ledger.PSObject.Properties['dbInstallationUuid']) { [string]$Ledger.dbInstallationUuid } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($OperatorExpectedInstallationUuid) -and -not [string]::IsNullOrWhiteSpace($ledgerUuid) -and ($OperatorExpectedInstallationUuid -ne $ledgerUuid)) {
        throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Operator -ExpectedInstallationUuid '$OperatorExpectedInstallationUuid' mismatches ledger dbInstallationUuid '$ledgerUuid'."
    }

    # 6. Post-migration rollback manifest checksum + path binding
    $resolvedRbManifest = if ($Ledger.PSObject.Properties['rollbackManifestPath']) { [string]$Ledger.rollbackManifestPath } else { '' }
    $ledgerRbSha = if ($Ledger.PSObject.Properties['rollbackManifestSha256']) { [string]$Ledger.rollbackManifestSha256 } else { '' }
    $migStarted = ($Ledger.PSObject.Properties['migrationStarted'] -and [bool]$Ledger.migrationStarted)
    if ($migStarted) {
        if ([string]::IsNullOrWhiteSpace($resolvedRbManifest) -or -not (Test-Path -LiteralPath $resolvedRbManifest -PathType Leaf)) {
            throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): migrationStarted=true, but backup rollback manifest '$resolvedRbManifest' is missing! Maintenance freeze preserved and writers remain stopped."
        }
        if (-not [string]::IsNullOrWhiteSpace($OperatorRollbackManifestPath)) {
            $normOpMan = [System.IO.Path]::GetFullPath($OperatorRollbackManifestPath)
            $normLedMan = [System.IO.Path]::GetFullPath($resolvedRbManifest)
            if ($normOpMan -ne $normLedMan) {
                throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Operator -RollbackManifestPath '$normOpMan' mismatches durable ledger rollbackManifestPath '$normLedMan'."
            }
        }
        if ([string]::IsNullOrWhiteSpace($ledgerRbSha) -or $ledgerRbSha -notmatch '^[a-fA-F0-9]{64}$') {
            throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): migrationStarted=true, but rollbackManifestSha256 is missing/invalid in recovery ledger (fail-closed against unverified manifest)."
        }
        try {
            [void](Get-Content -LiteralPath $resolvedRbManifest -Raw -Encoding UTF8 | ConvertFrom-Json)
        } catch {
            throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Rollback manifest '$resolvedRbManifest' is unreadable/corrupt: $($_.Exception.Message)."
        }
        $actualRbSha = Get-GmsFileSha256Safe -FilePath $resolvedRbManifest
        if ($actualRbSha -ne $ledgerRbSha.ToLowerInvariant()) {
            throw "CRITICAL RECOVERY HARD STOP (P0-04 / FIX G): Rollback manifest SHA-256 mismatch (Expected='$ledgerRbSha', Actual='$actualRbSha'). Maintenance freeze preserved."
        }
    }

    return [PSCustomObject]@{
        OperationId            = $ledgerOpId
        PreviousReleaseSha     = $ledgerPrevSha
        PreviousBackendDigest  = $resolvedDigs['backend']
        PreviousFrontendDigest = $resolvedDigs['frontend']
        PreviousMigratorDigest = $resolvedDigs['migrator']
        RollbackManifestPath   = $resolvedRbManifest
        DbInstallationUuid     = $ledgerUuid
        RuntimeSpecSha256      = $ledgerSpecHash
        MigrationStarted       = [bool]$migStarted
        MutationStarted        = ($Ledger.PSObject.Properties['mutationStarted'] -and [bool]$Ledger.mutationStarted)
        Phase                  = $(if ($Ledger.PSObject.Properties['phase']) { [string]$Ledger.phase } else { '' })
        Checkpoints            = $(if ($Ledger.PSObject.Properties['checkpoints'] -and $Ledger.checkpoints) { $Ledger.checkpoints } else { $null })
    }
}

function Resolve-GmsRecoveryResumePlan {
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceRoot,
        [Parameter(Mandatory = $false)][string]$OperationId = '',
        [Parameter(Mandatory = $false)][string]$RollbackManifestPath = '',
        [Parameter(Mandatory = $false)][bool]$RequireDbRollback = $false
    )
    $maintDir = Get-GmsLockDirectory -WorkspaceRoot $WorkspaceRoot
    $recPath = Join-Path -Path $maintDir -ChildPath 'recovery-state.json'
    $runtimeLedger = Get-GmsRuntimeLedger -WorkspaceRoot $WorkspaceRoot
    $ledgerDbVerified = ($null -ne $runtimeLedger -and $runtimeLedger.PSObject.Properties['checkpoints'] -and $runtimeLedger.checkpoints -and $runtimeLedger.checkpoints.PSObject.Properties['dbRestoreVerified'] -and [bool]$runtimeLedger.checkpoints.dbRestoreVerified)

    [string]$expectedBackupId = ''
    if (-not [string]::IsNullOrWhiteSpace($RollbackManifestPath) -and (Test-Path -LiteralPath $RollbackManifestPath -PathType Leaf)) {
        try {
            $manObj = Get-Content -LiteralPath $RollbackManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($manObj -and $manObj.PSObject.Properties['backupId']) {
                $expectedBackupId = [string]$manObj.backupId
            }
        } catch {
            throw "CRITICAL RECOVERY HARD STOP: Failed reading backup manifest '$RollbackManifestPath': $($_.Exception.Message)"
        }
    }

    if (Test-Path -LiteralPath $recPath -PathType Leaf) {
        $recRaw = Get-Content -LiteralPath $recPath -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($recRaw)) {
            throw "CRITICAL RECOVERY HARD STOP: Recovery ledger '$recPath' is empty/corrupt. Manual reconciliation required."
        }
        try {
            $rec = $recRaw | ConvertFrom-Json
        } catch {
            throw "CRITICAL RECOVERY HARD STOP: Recovery ledger '$recPath' contains corrupt JSON: $($_.Exception.Message)"
        }
        if (-not $rec -or -not $rec.PSObject.Properties['recoveryOperationId'] -or [string]::IsNullOrWhiteSpace([string]$rec.recoveryOperationId)) {
            throw "CRITICAL RECOVERY HARD STOP: Recovery ledger '$recPath' is missing recoveryOperationId. Manual reconciliation required."
        }
        $recOpId = [string]$rec.recoveryOperationId
        $recStatus = if ($rec.PSObject.Properties['status']) { [string]$rec.status } else { '' }
        $recDbExecuted = ($rec.PSObject.Properties['dbRestoreExecuted'] -and [bool]$rec.dbRestoreExecuted)
        $recBackupId = if ($rec.PSObject.Properties['backupId']) { [string]$rec.backupId } else { '' }

        if ($recStatus -in @('RESTORING', 'UPLOADS_PROMOTING', 'RESTORED')) {
            throw "CRITICAL RECOVERY HARD STOP: Recovery operation [$recOpId] is in ambiguous/unverified state [$recStatus] in '$recPath'. Both duplicate database restore and verification-only resume are prohibited until manual database reconciliation."
        }

        if ($recStatus -eq 'VERIFIED' -or $recDbExecuted) {
            if ($recStatus -ne 'VERIFIED') {
                throw "CRITICAL RECOVERY HARD STOP: Recovery operation [$recOpId] shows dbRestoreExecuted=$recDbExecuted with status '$recStatus' (!= VERIFIED). Manual reconciliation required."
            }
            if (-not [string]::IsNullOrWhiteSpace($OperationId) -and $recOpId -ne $OperationId) {
                throw "CRITICAL RECOVERY HARD STOP: Duplicate live restoration prevented. Recovery ledger '$recPath' already verified database restore under durable operationId [$recOpId] (different from requested [$OperationId]). Manual reconciliation or resuming durable operationId [$recOpId] is required."
            }
            if (-not [string]::IsNullOrWhiteSpace($expectedBackupId) -and -not [string]::IsNullOrWhiteSpace($recBackupId) -and $recBackupId -ne $expectedBackupId) {
                throw "CRITICAL RECOVERY HARD STOP: Recovery ledger backupId '$recBackupId' mismatches rollback manifest backupId '$expectedBackupId'."
            }
            return [PSCustomObject]@{
                Mode                  = 'VerificationOnlyResume'
                SkipDatabaseRestore   = $true
                RecoveryOperationId   = $recOpId
                BackupId              = $recBackupId
                Reason                = "recovery-state.json is VERIFIED (dbRestoreExecuted=true) for durable operation [$recOpId]"
            }
        }
    }

    if ($ledgerDbVerified) {
        throw "CRITICAL RECOVERY HARD STOP: runtime-ledger.json records dbRestoreVerified=true, yet recovery-state.json is missing or not VERIFIED. Refusing automatic restore or blind resume until reconciled."
    }

    $mode = if ($RequireDbRollback -or -not [string]::IsNullOrWhiteSpace($RollbackManifestPath)) { 'FullRecovery' } else { 'ImageOnlyRollback' }
    return [PSCustomObject]@{
        Mode                = $mode
        SkipDatabaseRestore = $false
        RecoveryOperationId = $OperationId
        BackupId            = $expectedBackupId
        Reason              = 'Database restore required and not yet executed'
    }
}

function Complete-GmsRecoveryStateArchive {
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceRoot,
        [Parameter(Mandatory = $false)][string]$OperationId = ''
    )
    $maintDir = Get-GmsLockDirectory -WorkspaceRoot $WorkspaceRoot
    $recPath = Join-Path -Path $maintDir -ChildPath 'recovery-state.json'
    if (Test-Path -LiteralPath $recPath -PathType Leaf) {
        $suffix = if (-not [string]::IsNullOrWhiteSpace($OperationId)) { $OperationId } else { (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ') }
        $dest = Join-Path -Path $maintDir -ChildPath "recovery-state.${suffix}.completed.json"
        Move-Item -LiteralPath $recPath -Destination $dest -Force
        Protect-GmsRestrictedFileAcl -FilePath $dest
        return $dest
    }
    return ''
}

function Clear-GmsRuntimeLedger {
    param([Parameter(Mandatory = $true)][string]$WorkspaceRoot)
    $ledgerPath = Join-Path -Path (Get-GmsLockDirectory -WorkspaceRoot $WorkspaceRoot) -ChildPath 'runtime-ledger.json'
    if (Test-Path -LiteralPath $ledgerPath -PathType Leaf) {
        Remove-Item -LiteralPath $ledgerPath -Force -ErrorAction SilentlyContinue
    }
}

function Protect-GmsRestrictedFileAcl {
    param([Parameter(Mandatory = $true)][string]$FilePath)
    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { return }
    if (Test-GmsIsWindows) {
        try {
            $acl = New-Object System.Security.AccessControl.FileSecurity
            $acl.SetAccessRuleProtection($true, $false)
            $currentIdentity = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
            $adminsSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
            $systemSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
            foreach ($sid in @($currentIdentity, $adminsSid, $systemSid)) {
                $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                    $sid,
                    [System.Security.AccessControl.FileSystemRights]::FullControl,
                    [System.Security.AccessControl.AccessControlType]::Allow
                )
                $acl.AddAccessRule($rule)
            }
            Set-Acl -LiteralPath $FilePath -AclObject $acl
        } catch {
            Write-Warning "Failed setting restricted Windows ACL on '$FilePath': $($_.Exception.Message)"
        }
    } else {
        try { & chmod 600 $FilePath 2>$null } catch {}
    }
}

function ConvertTo-GmsSanitizedEnvMap {
    param([Parameter(Mandatory = $false)][string[]]$EnvEntries = @())
    $out = [ordered]@{}
    foreach ($entry in $EnvEntries) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        $idx = $entry.IndexOf('=')
        if ($idx -le 0) { continue }
        $k = $entry.Substring(0, $idx)
        $v = $entry.Substring($idx + 1)
        if ($k -match '(?i)(SECRET|PASSWORD|PASS|TOKEN|PRIVATE_KEY|SIGNING_KEY|DATABASE_URL|DSN|AUTH|CREDENTIAL|COOKIE)') {
            $out[$k] = '***REDACTED***'
        } else {
            $out[$k] = $v
        }
    }
    return $out
}

function New-GmsRollbackSnapshot {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Spec,
        [Parameter(Mandatory = $true)][string]$WorkspaceRoot,
        [Parameter(Mandatory = $false)][string]$SnapshotPath = '',
        [Parameter(Mandatory = $false)][scriptblock]$DockerExecutor = $null
    )
    $releasesDir = Join-Path -Path $WorkspaceRoot -ChildPath 'deploy\releases'
    if (-not (Test-Path -LiteralPath $releasesDir -PathType Container)) {
        New-Item -Path $releasesDir -ItemType Directory -Force | Out-Null
    }
    if ([string]::IsNullOrWhiteSpace($SnapshotPath)) {
        $ts = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
        $SnapshotPath = Join-Path -Path $releasesDir -ChildPath "rollback-snapshot-$ts.json"
    }

    $servicesState = [ordered]@{}
    foreach ($svcKey in $Spec['services'].Keys) {
        $svc = $Spec['services'][$svcKey]
        $cname = [string]$svc['containerName']
        $inspectRaw = ""
        $exitCode = 1
        if ($DockerExecutor) {
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                $inspectRaw = (& $DockerExecutor ([string[]]@('inspect', $cname)) 2>$null | Out-String)
                $exitCode = $LASTEXITCODE
            } finally { $ErrorActionPreference = $prevEap }
        } else {
            $insProc = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('inspect', $cname) -TimeoutMs 15000
            $inspectRaw = [string]$insProc.Stdout
            $exitCode = [int]$insProc.ExitCode
        }
        if ($exitCode -ne 0 -or [string]::IsNullOrWhiteSpace($inspectRaw)) {
            $servicesState[$svcKey] = [ordered]@{ containerName = $cname; present = $false }
            continue
        }
        $cObj = Get-GmsFirstJsonItem -JsonText $inspectRaw
        if ($null -eq $cObj) {
            $servicesState[$svcKey] = [ordered]@{ containerName = $cname; present = $false }
            continue
        }
        $mountsSummary = @()
        if ($cObj.PSObject.Properties['Mounts'] -and $cObj.Mounts) {
            foreach ($m in $cObj.Mounts) {
                $mountsSummary += [ordered]@{
                    type        = [string]$m.Type
                    name        = if ($m.PSObject.Properties['Name']) { [string]$m.Name } else { '' }
                    source      = [string]$m.Source
                    destination = [string]$m.Destination
                    rw          = [bool]$m.RW
                }
            }
        }
        $safeLabels = [ordered]@{}
        if ($cObj.Config -and $cObj.Config.Labels) {
            foreach ($lp in $cObj.Config.Labels.PSObject.Properties) {
                if ($lp.Name -match '^(com\.gms\.|org\.opencontainers\.image\.|com\.docker\.compose\.project|com\.docker\.compose\.service)') {
                    $safeLabels[$lp.Name] = [string]$lp.Value
                }
            }
        }
        $repoDigests = @()
        try {
            $imgRef = [string]$cObj.Config.Image
            $rdExit = 1
            $rdRaw = ''
            if ($DockerExecutor) {
                $rdRaw = (& $DockerExecutor ([string[]]@('image', 'inspect', '--format', '{{json .RepoDigests}}', $imgRef)) | Out-String).Trim()
                $rdExit = $LASTEXITCODE
            } else {
                $rdProc = Invoke-GmsNativeProcess -FilePath 'docker' -ArgumentList @('image', 'inspect', '--format', '{{json .RepoDigests}}', $imgRef) -TimeoutMs 10000
                $rdExit = [int]$rdProc.ExitCode
                $rdRaw = [string]$rdProc.Stdout.Trim()
            }
            if ($rdExit -eq 0 -and -not [string]::IsNullOrWhiteSpace($rdRaw)) {
                $repoDigests = @($rdRaw | ConvertFrom-Json)
            }
        } catch {}

        $servicesState[$svcKey] = [ordered]@{
            containerName = $cname
            present       = $true
            status        = [string]$cObj.State.Status
            image         = [string]$cObj.Config.Image
            imageId       = [string]$cObj.Image
            repoDigests   = $repoDigests
            mounts        = $mountsSummary
            labels        = $safeLabels
            sanitizedEnv  = ConvertTo-GmsSanitizedEnvMap -EnvEntries @($cObj.Config.Env)
        }
    }

    $snapObj = [ordered]@{
        schemaVersion = '1.0.0'
        projectName   = [string]$Spec['projectName']
        environmentId = if ($Spec.Contains('environmentId')) { [string]$Spec['environmentId'] } else { '' }
        capturedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
        sanitized     = $true
        services      = $servicesState
    }
    $json = $snapObj | ConvertTo-Json -Depth 10
    $tmp = "$SnapshotPath.tmp"
    Set-Content -LiteralPath $tmp -Value $json -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $SnapshotPath -Force
    Protect-GmsRestrictedFileAcl -FilePath $SnapshotPath
    return $SnapshotPath
}

function Assert-GmsExistingMountsAndVolumes {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Spec,
        [Parameter(Mandatory = $false)][switch]$SkipHostPathCheck,
        [Parameter(Mandatory = $false)][scriptblock]$DockerExecutor = $null,
        [Parameter(Mandatory = $false)][string]$DockerBinary = 'docker'
    )
    $resolvedVolumes = $Spec['resolvedVolumes']
    $issues = New-Object System.Collections.Generic.List[string]

    foreach ($vk in $resolvedVolumes.Keys) {
        $vol = $resolvedVolumes[$vk]
        if ($vol['type'] -eq 'volume' -and $vol['protected']) {
            $volRes = $null
            if ($DockerExecutor) {
                $global:LASTEXITCODE = 0
                $out = & $DockerExecutor ([string[]]@('volume', 'inspect', $vol['source']))
                $volExit = [int]$LASTEXITCODE
            } else {
                $volRes = Invoke-GmsNativeProcess -FilePath $DockerBinary -ArgumentList @('volume', 'inspect', $vol['source']) -TimeoutMs 30000
                $volExit = [int]$volRes.ExitCode
            }
            if ($volExit -ne 0) {
                $detailVol = if ($volRes) { " (exit=$volExit, timedOut=$($volRes.TimedOut), err=$($volRes.Stderr.Trim()))" } else { '' }
                $issues.Add("Missing protected Docker volume '$($vol['source'])' for key '$vk'${detailVol}.")
            }
        } elseif ($vol['type'] -eq 'bind' -and -not $SkipHostPathCheck) {
            if ($vol['external'] -and -not (Test-Path -LiteralPath $vol['source'])) {
                $issues.Add("Missing external host bind path '$($vol['source'])' for volume key '$vk'.")
            } elseif ($vol['protected'] -and ($vk -match 'uploads|backups|ssl') -and -not (Test-Path -LiteralPath $vol['source'])) {
                $issues.Add("Missing protected host bind path '$($vol['source'])' for volume key '$vk'.")
            }
        }
    }

    # Bidirectional exact mount parity verification across ALL declared services
    foreach ($svcKey in $Spec['services'].Keys) {
        $svc = $Spec['services'][$svcKey]
        $cname = [string]$svc['containerName']
        if ($DockerExecutor) {
            $global:LASTEXITCODE = 0
            $inspectRaw = (& $DockerExecutor ([string[]]@('inspect', $cname)) | Out-String)
            $inspExit = [int]$LASTEXITCODE
        } else {
            $inspRes = Invoke-GmsNativeProcess -FilePath $DockerBinary -ArgumentList @('inspect', $cname) -TimeoutMs 15000
            $inspectRaw = [string]$inspRes.Stdout
            $inspExit = [int]$inspRes.ExitCode
        }
        if ($inspExit -ne 0 -or [string]::IsNullOrWhiteSpace($inspectRaw)) { continue }
        $cObj = Get-GmsFirstJsonItem -JsonText $inspectRaw
        if ($null -eq $cObj) { continue }
        $actualByDest = @{}
        if ($cObj.PSObject.Properties['Mounts'] -and $cObj.Mounts) {
            foreach ($m in $cObj.Mounts) {
                $actualByDest[[string]$m.Destination] = $m
            }
        }
        $expectedByDest = @{}
        $declaredMounts = if ($svc.Contains('mounts') -and $svc['mounts']) { @($svc['mounts']) } else { @() }
        foreach ($expectedMount in $declaredMounts) {
            $dest = [string]$expectedMount['target']
            $expectedByDest[$dest] = $expectedMount
            $vDef = $resolvedVolumes[[string]$expectedMount['volumeKey']]
            if (-not $actualByDest.ContainsKey($dest)) {
                $issues.Add("Running container '$cname' is missing expected mount target '$dest' (volumeKey '$($expectedMount['volumeKey'])').")
                continue
            }
            $act = $actualByDest[$dest]
            if ([string]$act.Type -ne [string]$vDef['type']) {
                $issues.Add("Mount type mismatch on '$cname' target '$dest': expected '$($vDef['type'])', actual '$($act.Type)'.")
            } elseif ($vDef['type'] -eq 'volume' -and ([string]$act.Name -ne [string]$vDef['source'])) {
                $issues.Add("Volume source mismatch on '$cname' target '$dest': expected '$($vDef['source'])', actual '$($act.Name)'.")
            } elseif ($vDef['type'] -eq 'bind') {
                $normExp = ConvertTo-GmsNormalizedBindPath -BindPath ([System.IO.Path]::GetFullPath([string]$vDef['source']))
                $normAct = ConvertTo-GmsNormalizedBindPath -BindPath ([string]$act.Source)
                if ($normAct -and ($normAct -ne $normExp)) {
                    $issues.Add("Bind source mismatch on '$cname' target '$dest': expected '$($vDef['source'])', actual '$($act.Source)'.")
                }
            }
            # Bidirectional RO/RW parity enforcement
            $expectedRo = [bool]$expectedMount['readOnly']
            $actualRo = (-not [bool]$act.RW)
            if ($expectedRo -ne $actualRo) {
                $issues.Add("Mount RO/RW parity mismatch on '$cname' target '$dest': expected readOnly=$expectedRo, actual readOnly=$actualRo.")
            }
        }

        # Reverse parity direction: reject undeclared/unexpected mounts on running container!
        foreach ($actDest in $actualByDest.Keys) {
            if (-not $expectedByDest.ContainsKey($actDest)) {
                $actExtra = $actualByDest[$actDest]
                $extraSrc = if ([string]$actExtra.Type -eq 'volume' -and $actExtra.PSObject.Properties['Name']) { [string]$actExtra.Name } else { [string]$actExtra.Source }
                $issues.Add("Unexpected undeclared mount '$actDest' ($($actExtra.Type):$extraSrc) found on container '$cname' (bidirectional mount parity violated).")
            }
        }
    }

    if ($issues.Count -gt 0) {
        throw ("CRITICAL MOUNT/VOLUME VALIDATION FAILED: " + ($issues -join " | "))
    }
    return $true
}

function Assert-GmsPostgresProtected {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Spec,
        [Parameter(Mandatory = $false)][switch]$RequireRunning,
        [Parameter(Mandatory = $false)][scriptblock]$DockerExecutor = $null,
        [Parameter(Mandatory = $false)][string]$DockerBinary = 'docker'
    )
    $pgSpec = $Spec['services']['postgres']
    $cname = [string]$pgSpec['containerName']
    $expectedPgVolKey = [string]$pgSpec['mounts'][0]['volumeKey']
    $expectedPgVolSource = [string]$Spec['resolvedVolumes'][$expectedPgVolKey]['source']
    $expectedDbNetName = [string]$Spec['networks']['db-net']['name']

    if ($DockerExecutor) {
        $global:LASTEXITCODE = 0
        $inspectRaw = (& $DockerExecutor ([string[]]@('inspect', $cname)) | Out-String)
        $pgInspExit = [int]$LASTEXITCODE
    } else {
        $pgInspRes = Invoke-GmsNativeProcess -FilePath $DockerBinary -ArgumentList @('inspect', $cname) -TimeoutMs 15000
        $inspectRaw = [string]$pgInspRes.Stdout
        $pgInspExit = [int]$pgInspRes.ExitCode
    }
    $cObj = if ($pgInspExit -eq 0) { Get-GmsFirstJsonItem -JsonText $inspectRaw } else { $null }
    if ($null -eq $cObj) {
        if ($RequireRunning) {
            throw "CRITICAL POSTGRES PROTECTION FAILURE: Protected PostgreSQL container '$cname' does not exist or could not be inspected."
        }
        return [PSCustomObject]@{ Present = $false; Healthy = $false; ContainerName = $cname }
    }
    if ($RequireRunning -and [string]$cObj.State.Status -ne 'running') {
        throw "CRITICAL POSTGRES PROTECTION FAILURE: Container '$cname' status is '$($cObj.State.Status)', expected 'running'."
    }

    $pgMountMatched = $false
    foreach ($m in $cObj.Mounts) {
        if ([string]$m.Destination -eq '/var/lib/postgresql/data') {
            $actualSrc = if ([string]$m.Type -eq 'volume' -and $m.PSObject.Properties['Name']) { [string]$m.Name } else { [string]$m.Source }
            if ($actualSrc -eq $expectedPgVolSource -and [bool]$m.RW) {
                $pgMountMatched = $true
            }
        }
    }
    if (-not $pgMountMatched) {
        throw "CRITICAL POSTGRES PROTECTION FAILURE: Container '$cname' is not mounted to expected protected volume '$expectedPgVolSource' at /var/lib/postgresql/data."
    }

    if ($cObj.NetworkSettings -and $cObj.NetworkSettings.Ports) {
        foreach ($portProp in $cObj.NetworkSettings.Ports.PSObject.Properties) {
            if ($null -ne $portProp.Value -and @($portProp.Value).Count -gt 0) {
                throw "CRITICAL SECURITY VIOLATION: PostgreSQL container '$cname' exposes host port binding '$($portProp.Name)'."
            }
        }
    }

    $netNames = @()
    if ($cObj.NetworkSettings -and $cObj.NetworkSettings.Networks) {
        $netNames = @($cObj.NetworkSettings.Networks.PSObject.Properties | ForEach-Object { $_.Name })
    }
    if ($netNames.Count -ne 1 -or ($netNames -notcontains $expectedDbNetName)) {
        throw "CRITICAL SECURITY VIOLATION: PostgreSQL container '$cname' must belong exclusively to internal network '$expectedDbNetName', found [$($netNames -join ', ')]."
    }

    $health = if ($cObj.State.PSObject.Properties['Health'] -and $cObj.State.Health) { [string]$cObj.State.Health.Status } else { [string]$cObj.State.Status }
    $cId = if ($cObj.PSObject.Properties['Id']) { [string]$cObj.Id } else { '' }
    $cImg = if ($cObj.PSObject.Properties['Config'] -and $cObj.Config.PSObject.Properties['Image']) { [string]$cObj.Config.Image } else { '' }
    return [PSCustomObject]@{
        Present       = $true
        ContainerId   = $cId
        Image         = $cImg
        Status        = [string]$cObj.State.Status
        Healthy       = ($health -eq 'healthy' -or $health -eq 'running')
        ContainerName = $cname
        VolumeSource  = $expectedPgVolSource
        Network       = $expectedDbNetName
    }
}

function Get-GmsContainerOwnershipLabels {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Spec,
        [Parameter(Mandatory = $true)][string]$ServiceName,
        [Parameter(Mandatory = $true)][string]$RuntimeMode,
        [Parameter(Mandatory = $false)][string]$GitSha = ''
    )
    $labels = [ordered]@{
        'com.gms.managed' = 'true'
        'com.gms.project' = [string]$Spec['projectName']
        'com.gms.service' = $ServiceName
        'com.gms.runtime' = $RuntimeMode
    }
    if ($Spec.Contains('environmentId') -and $Spec['environmentId']) {
        $labels['com.gms.env'] = [string]$Spec['environmentId']
    }
    if ($GitSha) {
        $labels['com.gms.git-sha'] = $GitSha
    }
    return $labels
}

function Build-GmsDeploymentPlan {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Spec,
        [Parameter(Mandatory = $true)][string]$RuntimeMode,
        [Parameter(Mandatory = $false)][string]$TargetReleaseTag = '',
        [Parameter(Mandatory = $false)][string]$BackendImage = '',
        [Parameter(Mandatory = $false)][string]$FrontendImage = '',
        [Parameter(Mandatory = $false)][string]$MigratorImage = '',
        [Parameter(Mandatory = $false)][string]$Operation = 'Deploy'
    )
    $backendBackup = @($Spec['services']['backend']['mounts'] | Where-Object { $_['target'] -eq '/app/backups/local' })[0]
    $migratorBackup = @($Spec['services']['migrator']['mounts'] | Where-Object { $_['target'] -eq '/app/backups/local' })[0]
    $backendBackupSource = if ($backendBackup) { $Spec['resolvedVolumes'][$backendBackup['volumeKey']]['source'] } else { '' }
    $migratorBackupSource = if ($migratorBackup) { $Spec['resolvedVolumes'][$migratorBackup['volumeKey']]['source'] } else { '' }

    $preserveNginx = ($Spec['gateway'].Contains('preserveExistingNginx') -and [bool]$Spec['gateway']['preserveExistingNginx'])
    $recreateList = @('backend', 'frontend')
    if ([bool]$Spec['gateway']['requireNginx'] -and $Spec['services'].Contains('nginx-proxy') -and -not $preserveNginx) {
        $recreateList += 'nginx-proxy'
    }

    return [ordered]@{
        operation           = $Operation
        runtimeMode         = $RuntimeMode
        projectName         = [string]$Spec['projectName']
        environmentId       = if ($Spec.Contains('environmentId')) { [string]$Spec['environmentId'] } else { '' }
        stateRoot           = if ($Spec.Contains('stateRoot')) { [string]$Spec['stateRoot'] } else { [string]$Spec['workspaceRoot'] }
        targetReleaseTag    = $TargetReleaseTag
        gatewayMode         = [string]$Spec['gateway']['mode']
        httpPort            = [int]$Spec['gateway']['httpPort']
        requireNginx        = [bool]$Spec['gateway']['requireNginx']
        preservedNginx      = $preserveNginx
        protectedPostgres   = [string]$Spec['services']['postgres']['containerName']
        protectedPgVolume   = [string]$Spec['resolvedVolumes'][[string]$Spec['services']['postgres']['mounts'][0]['volumeKey']]['source']
        networks            = [ordered]@{
            dbNet    = [string]$Spec['networks']['db-net']['name']
            proxyNet = [string]$Spec['networks']['proxy-net']['name']
        }
        backupMounts        = [ordered]@{
            backendLocalSource  = $backendBackupSource
            migratorLocalSource = $migratorBackupSource
            identicalSource     = ($backendBackupSource -eq $migratorBackupSource)
        }
        images              = [ordered]@{
            backend  = $BackendImage
            frontend = $FrontendImage
            migrator = $MigratorImage
        }
        recreatedServices   = $recreateList
        destructiveCleanup  = $false
        postgresRecreated   = $false
    }
}

Export-ModuleMember -Function @(
    'Test-GmsIsWindows',
    'ConvertTo-GmsRedactedDiagnostic',
    'Resolve-GmsNodeBinary',
    'Assert-GmsSmokeToolchainReady',
    'Test-GmsJwtTokenStructure',
    'Assert-GmsSmokeAuthReadiness',
    'Format-GmsWin32ProcessArgument',
    'Invoke-GmsNativeProcess',
    'Test-GmsDockerDaemonReady',
    'ConvertTo-GmsNormalizedBindPath',
    'ConvertFrom-GmsHashtable',
    'Read-GmsDotEnv',
    'Resolve-GmsPlaceholders',
    'Resolve-GmsMountHostSource',
    'Test-GmsRuntimeSpecificationSchema',
    'Import-GmsRuntimeSpecification',
    'Test-GmsBinaryAuthenticodeSignature',
    'Select-GmsRuntimeAdapter',
    'Get-GmsFileSha256Safe',
    'Get-GmsLockDirectory',
    'Enter-GmsDeploymentLock',
    'Exit-GmsDeploymentLock',
    'Test-GmsDeploymentLockOwner',
    'Test-GmsActiveOperationFreeze',
    'Write-GmsAtomicJsonFile',
    'Test-GmsDeploymentCheckpointTransition',
    'Write-GmsRuntimeLedger',
    'Write-GmsPreparedReleaseArtifact',
    'Get-GmsPreparedReleaseArtifact',
    'Write-GmsMigratorExecutionState',
    'Get-GmsMigratorExecutionState',
    'Resolve-GmsDeploymentRecoveryDecision',
    'Get-GmsRuntimeLedger',
    'Assert-GmsRecoveryLedgerBinding',
    'Resolve-GmsRecoveryResumePlan',
    'Complete-GmsRecoveryStateArchive',
    'Clear-GmsRuntimeLedger',
    'Set-GmsActiveReleasePointer',
    'Protect-GmsRestrictedFileAcl',
    'ConvertTo-GmsSanitizedEnvMap',
    'New-GmsRollbackSnapshot',
    'Assert-GmsExistingMountsAndVolumes',
    'Assert-GmsPostgresProtected',
    'Get-GmsContainerOwnershipLabels',
    'Build-GmsDeploymentPlan'
)

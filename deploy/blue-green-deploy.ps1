$ErrorActionPreference = 'Stop'

$artifactDirectory = Join-Path (Get-Location) 'artifacts'
New-Item -ItemType Directory -Force -Path $artifactDirectory | Out-Null

$phasePath = Join-Path $artifactDirectory 'deployment-phase.txt'
$probePath = Join-Path $artifactDirectory 'deployment-continuous-probe.jsonl'
$routerConfigPath = Join-Path $artifactDirectory 'nginx.next.conf'
$routerPreviousConfigPath = Join-Path $artifactDirectory 'nginx.previous.conf'
$stopProbePath = Join-Path $artifactDirectory 'deployment-probe.stop'

Remove-Item -LiteralPath $phasePath, $probePath, $routerConfigPath, $routerPreviousConfigPath, $stopProbePath -Force -ErrorAction SilentlyContinue

$healthUrl = 'http://127.0.0.1:8000/health'
$sha = $env:GITHUB_SHA
$shortSha = $sha.Substring(0, 12)
$image = "${env:IMAGE_NAME}:sha-$shortSha"
$routerName = 'typing-defense-router'
$networkName = 'typing-defense-net'
$legacyName = 'typing-defense'
$activeColor = ''
$activeName = ''
$candidateColor = 'blue'
$candidateName = ''
$legacyImage = ''
$legacyRemoved = $false
$routerCreated = $false
$routeSwitched = $false
$probeJob = $null
$probeStopped = $false
$deploymentError = ''
$beforeHealth = $null
$afterHealth = $null
$beforeReport = [ordered]@{}
$afterReport = [ordered]@{}

function Invoke-Docker {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)

    $output = & docker @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "Docker command failed: docker $($Arguments -join ' ')"
    }
    return $output
}

function Get-ContainerId {
    param([Parameter(Mandatory = $true)][string]$Name)

    $lines = @(Invoke-Docker @('ps', '--all', '--quiet', '--filter', "name=^/$Name$"))
    if ($lines.Count -eq 0) { return '' }
    return ([string]$lines[0]).Trim()
}

function Get-ContainerImage {
    param([Parameter(Mandatory = $true)][string]$Name)

    return ([string](Invoke-Docker @('inspect', '--format', '{{.Config.Image}}', $Name))).Trim()
}

function Get-RunningContainerId {
    param([Parameter(Mandatory = $true)][string]$Name)

    $first = Invoke-Docker @('ps', '--quiet', '--filter', "name=^/$Name$") | Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace([string]$first)) { return '' }
    return ([string]$first).Trim()
}

function Ensure-Network {
    $networks = @(Invoke-Docker @('network', 'ls', '--format', '{{.Name}}'))
    if ($networks -notcontains $networkName) {
        Invoke-Docker @('network', 'create', $networkName) | Out-Null
    }
}

function Get-ActiveColor {
    $blueId = Get-RunningContainerId -Name 'typing-defense-blue'
    $greenId = Get-RunningContainerId -Name 'typing-defense-green'

    if ($blueId -and -not $greenId) { return 'blue' }
    if ($greenId -and -not $blueId) { return 'green' }
    if (-not $blueId -and -not $greenId) { return '' }

    $configOutput = (& docker exec $routerName nginx -T 2>$null | Out-String)
    if ($LASTEXITCODE -ne 0) { return '' }

    $match = [regex]::Match($configOutput, 'server\s+typing-defense-(blue|green):8000')
    if ($match.Success) { return $match.Groups[1].Value }
    return ''
}

function Set-Phase {
    param([Parameter(Mandatory = $true)][string]$Phase)

    Set-Content -LiteralPath $phasePath -Value $Phase -Encoding UTF8
}

function New-RouterConfig {
    param([Parameter(Mandatory = $true)][string]$BackendName)

    $config = @"
worker_processes 1;

events {
    worker_connections 1024;
}

http {
    access_log off;
    error_log /dev/stderr warn;

    upstream typesprint_backend {
        server ${BackendName}:8000;
    }

    server {
        listen 80;

        location / {
            proxy_pass http://typesprint_backend;
            proxy_http_version 1.1;
            proxy_set_header Host `$host;
            proxy_set_header X-Real-IP `$remote_addr;
            proxy_set_header X-Forwarded-For `$proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto `$scheme;
        }
    }
}
"@

    # Windows PowerShell 5.1 writes a UTF-8 BOM for Set-Content -Encoding UTF8.
    # Nginx treats that BOM as part of the first directive name, so write the
    # temporary config explicitly as UTF-8 without a BOM.
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($routerConfigPath, $config, $utf8NoBom)
}

function Switch-Router {
    param([Parameter(Mandatory = $true)][string]$BackendName)

    New-RouterConfig -BackendName $BackendName
    $routerConfigExists = $false
    try {
        Invoke-Docker @('cp', "${routerName}:/etc/nginx/nginx.conf", $routerPreviousConfigPath) | Out-Null
        $routerConfigExists = $true
    }
    catch { }
    Invoke-Docker @('cp', $routerConfigPath, "${routerName}:/tmp/nginx.next.conf") | Out-Null
    Invoke-Docker @('exec', $routerName, 'nginx', '-t', '-c', '/tmp/nginx.next.conf') | Out-Null
    try {
        Invoke-Docker @('cp', $routerConfigPath, "${routerName}:/etc/nginx/nginx.conf") | Out-Null
        Invoke-Docker @('exec', $routerName, 'nginx', '-s', 'reload') | Out-Null
    }
    catch {
        if ($routerConfigExists) {
            try {
                Invoke-Docker @('cp', $routerPreviousConfigPath, "${routerName}:/etc/nginx/nginx.conf") | Out-Null
                Invoke-Docker @('exec', $routerName, 'nginx', '-s', 'reload') | Out-Null
            }
            catch { Write-Warning "Router configuration restore failed: $($_.Exception.Message)" }
        }
        throw
    }
}

function Wait-ForCandidateHealth {
    param([Parameter(Mandatory = $true)][string]$ContainerName)

    $healthCode = "import json,urllib.request; d=json.load(urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=5)); print(json.dumps(d)); assert d.get('status') == 'ok'; assert d.get('version') == '$sha'"
    $lastError = ''
    for ($attempt = 1; $attempt -le 30; $attempt++) {
        try {
            Invoke-Docker @('exec', $ContainerName, 'python', '-c', $healthCode) | Out-Host
            return
        }
        catch {
            $lastError = $_.Exception.Message
            Start-Sleep -Seconds 1
        }
    }
    throw "Candidate health/version check failed: $lastError"
}

function Wait-ForPublicHealth {
    param([string]$ExpectedVersion = '')

    $lastError = ''
    for ($attempt = 1; $attempt -le 30; $attempt++) {
        try {
            $health = Invoke-RestMethod -TimeoutSec 5 -Uri $healthUrl
            $versionMatches = [string]::IsNullOrWhiteSpace($ExpectedVersion) -or $health.version -eq $ExpectedVersion
            if ($health.status -eq 'ok' -and $health.service -eq 'typesprint' -and $versionMatches) {
                return $health
            }
            $lastError = "Unexpected health response: $($health | ConvertTo-Json -Compress)"
        }
        catch {
            $lastError = $_.Exception.Message
        }
        Start-Sleep -Seconds 1
    }
    throw "Public health/version check failed: $lastError"
}

$probeScript = {
    param($Url, $PhaseFile, $OutputFile, $StopFile)

    while (-not (Test-Path -LiteralPath $StopFile)) {
        $phase = 'unknown'
        $success = $false
        $statusCode = 0
        $version = ''
        $errorMessage = ''
        try {
            $phaseValue = Get-Content -LiteralPath $PhaseFile -Raw -ErrorAction SilentlyContinue
            if (-not [string]::IsNullOrWhiteSpace($phaseValue)) { $phase = $phaseValue.Trim() }
        }
        catch { }

        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $response = Invoke-WebRequest -UseBasicParsing -TimeoutSec 5 -Uri $Url
            $statusCode = [int]$response.StatusCode
            $payload = $response.Content | ConvertFrom-Json
            $version = [string]$payload.version
            $success = $statusCode -eq 200 -and $payload.status -eq 'ok'
            if (-not $success) { $errorMessage = 'Unexpected health payload' }
        }
        catch {
            $errorMessage = $_.Exception.Message
        }
        $watch.Stop()

        $record = [ordered]@{
            timestampUtc = (Get-Date).ToUniversalTime().ToString('o')
            phase = $phase
            success = $success
            statusCode = $statusCode
            version = $version
            responseTimeMs = [math]::Round($watch.Elapsed.TotalMilliseconds, 2)
            error = $errorMessage
        }
        Add-Content -LiteralPath $OutputFile -Value ($record | ConvertTo-Json -Compress) -Encoding UTF8
        Start-Sleep -Milliseconds 200
    }
}

function Start-ContinuousProbe {
    Set-Phase -Phase 'before'
    $probeJob = Start-Job -ScriptBlock $probeScript -ArgumentList @($healthUrl, $phasePath, $probePath, $stopProbePath)
    return $probeJob
}

function Stop-ContinuousProbe {
    if ($null -eq $script:probeJob -or $script:probeStopped) { return }

    Set-Content -LiteralPath $stopProbePath -Value 'stop' -Encoding UTF8
    Wait-Job -Job $script:probeJob -Timeout 10 | Out-Null
    if ($script:probeJob.State -ne 'Completed') { Stop-Job -Job $script:probeJob -ErrorAction SilentlyContinue }
    Receive-Job -Job $script:probeJob -ErrorAction SilentlyContinue | Out-Null
    Remove-Job -Job $script:probeJob -Force -ErrorAction SilentlyContinue
    $script:probeStopped = $true
}

function Read-ProbeRecords {
    if (-not (Test-Path -LiteralPath $probePath)) { return @() }
    $records = @()
    foreach ($line in (Get-Content -LiteralPath $probePath -Encoding UTF8)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $records += ($line | ConvertFrom-Json) }
        catch { }
    }
    return $records
}

function Get-PhaseMetrics {
    param([Parameter(Mandatory = $true)][string]$PhaseName, [Parameter(Mandatory = $true)]$Records)

    $phaseRecords = @($Records | Where-Object { $_.phase -eq $PhaseName })
    $ordered = @($phaseRecords | Sort-Object timestampUtc)
    $maxGap = 0.0
    for ($index = 1; $index -lt $ordered.Count; $index++) {
        $gap = (([datetime]::Parse($ordered[$index].timestampUtc)) - ([datetime]::Parse($ordered[$index - 1].timestampUtc))).TotalMilliseconds
        if ($gap -gt $maxGap) { $maxGap = $gap }
    }

    $versions = @($phaseRecords | ForEach-Object { [string]$_.version } | Where-Object { $_ } | Sort-Object -Unique)
    return [pscustomobject]@{
        phase = $PhaseName
        totalRequests = $phaseRecords.Count
        successfulRequests = @($phaseRecords | Where-Object { $_.success -eq $true }).Count
        failedRequests = @($phaseRecords | Where-Object { $_.success -ne $true }).Count
        deploymentVersions = ($versions -join ', ')
        maxMeasurementGapMs = [math]::Round($maxGap, 2)
    }
}

try {
    $routerId = Get-ContainerId -Name $routerName
    $legacyId = Get-ContainerId -Name $legacyName

    if (-not [string]::IsNullOrWhiteSpace($routerId)) {
        $activeColor = Get-ActiveColor
        if ([string]::IsNullOrWhiteSpace($activeColor)) {
            throw 'Router exists but its active backend could not be determined; no container was changed.'
        }
        $activeName = "typing-defense-$activeColor"
        $activeHealth = Wait-ForPublicHealth
        $beforeHealth = $activeHealth
    }
    elseif (-not [string]::IsNullOrWhiteSpace($legacyId)) {
        $activeColor = 'legacy'
        $activeName = $legacyName
        $legacyImage = Get-ContainerImage -Name $legacyName
        try { $beforeHealth = Invoke-RestMethod -TimeoutSec 5 -Uri $healthUrl } catch { $beforeHealth = $null }
    }

    if ($activeColor -eq 'blue') { $candidateColor = 'green' }
    else { $candidateColor = 'blue' }
    $candidateName = "typing-defense-$candidateColor"
    $beforeReport = [ordered]@{
        phase = 'before'
        activeColor = $activeColor
        activeContainer = $activeName
        image = if ($activeName -and $activeName -ne $legacyName) { Get-ContainerImage -Name $activeName } else { $legacyImage }
        health = $beforeHealth
        recordedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
    }

    $probeJob = Start-ContinuousProbe
    Start-Sleep -Seconds 10
    Set-Phase -Phase 'during'

    Ensure-Network
    Invoke-Docker @('pull', $image) | Out-Host
    $existingCandidate = Get-ContainerId -Name $candidateName
    if (-not [string]::IsNullOrWhiteSpace($existingCandidate)) {
        Invoke-Docker @('rm', '--force', $candidateName) | Out-Null
    }
    Invoke-Docker @('run', '--detach', '--name', $candidateName, '--network', $networkName, '--restart', 'unless-stopped', '--label', "com.typesprint.color=$candidateColor", '--env', "APP_VERSION=$sha", $image) | Out-Host
    Wait-ForCandidateHealth -ContainerName $candidateName

    if ([string]::IsNullOrWhiteSpace($routerId)) {
        Invoke-Docker @('pull', 'nginx:1.27-alpine') | Out-Host
        if (-not [string]::IsNullOrWhiteSpace($legacyId)) {
            Invoke-Docker @('rm', '--force', $legacyName) | Out-Null
            $legacyRemoved = $true
        }
        Invoke-Docker @('run', '--detach', '--name', $routerName, '--network', $networkName, '--restart', 'unless-stopped', '--publish', '8000:80', 'nginx:1.27-alpine') | Out-Host
        $routerCreated = $true
    }

    Switch-Router -BackendName $candidateName
    $routeSwitched = $true
    $afterHealth = Wait-ForPublicHealth -ExpectedVersion $sha
    Set-Phase -Phase 'after'
    Start-Sleep -Seconds 10
    Stop-ContinuousProbe

    $recordsAfterSwitch = Read-ProbeRecords
    $duringMetrics = Get-PhaseMetrics -PhaseName 'during' -Records $recordsAfterSwitch
    $afterMetrics = Get-PhaseMetrics -PhaseName 'after' -Records $recordsAfterSwitch
    if ($activeColor -ne 'legacy' -and $duringMetrics.failedRequests -gt 0) {
        throw "During deployment probe detected $($duringMetrics.failedRequests) failed requests."
    }
    if ($afterMetrics.failedRequests -gt 0) {
        throw "After deployment probe detected $($afterMetrics.failedRequests) failed requests."
    }

    if (-not [string]::IsNullOrWhiteSpace($activeName) -and $activeName -ne $legacyName) {
        $oldId = Get-ContainerId -Name $activeName
        if (-not [string]::IsNullOrWhiteSpace($oldId)) { Invoke-Docker @('rm', '--force', $activeName) | Out-Null }
    }
    $afterReport = [ordered]@{
        phase = 'after'
        activeColor = $candidateColor
        activeContainer = $candidateName
        image = $image
        health = $afterHealth
        recordedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
    }
}
catch {
    $deploymentError = $_.Exception.Message
    try {
        if ($routeSwitched -and $activeColor -ne 'legacy' -and -not [string]::IsNullOrWhiteSpace($activeName)) {
            Switch-Router -BackendName $activeName
            Wait-ForPublicHealth | Out-Null
        }
    }
    catch { Write-Warning "Router rollback check failed: $($_.Exception.Message)" }

    try {
        if (-not [string]::IsNullOrWhiteSpace($candidateName)) {
            $candidateId = Get-ContainerId -Name $candidateName
            if (-not [string]::IsNullOrWhiteSpace($candidateId)) { Invoke-Docker @('rm', '--force', $candidateName) | Out-Null }
        }
    }
    catch { Write-Warning "Candidate cleanup failed: $($_.Exception.Message)" }

    if ($legacyRemoved -and -not [string]::IsNullOrWhiteSpace($legacyImage)) {
        try {
            if ($routerCreated) {
                $currentRouterId = Get-ContainerId -Name $routerName
                if (-not [string]::IsNullOrWhiteSpace($currentRouterId)) { Invoke-Docker @('rm', '--force', $routerName) | Out-Null }
            }
            if ([string]::IsNullOrWhiteSpace((Get-ContainerId -Name $legacyName))) {
                Invoke-Docker @('run', '--detach', '--name', $legacyName, '--restart', 'unless-stopped', '--publish', '8000:8000', $legacyImage) | Out-Host
            }
        }
        catch { Write-Warning "Legacy service restore failed: $($_.Exception.Message)" }
    }
    throw
}
finally {
    Stop-ContinuousProbe
    $records = @(Read-ProbeRecords)
    $metrics = @(
        (Get-PhaseMetrics -PhaseName 'before' -Records $records)
        (Get-PhaseMetrics -PhaseName 'during' -Records $records)
        (Get-PhaseMetrics -PhaseName 'after' -Records $records)
    )

    if ($deploymentError) {
        $afterReport = [ordered]@{
            phase = 'after'
            activeColor = $activeColor
            activeContainer = $activeName
            image = $legacyImage
            error = $deploymentError
            recordedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
        }
    }

    $beforeReport | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $artifactDirectory 'deployment-before.json') -Encoding UTF8
    $afterReport | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $artifactDirectory 'deployment-after.json') -Encoding UTF8
    $metrics | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $artifactDirectory 'deployment-phase-summary.json') -Encoding UTF8
    $records | Select-Object timestampUtc, phase, success, statusCode, version, responseTimeMs, error | Export-Csv -LiteralPath (Join-Path $artifactDirectory 'deployment-continuous-probe.csv') -NoTypeInformation -Encoding UTF8

    $result = [ordered]@{
        image = $image
        commitSha = $sha
        router = $routerName
        candidateContainer = $candidateName
        success = [string]::IsNullOrWhiteSpace($deploymentError)
        error = $deploymentError
        phases = $metrics
        recordedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
    }
    $result | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $artifactDirectory 'deployment-continuous-probe.json') -Encoding UTF8

    if ($env:GITHUB_STEP_SUMMARY) {
        Add-Content -Encoding UTF8 $env:GITHUB_STEP_SUMMARY '## Blue-Green deployment verification'
        Add-Content -Encoding UTF8 $env:GITHUB_STEP_SUMMARY ''
        Add-Content -Encoding UTF8 $env:GITHUB_STEP_SUMMARY "Image: $image"
        Add-Content -Encoding UTF8 $env:GITHUB_STEP_SUMMARY "Router: $routerName on http://127.0.0.1:8000"
        Add-Content -Encoding UTF8 $env:GITHUB_STEP_SUMMARY ''
        Add-Content -Encoding UTF8 $env:GITHUB_STEP_SUMMARY '| Phase | Total | Success | Failure | Versions | Max gap (ms) |'
        Add-Content -Encoding UTF8 $env:GITHUB_STEP_SUMMARY '| --- | ---: | ---: | ---: | --- | ---: |'
        foreach ($metric in $metrics) {
            Add-Content -Encoding UTF8 $env:GITHUB_STEP_SUMMARY "| $($metric.phase) | $($metric.totalRequests) | $($metric.successfulRequests) | $($metric.failedRequests) | $($metric.deploymentVersions) | $($metric.maxMeasurementGapMs) |"
        }
        if ($deploymentError) { Add-Content -Encoding UTF8 $env:GITHUB_STEP_SUMMARY "`nDeployment result: FAILED - $deploymentError" }
        else { Add-Content -Encoding UTF8 $env:GITHUB_STEP_SUMMARY "`nDeployment result: SUCCESS - $sha" }
    }
}

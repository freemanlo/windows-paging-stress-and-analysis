<#
Author: Freeman Lo
#>

param(
    [string]$WorkloadCommand = "",
    [int]$WarmupSec = 5,
    [int]$DurationSec = 30,
    [int]$SampleIntervalSec = 1,
    [string]$OutputDir = ".\\paging-results",
    [double[]]$StressFractions = @(0.50, 0.65),
    [switch]$SkipBaseline
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$measureScript = Join-Path $PSScriptRoot "measure-paging.ps1"
$analyzeScript = Join-Path $PSScriptRoot "analyze-paging.ps1"

if (-not (Test-Path -Path $measureScript)) {
    throw "Missing script: $measureScript"
}
if (-not (Test-Path -Path $analyzeScript)) {
    throw "Missing script: $analyzeScript"
}
if (-not (Test-Path -Path $OutputDir)) {
    New-Item -Path $OutputDir -ItemType Directory | Out-Null
}

$runStamp = Get-Date -Format "yyyyMMdd-HHmmss"
$manifestPath = Join-Path $OutputDir "perf-manifest-$runStamp.json"
$comparisonPath = Join-Path $OutputDir "perf-comparison-$runStamp.md"

function Start-OptionalWorkload {
    param([string]$Command)

    if (-not $Command) {
        return $null
    }

    Write-Host "Starting workload command in background: $Command"
    $job = Start-Job -ScriptBlock {
        param($cmd)
        try {
            Invoke-Expression $cmd
        } catch {
            Write-Error $_
            throw
        }
    } -ArgumentList $Command

    return $job
}

function Stop-OptionalWorkload {
    param($Job)

    if ($null -eq $Job) {
        return
    }

    if ($Job.State -eq "Running") {
        Stop-Job -Job $Job -ErrorAction SilentlyContinue | Out-Null
    }
    Receive-Job -Job $Job -ErrorAction SilentlyContinue | Out-Null
    Remove-Job -Job $Job -Force -ErrorAction SilentlyContinue | Out-Null
}

function Invoke-Measurement {
    param(
        [string]$Name,
        [double[]]$Fractions,
        [string]$WorkloadCmd
    )

    Write-Host ""
    Write-Host "=== Scenario: $Name ==="

    $workloadJob = Start-OptionalWorkload -Command $WorkloadCmd

    if ($WarmupSec -gt 0) {
        Write-Host "Warmup: $WarmupSec sec"
        Start-Sleep -Seconds $WarmupSec
    }

    & $measureScript -DurationSec $DurationSec -SampleIntervalSec $SampleIntervalSec -OutputDir $OutputDir -PressureFractions $Fractions

    Stop-OptionalWorkload -Job $workloadJob

    $latestSummary = Get-ChildItem -Path $OutputDir -Filter "paging-summary-*.json" |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if (-not $latestSummary) {
        throw "No summary file generated for scenario: $Name"
    }

    & $analyzeScript -SummaryPath $latestSummary.FullName

    $analysisReport = Get-ChildItem -Path $OutputDir -Filter "paging-proof-*.md" |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    $summary = Get-Content -Path $latestSummary.FullName -Raw | ConvertFrom-Json

    return [PSCustomObject]@{
        Name = $Name
        SummaryPath = $latestSummary.FullName
        ReportPath = if ($analysisReport) { $analysisReport.FullName } else { "" }
        SelectedAttempt = $summary.SelectedAttempt
        DurationSec = $summary.DurationSec
        SampleIntervalSec = $summary.SampleIntervalSec
    }
}

function Get-SeverityLabel {
    param($Attempt)

    $score = 0
    if ([double]$Attempt.PeakPageReadsPerSec -ge 1000) { $score += 2 } elseif ([double]$Attempt.PeakPageReadsPerSec -ge 100) { $score += 1 }
    if ([double]$Attempt.PeakPagesInputPerSec -ge 5000) { $score += 2 } elseif ([double]$Attempt.PeakPagesInputPerSec -ge 500) { $score += 1 }
    if ([double]$Attempt.PeakPageFaultsPerSec -ge 100000) { $score += 2 } elseif ([double]$Attempt.PeakPageFaultsPerSec -ge 20000) { $score += 1 }
    if ([double]$Attempt.PeakPageFileUsagePct -ge 15) { $score += 1 }
    if ([double]$Attempt.DeltaPageFileUsagePct -ge 2) { $score += 1 }
    if ($Attempt.HasProof) { $score += 1 }

    if ($score -ge 7) { return "Heavy" }
    if ($score -ge 4) { return "Moderate" }
    return "Light"
}

$results = New-Object System.Collections.Generic.List[object]

if (-not $SkipBaseline) {
    $baseline = Invoke-Measurement -Name "Baseline" -Fractions @(0.0) -WorkloadCmd $WorkloadCommand
    $results.Add($baseline)
}

foreach ($f in $StressFractions) {
    $name = "Stress-{0:P0}" -f $f
    $stressed = Invoke-Measurement -Name $name -Fractions @($f)
    $results.Add($stressed)
}

$manifest = [PSCustomObject]@{
    RunId = $runStamp
    CreatedAt = (Get-Date -Format o)
    WorkloadCommand = $WorkloadCommand
    WarmupSec = $WarmupSec
    DurationSec = $DurationSec
    SampleIntervalSec = $SampleIntervalSec
    Scenarios = $results
}
$manifest | ConvertTo-Json -Depth 6 | Set-Content -Path $manifestPath

$lines = New-Object System.Collections.Generic.List[string]
$lines.Add("# Paging Performance Comparison")
$lines.Add("")
$lines.Add("- Run id: $runStamp")
$lines.Add("- Workload command: $WorkloadCommand")
$lines.Add("- Warmup (s): $WarmupSec")
$lines.Add("- Duration (s): $DurationSec")
$lines.Add("")
$lines.Add("| Scenario | Severity | Peak Reads/s | Peak Input/s | Peak Faults/s | Peak Pagefile % | Delta Pagefile % | Proof |")
$lines.Add("|---|---|---:|---:|---:|---:|---:|---|")

foreach ($r in $results) {
    $a = $r.SelectedAttempt
    $sev = Get-SeverityLabel -Attempt $a
    $line = "| {0} | {1} | {2:N2} | {3:N2} | {4:N2} | {5:N2} | {6:N2} | {7} |" -f $r.Name, $sev, [double]$a.PeakPageReadsPerSec, [double]$a.PeakPagesInputPerSec, [double]$a.PeakPageFaultsPerSec, [double]$a.PeakPageFileUsagePct, [double]$a.DeltaPageFileUsagePct, $a.HasProof
    $lines.Add($line)
}

$lines.Add("")
$lines.Add("## Scenario Artifacts")
foreach ($r in $results) {
    $lines.Add("- $($r.Name):")
    $lines.Add("  - Summary: $($r.SummaryPath)")
    $lines.Add("  - Report: $($r.ReportPath)")
}

Set-Content -Path $comparisonPath -Value $lines -Encoding UTF8

Write-Host ""
Write-Host "Performance paging simulation complete."
Write-Host "Manifest: $manifestPath"
Write-Host "Comparison: $comparisonPath"

<#
Author: Freeman Lo
#>

param(
    [string]$SummaryPath,
    [string]$OutputPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$resultsDir = Join-Path $PSScriptRoot "paging-results"

if (-not $SummaryPath) {
    $latest = Get-ChildItem -Path $resultsDir -Filter "paging-summary-*.json" | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $latest) {
        throw "No paging summary JSON files found in $resultsDir"
    }
    $SummaryPath = $latest.FullName
}

if (-not (Test-Path -Path $SummaryPath)) {
    throw "Summary file not found: $SummaryPath"
}

$summary = Get-Content -Path $SummaryPath -Raw | ConvertFrom-Json

$csvPath = $summary.CsvPath
if (-not [System.IO.Path]::IsPathRooted($csvPath)) {
    $csvPath = Join-Path (Split-Path -Path $SummaryPath -Parent) ([System.IO.Path]::GetFileName($csvPath))
}

if (-not (Test-Path -Path $csvPath)) {
    throw "CSV sample file not found: $csvPath"
}

if (-not $OutputPath) {
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($SummaryPath)
    $OutputPath = Join-Path (Split-Path -Path $SummaryPath -Parent) ($baseName -replace "paging-summary", "paging-proof")
    $OutputPath = "$OutputPath.md"
}

$rows = Import-Csv -Path $csvPath
if (-not $rows -or $rows.Count -eq 0) {
    throw "CSV has no rows: $csvPath"
}

function Get-Bar {
    param(
        [double]$Value,
        [double]$MaxValue,
        [int]$Width = 30
    )

    if ($MaxValue -le 0) {
        return ""
    }

    $len = [math]::Round(($Value / $MaxValue) * $Width)
    if ($len -lt 0) { $len = 0 }
    if ($len -gt $Width) { $len = $Width }
    return ("#" * $len)
}

function Get-BucketAverages {
    param(
        [Object[]]$Values,
        [int]$BucketCount = 10
    )

    if (-not $Values -or $Values.Count -eq 0) {
        return @()
    }

    $n = $Values.Count
    $actualBuckets = [math]::Min($BucketCount, $n)
    $bucketSize = [math]::Ceiling($n / $actualBuckets)
    $result = New-Object System.Collections.Generic.List[double]

    for ($i = 0; $i -lt $n; $i += $bucketSize) {
        $end = [math]::Min($i + $bucketSize - 1, $n - 1)
        $slice = $Values[$i..$end] | ForEach-Object { [double]$_ }
        $avg = ($slice | Measure-Object -Average).Average
        $result.Add([double]$avg)
    }

    return $result
}

function Get-PagingSeverity {
    param(
        [Object]$SelectedAttempt,
        [double]$AvailableMinMB
    )

    $score = 0
    $reasons = New-Object System.Collections.Generic.List[string]

    if ([double]$SelectedAttempt.PeakPageReadsPerSec -ge 1000) {
        $score += 2
        $reasons.Add("Peak Page Reads/sec >= 1000")
    } elseif ([double]$SelectedAttempt.PeakPageReadsPerSec -ge 100) {
        $score += 1
        $reasons.Add("Peak Page Reads/sec >= 100")
    }

    if ([double]$SelectedAttempt.PeakPagesInputPerSec -ge 5000) {
        $score += 2
        $reasons.Add("Peak Pages Input/sec >= 5000")
    } elseif ([double]$SelectedAttempt.PeakPagesInputPerSec -ge 500) {
        $score += 1
        $reasons.Add("Peak Pages Input/sec >= 500")
    }

    if ([double]$SelectedAttempt.PeakPageFaultsPerSec -ge 100000) {
        $score += 2
        $reasons.Add("Peak Page Faults/sec >= 100000")
    } elseif ([double]$SelectedAttempt.PeakPageFaultsPerSec -ge 20000) {
        $score += 1
        $reasons.Add("Peak Page Faults/sec >= 20000")
    }

    if ([double]$AvailableMinMB -le 200) {
        $score += 2
        $reasons.Add("AvailableMB minimum <= 200")
    } elseif ([double]$AvailableMinMB -le 1000) {
        $score += 1
        $reasons.Add("AvailableMB minimum <= 1000")
    }

    if ([double]$SelectedAttempt.DeltaPageFileUsagePct -ge 2) {
        $score += 1
        $reasons.Add("Pagefile delta >= 2% during run")
    }

    if ($SelectedAttempt.HasProof) {
        $score += 1
        $reasons.Add("Proof signals detected")
    }

    $label = "Light"
    if ($score -ge 7) {
        $label = "Heavy"
    } elseif ($score -ge 4) {
        $label = "Moderate"
    }

    return [PSCustomObject]@{
        Label = $label
        Score = $score
        Reasons = $reasons
    }
}

function Get-LevelFromThresholds {
    param(
        [double]$Value,
        [double]$High,
        [double]$Medium
    )

    if ($Value -ge $High) { return "High" }
    if ($Value -ge $Medium) { return "Moderate" }
    return "Low"
}

function Get-CounterStat {
    param(
        [Object[]]$Stats,
        [string]$Name
    )

    return $Stats | Where-Object { $_.Counter -eq $Name } | Select-Object -First 1
}

$counterStats = $rows |
    Group-Object Counter |
    ForEach-Object {
        $vals = $_.Group | ForEach-Object { [double]$_.Value }
        [PSCustomObject]@{
            Counter = $_.Name
            Samples = $vals.Count
            Min = ($vals | Measure-Object -Minimum).Minimum
            Avg = ($vals | Measure-Object -Average).Average
            Max = ($vals | Measure-Object -Maximum).Maximum
        }
    } |
    Sort-Object Counter

$selected = $summary.SelectedAttempt
$availableStat = $counterStats | Where-Object { $_.Counter -eq "AvailableMB" } | Select-Object -First 1
$availableMin = 0.0
if ($availableStat) {
    $availableMin = [double]$availableStat.Min
}
$severity = Get-PagingSeverity -SelectedAttempt $selected -AvailableMinMB $availableMin

$proofLines = @()
if ($selected.HasProof) {
    $proofLines += "- Proof observed: **True**"
    if ($selected.ProofSignals) {
        $signalParts = "$($selected.ProofSignals)" -split ";"
        foreach ($s in $signalParts) {
            $trimmed = $s.Trim()
            if ($trimmed) {
                $proofLines += "- Signal: $trimmed"
            }
        }
    }
} else {
    $proofLines += "- Proof observed: **False**"
}

$lines = New-Object System.Collections.Generic.List[string]
$lines.Add("# Paging Activity Proof Report")
$lines.Add("")
$lines.Add("- Computer: $($summary.ComputerName)")
$lines.Add("- Total visible memory (MB): $($summary.TotalVisibleMemoryMB)")
$lines.Add("- Duration (s): $($summary.DurationSec)")
$lines.Add("- Sample interval (s): $($summary.SampleIntervalSec)")
$lines.Add("- Summary file: $SummaryPath")
$lines.Add("- Samples file: $csvPath")
$lines.Add("")
$lines.Add("## Proof")
foreach ($p in $proofLines) { $lines.Add($p) }
$lines.Add("")
$lines.Add("## Verdict")
$lines.Add("- Paging severity: **$($severity.Label)** (score: $($severity.Score))")
foreach ($reason in $severity.Reasons) {
    $lines.Add("- Driver: $reason")
}
$lines.Add("")
$lines.Add("## Selected Attempt")
$lines.Add("- Target pressure (MB): $($selected.TargetPressureMB)")
$lines.Add("- Allocated by job (MB): $($selected.JobAllocatedMB)")
$lines.Add("- Peak Page Reads/sec: {0:N2}" -f [double]$selected.PeakPageReadsPerSec)
$lines.Add("- Peak Pages Input/sec: {0:N2}" -f [double]$selected.PeakPagesInputPerSec)
$lines.Add("- Peak Page Faults/sec: {0:N2}" -f [double]$selected.PeakPageFaultsPerSec)
$lines.Add("- Peak pagefile usage (%): {0:N2}" -f [double]$selected.PeakPageFileUsagePct)
$lines.Add("- Pagefile before (%): {0:N2}" -f [double]$selected.BeforePageFileUsagePct)
$lines.Add("- Pagefile after (%): {0:N2}" -f [double]$selected.AfterPageFileUsagePct)
$lines.Add("- Pagefile delta (%): {0:N2}" -f [double]$selected.DeltaPageFileUsagePct)
$lines.Add("")
$lines.Add("## Counter Statistics")
$lines.Add("| Counter | Samples | Min | Avg | Max |")
$lines.Add("|---|---:|---:|---:|---:|")
foreach ($row in $counterStats) {
    $line = "| $($row.Counter) | $($row.Samples) | {0:N2} | {1:N2} | {2:N2} |" -f [double]$row.Min, [double]$row.Avg, [double]$row.Max
    $lines.Add($line)
}
$lines.Add("")
$lines.Add("## Counter Statistics Notes")

$readsStat = Get-CounterStat -Stats $counterStats -Name "PageReadsPerSec"
$inputStat = Get-CounterStat -Stats $counterStats -Name "PagesInputPerSec"
$faultStat = Get-CounterStat -Stats $counterStats -Name "PageFaultsPerSec"
$pfUseStat = Get-CounterStat -Stats $counterStats -Name "PageFileUsagePct"
$availStat = Get-CounterStat -Stats $counterStats -Name "AvailableMB"
$commitStat = Get-CounterStat -Stats $counterStats -Name "CommittedBytes"

if ($readsStat) {
    $readsLevel = Get-LevelFromThresholds -Value ([double]$readsStat.Avg) -High 1000 -Medium 100
    $lines.Add(("- PageReadsPerSec: avg {0:N2}, max {1:N2} -> {2} hard-fault read pressure." -f [double]$readsStat.Avg, [double]$readsStat.Max, $readsLevel))
}
if ($inputStat) {
    $inputLevel = Get-LevelFromThresholds -Value ([double]$inputStat.Avg) -High 5000 -Medium 500
    $lines.Add(("- PagesInputPerSec: avg {0:N2}, max {1:N2} -> {2} page-in activity." -f [double]$inputStat.Avg, [double]$inputStat.Max, $inputLevel))
}
if ($faultStat) {
    $faultLevel = Get-LevelFromThresholds -Value ([double]$faultStat.Avg) -High 100000 -Medium 20000
    $lines.Add(("- PageFaultsPerSec: avg {0:N2}, max {1:N2} -> {2} memory fault churn (soft + hard)." -f [double]$faultStat.Avg, [double]$faultStat.Max, $faultLevel))
}
if ($pfUseStat) {
    $lines.Add(("- PageFileUsagePct: min {0:N2}, avg {1:N2}, max {2:N2} -> pagefile usage stayed in this band during capture." -f [double]$pfUseStat.Min, [double]$pfUseStat.Avg, [double]$pfUseStat.Max))
}
if ($availStat) {
    $availMin = [double]$availStat.Min
    $availState = if ($availMin -le 200) { "severe low-memory pressure" } elseif ($availMin -le 1000) { "moderate low-memory pressure" } else { "headroom remained" }
    $lines.Add(("- AvailableMB: min {0:N2}, avg {1:N2} -> {2}." -f [double]$availStat.Min, [double]$availStat.Avg, $availState))
}
if ($commitStat) {
    $lines.Add(("- CommittedBytes: avg {0:N2} GB, max {1:N2} GB -> sustained virtual memory demand." -f ([double]$commitStat.Avg / 1GB), ([double]$commitStat.Max / 1GB)))
}

$lines.Add("- Interpretation tip: High PageReadsPerSec and PagesInputPerSec together are the strongest evidence of heavy paging I/O.")
$lines.Add("")
$lines.Add("## Quick Visuals (ASCII)")
$lines.Add("Scale: each row is 10 time buckets across the run; longer bars mean higher average in that bucket.")
$lines.Add("")

$chartCounters = @("PageReadsPerSec", "PagesInputPerSec", "PageFileUsagePct", "AvailableMB")
foreach ($counterName in $chartCounters) {
    $series = $rows |
        Where-Object { $_.Counter -eq $counterName } |
        Sort-Object { [datetime]$_.Timestamp } |
        ForEach-Object { [double]$_.Value }

    if (-not $series -or $series.Count -eq 0) {
        continue
    }

    $bucketAverages = Get-BucketAverages -Values $series -BucketCount 10
    $maxVal = ($bucketAverages | Measure-Object -Maximum).Maximum
    $lines.Add("$counterName")
    for ($i = 0; $i -lt $bucketAverages.Count; $i++) {
        $bucketVal = [double]$bucketAverages[$i]
        $bar = Get-Bar -Value $bucketVal -MaxValue $maxVal -Width 30
        $lines.Add(("- B{0:D2}: {1,-30} {2,12:N2}" -f ($i + 1), $bar, $bucketVal))
    }
    $lines.Add("")
}

$lines.Add("Generated at: $(Get-Date -Format o)")

Set-Content -Path $OutputPath -Value $lines -Encoding UTF8

Write-Host "Analyzer complete."
Write-Host "Summary: $SummaryPath"
Write-Host "CSV: $csvPath"
Write-Host "Report: $OutputPath"
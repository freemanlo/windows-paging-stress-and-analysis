<#
Author: Freeman Lo
#>

param(
    [int]$DurationSec = 30,
    [int]$SampleIntervalSec = 1,
    [string]$OutputDir = ".\\paging-results",
    [double[]]$PressureFractions = @(0.50, 0.65, 0.80)
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if (-not (Test-Path -Path $OutputDir)) {
    New-Item -Path $OutputDir -ItemType Directory | Out-Null
}

$timestamp = Get-Date -Format "yyyyMMdd-HHmmss"

$totalMemKB = (Get-CimInstance Win32_OperatingSystem).TotalVisibleMemorySize
$totalMemMB = [math]::Floor($totalMemKB / 1024)

$counterMap = [ordered]@{
    "CommittedBytes" = "\Memory\Committed Bytes"
    "AvailableMB" = "\Memory\Available MBytes"
    "PageReadsPerSec" = "\Memory\Page Reads/sec"
    "PagesInputPerSec" = "\Memory\Pages Input/sec"
    "PageFaultsPerSec" = "\Memory\Page Faults/sec"
    "PageFileUsagePct" = "\Paging File(_Total)\% Usage"
}
$counterPaths = @($counterMap.Values)

function Get-CounterSnapshot {
    param([string[]]$Paths)

    $sampleSet = $null
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $result = @(Get-Counter -Counter $Paths -SampleInterval 1 -MaxSamples 1 -ErrorAction Stop)
        if ($result.Count -gt 0 -and $null -ne $result[0]) {
            $sampleSet = $result[0]
            break
        }
    }
    if ($null -eq $sampleSet) {
        throw "Failed to read performance counter snapshot after 3 attempts."
    }
    $sample = $sampleSet.CounterSamples
    $byPath = @{}
    foreach ($item in $sample) {
        $byPath[$item.Path] = [double]$item.CookedValue
    }
    return $byPath
}

function Run-Attempt {
    param(
        [double]$PressureFraction,
        [int]$DurationSeconds,
        [int]$IntervalSeconds
    )

    $targetMB = if ($PressureFraction -le 0) { 0 } else { [math]::Max(512, [math]::Floor($totalMemMB * $PressureFraction)) }
    $chunkMB = 64
    $chunkBytes = $chunkMB * 1MB
    $chunkCount = [math]::Ceiling($targetMB / $chunkMB)

    Write-Host "Starting attempt: target pressure = $targetMB MB ($([math]::Round($PressureFraction * 100, 1))% of visible RAM)."

    $before = Get-CounterSnapshot -Paths $counterPaths

    $job = Start-Job -ScriptBlock {
        param($ChunkCount, $ChunkBytes, $DurationSeconds)

        $buffers = New-Object System.Collections.Generic.List[byte[]]
        for ($i = 0; $i -lt $ChunkCount; $i++) {
            $buf = New-Object byte[] $ChunkBytes
            for ($j = 0; $j -lt $buf.Length; $j += 4096) {
                $buf[$j] = 1
            }
            $buffers.Add($buf)
        }

        $allocatedMB = [math]::Round(($ChunkCount * $ChunkBytes) / 1MB, 2)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($sw.Elapsed.TotalSeconds -lt $DurationSeconds) {
            [System.GC]::KeepAlive($buffers)
        }

        [PSCustomObject]@{
            AllocatedMB = $allocatedMB
            Chunks = $ChunkCount
            ChunkMB = [math]::Round($ChunkBytes / 1MB, 2)
        }
    } -ArgumentList $chunkCount, $chunkBytes, $DurationSeconds

    $counterData = @(Get-Counter -Counter $counterPaths -SampleInterval $IntervalSeconds -MaxSamples ([math]::Max(3, [math]::Ceiling($DurationSeconds / $IntervalSeconds))))

    Wait-Job -Job $job | Out-Null
    $jobResult = Receive-Job -Job $job
    Remove-Job -Job $job | Out-Null

    $after = Get-CounterSnapshot -Paths $counterPaths

    $rows = foreach ($sampleBatch in $counterData) {
        foreach ($sampleSet in $sampleBatch.CounterSamples) {
            $counterName = "Unknown"
            foreach ($entry in $counterMap.GetEnumerator()) {
                if ($sampleSet.Path -like "*$($entry.Value)") {
                    $counterName = $entry.Key
                    break
                }
            }
            [PSCustomObject]@{
                Timestamp = $sampleSet.TimeStamp.ToString("o")
                Path = $sampleSet.Path
                Value = [double]$sampleSet.CookedValue
                Counter = $counterName
            }
        }
    }

    $peakPageReads = ($rows | Where-Object { $_.Counter -eq "PageReadsPerSec" } | Measure-Object -Property Value -Maximum).Maximum
    $peakPagesInput = ($rows | Where-Object { $_.Counter -eq "PagesInputPerSec" } | Measure-Object -Property Value -Maximum).Maximum
    $peakPageFaults = ($rows | Where-Object { $_.Counter -eq "PageFaultsPerSec" } | Measure-Object -Property Value -Maximum).Maximum
    $peakPageFileUsage = ($rows | Where-Object { $_.Counter -eq "PageFileUsagePct" } | Measure-Object -Property Value -Maximum).Maximum

    $beforePageFileUsage = ($before.GetEnumerator() | Where-Object { $_.Key -like "*\paging file(_total)\% usage" } | Select-Object -First 1).Value
    $afterPageFileUsage = ($after.GetEnumerator() | Where-Object { $_.Key -like "*\paging file(_total)\% usage" } | Select-Object -First 1).Value
    $deltaPageFileUsage = [double]($afterPageFileUsage - $beforePageFileUsage)

    $proofSignals = @()
    if ($peakPageReads -gt 0.1) { $proofSignals += "Memory\\Page Reads/sec peak > 0" }
    if ($peakPagesInput -gt 0.1) { $proofSignals += "Memory\\Pages Input/sec peak > 0" }
    if ($peakPageFaults -gt 1000) { $proofSignals += "Memory\\Page Faults/sec peak is high" }
    if ($peakPageFileUsage -gt 0.5) { $proofSignals += "Paging File(_Total)\\% Usage > 0.5" }

    [PSCustomObject]@{
        TargetPressureMB = $targetMB
        PressureFraction = $PressureFraction
        JobAllocatedMB = $jobResult.AllocatedMB
        PeakPageReadsPerSec = [double]$peakPageReads
        PeakPagesInputPerSec = [double]$peakPagesInput
        PeakPageFaultsPerSec = [double]$peakPageFaults
        PeakPageFileUsagePct = [double]$peakPageFileUsage
        BeforePageFileUsagePct = [double]$beforePageFileUsage
        AfterPageFileUsagePct = [double]$afterPageFileUsage
        DeltaPageFileUsagePct = [double]$deltaPageFileUsage
        ProofSignals = ($proofSignals -join "; ")
        HasProof = ($proofSignals.Count -gt 0)
        Rows = $rows
    }
}

$attempts = New-Object System.Collections.Generic.List[object]
$final = $null

foreach ($fraction in $PressureFractions) {
    $result = Run-Attempt -PressureFraction $fraction -DurationSeconds $DurationSec -IntervalSeconds $SampleIntervalSec
    $attempts.Add($result)
    if ($result.HasProof) {
        $final = $result
        break
    }
}

if (-not $final) {
    $final = $attempts[$attempts.Count - 1]
}

$csvPath = Join-Path $OutputDir "paging-samples-$timestamp.csv"
$summaryPath = Join-Path $OutputDir "paging-summary-$timestamp.json"

$final.Rows | Export-Csv -Path $csvPath -NoTypeInformation

$summary = [PSCustomObject]@{
    ComputerName = $env:COMPUTERNAME
    TotalVisibleMemoryMB = $totalMemMB
    DurationSec = $DurationSec
    SampleIntervalSec = $SampleIntervalSec
    Attempts = $attempts | ForEach-Object {
        [PSCustomObject]@{
            TargetPressureMB = $_.TargetPressureMB
            PressureFraction = $_.PressureFraction
            JobAllocatedMB = $_.JobAllocatedMB
            PeakPageReadsPerSec = $_.PeakPageReadsPerSec
            PeakPagesInputPerSec = $_.PeakPagesInputPerSec
            PeakPageFaultsPerSec = $_.PeakPageFaultsPerSec
            PeakPageFileUsagePct = $_.PeakPageFileUsagePct
            BeforePageFileUsagePct = $_.BeforePageFileUsagePct
            AfterPageFileUsagePct = $_.AfterPageFileUsagePct
            DeltaPageFileUsagePct = $_.DeltaPageFileUsagePct
            ProofSignals = $_.ProofSignals
            HasProof = $_.HasProof
        }
    }
    SelectedAttempt = [PSCustomObject]@{
        TargetPressureMB = $final.TargetPressureMB
        PressureFraction = $final.PressureFraction
        JobAllocatedMB = $final.JobAllocatedMB
        PeakPageReadsPerSec = $final.PeakPageReadsPerSec
        PeakPagesInputPerSec = $final.PeakPagesInputPerSec
        PeakPageFaultsPerSec = $final.PeakPageFaultsPerSec
        PeakPageFileUsagePct = $final.PeakPageFileUsagePct
        BeforePageFileUsagePct = $final.BeforePageFileUsagePct
        AfterPageFileUsagePct = $final.AfterPageFileUsagePct
        DeltaPageFileUsagePct = $final.DeltaPageFileUsagePct
        ProofSignals = $final.ProofSignals
        HasProof = $final.HasProof
    }
    CsvPath = $csvPath
}

$summary | ConvertTo-Json -Depth 5 | Set-Content -Path $summaryPath

Write-Host ""
Write-Host "Paging measurement complete."
Write-Host "Summary: $summaryPath"
Write-Host "Samples: $csvPath"
Write-Host "Proof observed: $($final.HasProof)"
if ($final.ProofSignals) {
    Write-Host "Signals: $($final.ProofSignals)"
}

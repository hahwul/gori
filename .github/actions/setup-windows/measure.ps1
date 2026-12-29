# A hosted runner builds one batch at a time. Limit resident compiler pages
# only on disposable Windows runners. The OS can page out private memory
# above this budget, so report that separately from the peak working set.
param([string] $Bash, [switch] $WithTui)

$ErrorActionPreference = 'Stop'
$hosted = $IsWindows -and $env:RUNNER_ENVIRONMENT -eq 'github-hosted'
if ($hosted) {
    Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class CompilerMemory {
    public const uint HardMaxEnable = 0x4;
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool SetProcessWorkingSetSizeEx(
        IntPtr process, UIntPtr minimum, UIntPtr maximum, uint flags);
}
'@
}

$start = [System.Diagnostics.ProcessStartInfo]::new($Bash)
$start.UseShellExecute = $false
foreach ($arg in $args) {
    $start.ArgumentList.Add($arg)
}

$names = @('crystal', 'gori-crystal', 'spec')
# The waiting driver stays resident alongside its frontend. Leave room
# for both in the 4.25 GiB budget, including overhead between samples.
$budget = 4352MB
$limit = $budget - 64MB
if ($WithTui) {
    # The last shard normally compiles below 2 GiB. Reserve another
    # 768 MiB for ConPTY and the clipboard check if that shard grows.
    $limit = $budget - 768MB
    $names += 'gori', 'python', 'powershell', 'cmd', 'conhost', 'OpenConsole', 'winpty-agent'
}
$build = [System.Diagnostics.Process]::Start($start)
$peak = 0L
$privatePeak = 0L
$combinedPeak = 0L
$specPeak = 0L
$smokePeak = 0L
$seen = @{}
while (!$build.WaitForExit(500)) {
    $combined = 0L
    $specs = 0L
    $tui = 0L
    foreach ($process in Get-Process -Name $names -ErrorAction SilentlyContinue) {
        $started = $process.StartTime
        if ($null -eq $started -or $started -lt $build.StartTime) { continue }
        # The test pool runs after compilation. Measure it separately and
        # never apply the compiler's working set limit to test processes.
        if ($process.ProcessName -eq 'spec') {
            $specs += $process.WorkingSet64
            continue
        }
        if ($WithTui -and $process.ProcessName -notin 'crystal', 'gori-crystal') {
            $tui += $process.WorkingSet64
            continue
        }
        $compiler = $process
        $combined += $compiler.WorkingSet64
        $bytes = $compiler.PeakWorkingSet64
        if ($bytes -gt $peak) { $peak = $bytes }
        $allocated = $compiler.PrivateMemorySize64
        if ($allocated -gt $privatePeak) { $privatePeak = $allocated }
        # Exclude short toolchain probes.
        if (!$hosted -or $bytes -lt 512MB -or $seen[$compiler.Id] -eq $started) { continue }
        # A worker can finish after enumeration. Read the handle once and
        # distinguish a later compiler that happens to reuse the same PID.
        $handle = $compiler.Handle
        if ($null -eq $handle -or $handle -eq [IntPtr]::Zero -or $compiler.HasExited) { continue }
        $seen[$compiler.Id] = $started
        if (![CompilerMemory]::SetProcessWorkingSetSizeEx(
            $handle, 1MB, $limit, [CompilerMemory]::HardMaxEnable)) {
            $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
            if (!$compiler.HasExited) { Write-Warning "Could not limit compiler working set (Win32 error $code)" }
        }
    }
    if ($combined -gt $combinedPeak) { $combinedPeak = $combined }
    if ($specs -gt $specPeak) { $specPeak = $specs }
    if ($WithTui) {
        $smokePeak = [math]::Max($smokePeak, $tui + $combined + $specs)
    }
}
if ($peak) {
    [Console]::Error.WriteLine("Windows compiler: peak working set $([math]::Ceiling($peak / 1KB)) KiB")
    [Console]::Error.WriteLine("Windows compiler: sampled private bytes $([math]::Ceiling($privatePeak / 1KB)) KiB")
    [Console]::Error.WriteLine("Windows compiler: sampled combined working set $([math]::Ceiling($combinedPeak / 1KB)) KiB")
}
if ($specPeak) {
    [Console]::Error.WriteLine("Windows tests: sampled combined working set $([math]::Ceiling($specPeak / 1KB)) KiB")
}
if ($smokePeak) {
    [Console]::Error.WriteLine("Windows smoke: sampled combined working set $([math]::Ceiling($smokePeak / 1KB)) KiB")
}
exit $build.ExitCode

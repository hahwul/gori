# Run the same Git Bash entry point, keeping its stdout, stderr and exit status.
# A hosted runner builds one batch at a time. Windows tracks the high-water
# mark for each live compiler, including peaks between polls.
param([string] $Bash)

$ErrorActionPreference = 'Stop'
$start = [System.Diagnostics.ProcessStartInfo]::new($Bash)
$start.UseShellExecute = $false
foreach ($arg in $args) {
    $start.ArgumentList.Add($arg)
}

$build = [System.Diagnostics.Process]::Start($start)
$peak = 0L
while (!$build.WaitForExit(500)) {
    foreach ($compiler in Get-Process -Name crystal -ErrorAction SilentlyContinue) {
        $bytes = $compiler.PeakWorkingSet64
        if ($bytes -gt $peak) { $peak = $bytes }
    }
}
if ($peak) {
    [Console]::Error.WriteLine("Windows compiler: peak working set $([math]::Ceiling($peak / 1KB)) KiB")
}
exit $build.ExitCode

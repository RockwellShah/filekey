param([string] $What)
$ErrorActionPreference = "Stop"
try {
    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    $as = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq "AsTask" -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' }
    function Await($Work, $Type) { $task = @($as)[0].MakeGenericMethod($Type).Invoke($null, @($Work)); $task.Wait(); $task.Result }
    $kind = [Windows.ApplicationModel.StartupTask, Windows.ApplicationModel, ContentType = WindowsRuntime]
    $states = [Windows.ApplicationModel.StartupTaskState, Windows.ApplicationModel, ContentType = WindowsRuntime]
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $task = Await ($kind::GetAsync("FileKey")) $kind
    $said = "$What before: $($task.State) (in $($timer.ElapsedMilliseconds) ms)"
    $timer.Restart()
    if ($What -eq "enable") { $said += ", asked: $(Await ($task.RequestEnableAsync()) $states)" }
    if ($What -eq "disable") { $task.Disable() }
    $said += ", after: $($task.State) (in $($timer.ElapsedMilliseconds) ms)"
    $data = [Windows.Storage.ApplicationData, Windows.Storage, ContentType = WindowsRuntime]::Current
    $said += "`r`n  cache $($data.LocalCacheFolder.Path)`r`n  local $($data.LocalFolder.Path)"
    $package = [Windows.ApplicationModel.Package, Windows.ApplicationModel, ContentType = WindowsRuntime]::Current
    $said += "`r`n  package $($package.Id.FullName), $($package.SignatureKind)"
} catch { $said += "`r`n  failed: $_" }
Add-Content C:\look\task.txt $said

param(
    [ValidateRange(1, 600)][int]$Seconds = 60,
    [ValidateRange(0, 3)][int]$Slot = 0,
    [switch]$ValidateOnly
)
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @"
using System.Runtime.InteropServices;
public static class LarpGamepadCapture {
    [StructLayout(LayoutKind.Sequential)]
    public struct State {
        public uint Packet;
        public ushort Buttons;
        public byte LeftTrigger, RightTrigger;
        public short LeftX, LeftY, RightX, RightY;
    }
    [DllImport("xinput1_4.dll")]
    public static extern uint XInputGetState(uint userIndex, out State state);
}
"@
if ($ValidateOnly) {
    if ([Runtime.InteropServices.Marshal]::SizeOf([type][LarpGamepadCapture+State]) -ne 16) {
        throw 'Unexpected XInput state layout'
    }
    return
}
$state = [LarpGamepadCapture+State]::new()
if ([LarpGamepadCapture]::XInputGetState($Slot, [ref]$state) -ne 0) {
    throw "No Xbox controller on XInput slot $Slot. Slot numbers start at 0."
}
$path = Join-Path $PSScriptRoot ("logs\gamepad-{0}.csv" -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
Write-Host "Recording controller $Slot for $Seconds seconds in 5 seconds. Switch to the game."
Start-Sleep -Seconds 5
$writer = [IO.StreamWriter]::new($path)
try {
    $writer.WriteLine('elapsed_us,connected,buttons,left_trigger,right_trigger,left_x,left_y,right_x,right_y')
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $previous = ''
    while ($timer.Elapsed.TotalSeconds -lt $Seconds) {
        $state = [LarpGamepadCapture+State]::new()
        $connected = [LarpGamepadCapture]::XInputGetState($Slot, [ref]$state) -eq 0
        $row = '{0},{1},{2},{3},{4},{5},{6},{7}' -f [int]$connected, $state.Buttons, $state.LeftTrigger, $state.RightTrigger, $state.LeftX, $state.LeftY, $state.RightX, $state.RightY
        if ($row -ne $previous) {
            $us = [long]($timer.ElapsedTicks * (1000000.0 / [Diagnostics.Stopwatch]::Frequency))
            $writer.WriteLine("$us,$row")
            $previous = $row
        }
        Start-Sleep -Milliseconds 4
    }
    $writer.WriteLine("$($Seconds * 1000000),1,0,0,0,0,0,0,0")
} finally {
    $writer.Dispose()
}
Write-Host "Saved $path"

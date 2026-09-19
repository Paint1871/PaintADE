# Now-playing probe for PaintADE on Windows — GlobalSystemMediaTransportControls
# (GSMTC) via Windows PowerShell. WinRT async ops have no direct PowerShell
# await, so this uses the standard AsTask reflection shim. Included verbatim
# into host.rs via include_str! and executed by CI on windows-latest, so the
# script in the repo is always the one that runs on real Windows.
#
# Wire shape: player ␞ status ␞ position ␞ duration ␞ artist ␞ title
# (␞ = ASCII 30 record separator). The session's AppUserModelId doubles as
# the player name; artwork is a stream reference rather than a URL, so the
# field is omitted entirely.
[Console]::OutputEncoding=[Text.Encoding]::UTF8
Add-Type -AssemblyName System.Runtime.WindowsRuntime
$m=[System.WindowsRuntimeSystemExtensions].GetMethods()|?{$_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'}|select -First 1
function Await-Op($op,$t){$m.MakeGenericMethod($t).Invoke($null,@($op)).GetAwaiter().GetResult()}
$mgr=Await-Op ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager,Windows.Media.Control,ContentType=WindowsRuntime]::RequestAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager])
$s=$mgr.GetCurrentSession()
if($null -eq $s){exit 0}
$i=$s.GetPlaybackInfo()
$n=[int]$i.PlaybackStatus
# 4=Playing, 5=Paused — Stopped/Closed/Changing stay hidden.
if($n -ne 4 -and $n -ne 5){exit 0}
$p=Await-Op ($s.TryGetMediaPropertiesAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties])
$tl=$s.GetTimelineProperties()
$st=if($n -eq 4){'playing'}else{'paused'}
$f=@($s.SourceAppUserModelId,$st,[long][math]::Floor($tl.Position.TotalSeconds),[long][math]::Floor($tl.EndTime.TotalSeconds),($p.Artist -replace '[\r\n]+',' '),($p.Title -replace '[\r\n]+',' '))
[Console]::WriteLine($f -join [char]30)

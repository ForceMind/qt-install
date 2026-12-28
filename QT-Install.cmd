@echo off
setlocal DisableDelayedExpansion
set "QT_CHECK=0"
if /i "%~1"=="--check" set "QT_CHECK=1"
powershell.exe -NoProfile -STA -Command "$ErrorActionPreference='Stop';" ^
  "$ref='15ad425f06af98a39260889c0757f914ffbf17e3';" ^
  "$p=New-Object System.Diagnostics.Process;" ^
  "$p.StartInfo.FileName=(Get-Command gh.exe -CommandType Application).Source;" ^
  "$p.StartInfo.Arguments='api --hostname github.com --method HEAD --verbose repos/ForceMind/limit-up-sniper-live/tarball/'+$ref;" ^
  "$p.StartInfo.UseShellExecute=$false; $p.StartInfo.CreateNoWindow=$true;" ^
  "$p.StartInfo.RedirectStandardError=$true; $p.StartInfo.RedirectStandardOutput=$true;" ^
  "$p.StartInfo.EnvironmentVariables['GH_PROMPT_DISABLED']='1';" ^
  "$p.StartInfo.EnvironmentVariables.Remove('GH_DEBUG'); $null=$p.Start(); $err=$p.StandardError.ReadToEndAsync(); $resp=$p.StandardOutput.ReadToEndAsync();" ^
  "if(-not $p.WaitForExit(40000)){ $p.Kill(); throw 'GitHub timeout' };" ^
  "$pattern='(?im)^(?:< )?Location: https://codeload\.github\.com/ForceMind/limit-up-sniper-live/legacy\.tar\.gz/'+$ref+'\?token=([a-z0-9_.-]{8,2048})\s*$';" ^
  "if($p.ExitCode -ne 0 -or ($err.Result+[char]10+$resp.Result) -notmatch $pattern){throw 'No download authorization. Check gh login and network.'};" ^
  "$ticket=$Matches[1]; $p.Dispose(); $err=$null; $resp=$null;" ^
  "$line=' (set +x; set -e; f=$(mktemp); trap ''rm -f -- ~$f~'' EXIT; curl -qfsS --max-time 60 ~https://raw.githubusercontent.com/ForceMind/qt-install/main/install.sh?v=34f8bb294a8e~ -o ~$f~; echo 34f8bb294a8e672b8fc4c407edffc4d8dc70b2b8da2ae896b6b294b2a5e39247 ~$f~ | sha256sum -c --status - || { echo ~Installer changed~; exit 1; }; echo TICKET | sudo -n bash ~$f~ --source)';" ^
  "$line=$line.Replace([char]126,[char]34).Replace('TICKET',$ticket);" ^
  "Add-Type -AssemblyName System.Windows.Forms;" ^
  "$d=New-Object Windows.Forms.DataObject; $d.SetText($line);" ^
  "$marker=New-Object IO.MemoryStream; $marker.WriteByte(1); $marker.Position=0;" ^
  "$d.SetData('ExcludeClipboardContentFromMonitorProcessing', $marker);" ^
  "if($env:QT_CHECK -eq '1'){if($d.GetText() -cne $line){throw 'Data object failed'};Write-Output $line.Replace($ticket,'Sample_Test_Ticket');exit 0};" ^
  "[Windows.Forms.Clipboard]::SetDataObject($d,$true,5,150);" ^
  "if([Windows.Forms.Clipboard]::GetText() -cne $line){throw 'Clipboard busy. Retry.'};" ^
  "Write-Host 'Copied. Paste ONCE into the private Ubuntu Bash console now. Do not share.';" ^
  "Write-Host 'Expires in about 5 minutes. Press a key here after pasting to clear.';" ^
  "for($i=0;$i -lt 240;$i++){ Start-Sleep 1; if([Console]::KeyAvailable){ break } };" ^
  "if([Windows.Forms.Clipboard]::GetText() -ceq $line){[Windows.Forms.Clipboard]::Clear()}"
if errorlevel 1 (
  echo Command not copied. Check GitHub CLI access and retry.
  if "%QT_CHECK%"=="0" pause
  exit /b 1
)

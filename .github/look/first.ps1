# What the other person does in their first session.
Start-Transcript C:\look\first.txt
Add-AppxPackage C:\look\standin1.msix
$family = (Get-AppxPackage app.filekey.FileKey).PackageFamilyName
explorer.exe "shell:AppsFolder\$family!FileKey"
Start-Sleep 5
Invoke-CommandInDesktopPackage -PackageFamilyName $family -AppId FileKey -Command powershell.exe -Args "-NoProfile -ExecutionPolicy Bypass -File C:\look\task.ps1 enable" -PreventBreakaway
Start-Sleep 5
New-Item HKCU:\Software\Microsoft\Windows\CurrentVersion\Run -Force | New-ItemProperty -Name Look -Value 'cmd /c echo an ordinary entry ran >> C:\look\told.txt' | Out-Null
Stop-Transcript
Set-Content C:\look\first.done ""

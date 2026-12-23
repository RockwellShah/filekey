# What a crash leaves behind: a folder that was being decrypted, and FileKey's record of it, as core/src/files/ledger.rs writes that.
function New-Leftover {
    $left = (New-Item -ItemType Directory "$env:USERPROFILE\Documents\~filekey-00000000-0000-4000-8000-000000000000.tmp").FullName
    [void] (New-Item -ItemType Directory "$left\folder")
    Set-Content "$left\folder\secret.txt" "a secret"
    $number = [bigint]::Parse("0" + ("$(fsutil file queryFileID $left)" -replace ".*0x").Trim(), [Globalization.NumberStyles]::HexNumber)
    $disk = (Get-Volume -FilePath $left).UniqueId.Split("\")[3].ToLower()
    $hex = [Text.Encoding]::UTF8.GetBytes($disk), [Text.Encoding]::Unicode.GetBytes($left) | ForEach-Object { [Convert]::ToHexString($_).ToLower() }
    $record = (New-Item -ItemType Directory "$settings\Scratch" -Force).FullName
    [IO.File]::WriteAllText("$record\$("1".PadLeft(32, "0"))", "1 folder $number $($hex -join " ")`n")
    $left
}

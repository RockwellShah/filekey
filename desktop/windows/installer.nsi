; FileKey's installer for Windows, for whoever gets FileKey some other way than from the Microsoft Store. It installs FileKey for the
; person who runs it, so it never asks for an administrator. A newer one updates FileKey. make-installer.sh makes it, and gives VERSION,
; NUMBERS, LICENSES, X64, ARM64 and OUT.

Unicode true
SetCompressor /SOLID lzma
RequestExecutionLevel user
ManifestDPIAware true
ManifestSupportedOS Win10

!include FileFunc.nsh
!include LogicLib.nsh
!include MUI2.nsh
!include WinVer.nsh
!include x64.nsh

Name "FileKey"
OutFile "${OUT}"
InstallDir "$LOCALAPPDATA\Programs\FileKey"
BrandingText " "
AllowSkipFiles off
AutoCloseWindow true
ShowInstDetails nevershow
ShowUninstDetails nevershow

VIProductVersion "${NUMBERS}"
VIAddVersionKey "FileDescription" "Installs FileKey"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "LegalCopyright" "FileKey. GPL-3.0-or-later."
VIAddVersionKey "ProductName" "FileKey"
VIAddVersionKey "ProductVersion" "${VERSION}"

; It has nothing to ask. Once it's done, FileKey itself opens.
!define MUI_ICON "filekey.ico"
!define MUI_UNICON "filekey.ico"
!insertmacro MUI_PAGE_INSTFILES
!define MUI_UNCONFIRMPAGE_TEXT_TOP "This removes FileKey and its settings. Your files and your passkeys stay as they are: whatever is still encrypted opens on filekey.app, or once FileKey is installed again."
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"

!define CLASSES "Software\Classes"
!define KIND "FileKey.EncryptedFile"
!define UNINSTALL "Software\Microsoft\Windows\CurrentVersion\Uninstall\FileKey"
!define APP_PATH "Software\Microsoft\Windows\CurrentVersion\App Paths\FileKey.exe"
; FileKey turns these on and off itself, for Open at Login.
!define RUN "Software\Microsoft\Windows\CurrentVersion\Run"
!define RUN_APPROVED "Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run"
; The two items of the older right-click menu, as explorer/src/lib.rs has them.
!define ENCRYPT "{e7fa040e-48e8-4f06-bcd5-15fda973ba97}"
!define DECRYPT "{42b65e5a-1e46-4e3a-983b-ff641985f2d6}"

Var WasRunning

; What's in the folder that FileKey was built in, for one kind of processor.
!macro PROGRAM FROM
    File "/oname=FileKey.exe" "${FROM}\filekey.exe"
    File "${FROM}\filekey_explorer.dll"
!macroend

; Files and folders have the item if they're what WHEN says. Explorer asks that only of the one that was right-clicked, and then hands the
; library everything that's selected. It isn't told to ask the library for the item's text and whether it fits (ExplorerCommandHandler),
; because it leaves out items that do so with a class that's registered for one person only.
!macro ADD_ITEM NAME CLASS WHEN
  WriteRegStr HKCU "${CLASSES}\CLSID\${CLASS}" "" "${NAME} with FileKey"
  WriteRegStr HKCU "${CLASSES}\CLSID\${CLASS}\InprocServer32" "" "$INSTDIR\filekey_explorer.dll"
  WriteRegStr HKCU "${CLASSES}\CLSID\${CLASS}\InprocServer32" "ThreadingModel" "Apartment"
  WriteRegStr HKCU "${CLASSES}\AllFilesystemObjects\shell\FileKey.${NAME}" "" "${NAME} with FileKey"
  WriteRegStr HKCU "${CLASSES}\AllFilesystemObjects\shell\FileKey.${NAME}" "AppliesTo" '${WHEN}'
  WriteRegStr HKCU "${CLASSES}\AllFilesystemObjects\shell\FileKey.${NAME}" "Icon" '"$INSTDIR\FileKey.exe"'
  WriteRegStr HKCU "${CLASSES}\AllFilesystemObjects\shell\FileKey.${NAME}" "MultiSelectModel" "Player"
  WriteRegStr HKCU "${CLASSES}\AllFilesystemObjects\shell\FileKey.${NAME}" "NeverDefault" ""
  WriteRegStr HKCU "${CLASSES}\AllFilesystemObjects\shell\FileKey.${NAME}\command" "DelegateExecute" "${CLASS}"
!macroend

!macro REMOVE_ITEM NAME CLASS
  DeleteRegKey HKCU "${CLASSES}\AllFilesystemObjects\shell\FileKey.${NAME}"
  DeleteRegKey /ifempty HKCU "${CLASSES}\AllFilesystemObjects\shell"
  DeleteRegKey /ifempty HKCU "${CLASSES}\AllFilesystemObjects"
  DeleteRegKey HKCU "${CLASSES}\CLSID\${CLASS}"
!macroend

!macro FOR_BOTH UN INIT
; Explorer finds the classes only where 64-bit programs look for them.
Function ${INIT}
  SetRegView 64
  ; One at a time. The first one's window comes forward instead.
  System::Call 'kernel32::CreateMutex(p 0, i 0, t "app.filekey.installer") p .r0 ?e'
  Pop $0
  ${If} $0 = 183
    FindWindow $0 "#32770" "$(^SetupCaption)"
    ${If} $0 = 0
      FindWindow $0 "#32770" "$(^UninstallCaption)"
    ${EndIf}
    System::Call "user32::SetForegroundWindow(p r0)"
    Abort
  ${EndIf}
!if "${UN}" == ""
  ${IfNot} ${AtLeastWin10}
  ${OrIfNot} ${RunningX64}
    MessageBox MB_ICONSTOP "FileKey needs a 64-bit Windows 11." /SD IDOK
    Abort
  ${EndIf}
  ${IfNot} ${AtLeastBuild} 22621
    MessageBox MB_YESNO|MB_ICONEXCLAMATION "This version of Windows can't use passkeys with FileKey. It needs Windows 11, version 22H2 or later. Without that, FileKey can only decrypt files with a recovery code.$\n$\nInstall it anyway?" /SD IDYES IDYES go_on
    Abort
    go_on:
  ${EndIf}
!endif
FunctionEnd

; Quit the FileKey that runs, and wait until it's gone: once its file can be written to.
Function ${UN}Quit
  StrCpy $WasRunning ""
  ${IfNot} ${FileExists} "$INSTDIR\FileKey.exe"
    Return
  ${EndIf}
  FindWindow $0 "app.filekey.FileKey"
  ${If} $0 <> 0
    StrCpy $WasRunning "yes"
  ${EndIf}
  ; Also when it doesn't run, since this removes what a crash may have left behind. Nothing else would, once FileKey is gone.
  ExecWait '"$INSTDIR\FileKey.exe" --quit'
  again:
  ${For} $1 1 100
    ClearErrors
    FileOpen $0 "$INSTDIR\FileKey.exe" a
    ${IfNot} ${Errors}
      FileClose $0
      Return
    ${EndIf}
    Sleep 100
  ${Next}
  MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "FileKey is still running. Quit it, and then try again." /SD IDCANCEL IDRETRY again
  Abort
FunctionEnd

; Explorer holds on to the library that it has loaded, so that can't be replaced or removed. But it can move out of the way, and what
; was moved before goes now, if Explorer has let go of it. If FileKey itself goes, the rest ends up with Windows' temporary files.
Function ${UN}RemoveLibrary
  Delete "$INSTDIR\filekey_explorer.*.old"
  Delete "$INSTDIR\filekey_explorer.dll"
  ${If} ${FileExists} "$INSTDIR\filekey_explorer.dll"
    StrCpy $1 1
    ${While} ${FileExists} "$INSTDIR\filekey_explorer.$1.old"
      IntOp $1 $1 + 1
    ${EndWhile}
    Rename "$INSTDIR\filekey_explorer.dll" "$INSTDIR\filekey_explorer.$1.old"
  ${EndIf}
!if "${UN}" != ""
  FindFirst $0 $1 "$INSTDIR\filekey_explorer.*.old"
  ${While} $1 != ""
    GetTempFileName $2
    Delete "$2"
    Rename "$INSTDIR\$1" "$2"
    FindNext $0 $1
  ${EndWhile}
  FindClose $0
!endif
FunctionEnd
!macroend
!insertmacro FOR_BOTH "" ".onInit"
!insertmacro FOR_BOTH "un." "un.onInit"

Section
  Call Quit
  SetOutPath "$INSTDIR"
  Call RemoveLibrary
  ${If} ${IsNativeARM64}
!ifdef ARM64
    !insertmacro PROGRAM "${ARM64}"
!else
    MessageBox MB_ICONSTOP "This installer isn't for computers with an ARM processor." /SD IDOK
    Abort
!endif
  ${Else}
    !insertmacro PROGRAM "${X64}"
  ${EndIf}
  File "/oname=License.txt" "..\..\LICENSE"
  File "/oname=Third-party licenses.txt" "${LICENSES}"
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  CreateShortcut "$SMPROGRAMS\FileKey.lnk" "$INSTDIR\FileKey.exe"

  WriteRegStr HKCU "${CLASSES}\${KIND}" "" "FileKey encrypted file"
  WriteRegStr HKCU "${CLASSES}\${KIND}\DefaultIcon" "" '"$INSTDIR\FileKey.exe",-2'
  WriteRegStr HKCU "${CLASSES}\${KIND}\shell\open\command" "" '"$INSTDIR\FileKey.exe" "%1"'
  WriteRegStr HKCU "${CLASSES}\.filekey" "" "${KIND}"
  WriteRegStr HKCU "${CLASSES}\.filekey" "Content Type" "application/x-filekey"
  WriteRegStr HKCU "${CLASSES}\.filekey\OpenWithProgids" "${KIND}" ""
  WriteRegStr HKCU "${APP_PATH}" "" "$INSTDIR\FileKey.exe"

  ; These are in the older menu, which "Show more options" opens. Windows 11's own menu has room only for apps that come as packages.
  ; A folder's type is "Directory", whatever it's called.
  !insertmacro ADD_ITEM "Encrypt" "${ENCRYPT}" 'NOT System.ItemType:=".filekey"'
  !insertmacro ADD_ITEM "Decrypt" "${DECRYPT}" 'System.ItemType:=".filekey"'

  WriteRegStr HKCU "${UNINSTALL}" "DisplayName" "FileKey"
  WriteRegStr HKCU "${UNINSTALL}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKCU "${UNINSTALL}" "DisplayIcon" "$INSTDIR\FileKey.exe"
  WriteRegStr HKCU "${UNINSTALL}" "Publisher" "FileKey"
  WriteRegStr HKCU "${UNINSTALL}" "URLInfoAbout" "https://filekey.app"
  WriteRegStr HKCU "${UNINSTALL}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "${UNINSTALL}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
  WriteRegStr HKCU "${UNINSTALL}" "QuietUninstallString" '"$INSTDIR\Uninstall.exe" /S'
  WriteRegDWORD HKCU "${UNINSTALL}" "NoModify" 1
  WriteRegDWORD HKCU "${UNINSTALL}" "NoRepair" 1
  ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
  WriteRegDWORD HKCU "${UNINSTALL}" "EstimatedSize" $0

  ; Explorer looks again at what it knows about files.
  System::Call "shell32::SHChangeNotify(i 0x08000000, i 0, p 0, p 0)"

  ; An update that nobody sees leaves FileKey as it was.
  UserInfo::GetAccountType
  Pop $0
  ${If} ${Silent}
    ${If} $WasRunning != ""
      Exec '"$INSTDIR\FileKey.exe" --at-login'
    ${EndIf}
  ${ElseIf} $0 == "Admin"
    ; Through Explorer, so that FileKey doesn't run as an administrator only because the installer does.
    Exec '"$WINDIR\explorer.exe" "$INSTDIR\FileKey.exe"'
  ${Else}
    Exec '"$INSTDIR\FileKey.exe"'
  ${EndIf}
SectionEnd

Section "Uninstall"
  Call un.Quit
  Call un.RemoveLibrary
  Delete "$INSTDIR\FileKey.exe"
  Delete "$INSTDIR\License.txt"
  Delete "$INSTDIR\Third-party licenses.txt"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"
  Delete "$SMPROGRAMS\FileKey.lnk"
  ; Its settings, and the folder for its record of what it's writing. If that has something in it, it's about a disk that isn't connected
  ; now, and FileKey removes what's on that once it's installed again.
  Delete "$LOCALAPPDATA\FileKey\settings.json"
  RMDir "$LOCALAPPDATA\FileKey\Scratch"
  RMDir "$LOCALAPPDATA\FileKey"

  ; Other programs may open these files too, such as the FileKey from the Microsoft Store. What they put there stays.
  ReadRegStr $0 HKCU "${CLASSES}\.filekey" ""
  ${If} $0 == "${KIND}"
    DeleteRegValue HKCU "${CLASSES}\.filekey" ""
    DeleteRegValue HKCU "${CLASSES}\.filekey" "Content Type"
  ${EndIf}
  DeleteRegValue HKCU "${CLASSES}\.filekey\OpenWithProgids" "${KIND}"
  DeleteRegKey /ifempty HKCU "${CLASSES}\.filekey\OpenWithProgids"
  DeleteRegKey /ifempty HKCU "${CLASSES}\.filekey"
  DeleteRegKey HKCU "${CLASSES}\${KIND}"
  !insertmacro REMOVE_ITEM "Encrypt" "${ENCRYPT}"
  !insertmacro REMOVE_ITEM "Decrypt" "${DECRYPT}"
  DeleteRegKey HKCU "${APP_PATH}"
  DeleteRegValue HKCU "${RUN}" "FileKey"
  DeleteRegValue HKCU "${RUN_APPROVED}" "FileKey"
  DeleteRegKey HKCU "${UNINSTALL}"
  System::Call "shell32::SHChangeNotify(i 0x08000000, i 0, p 0, p 0)"
SectionEnd

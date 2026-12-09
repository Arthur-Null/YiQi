; C1, C6: 一炁输入法 Windows 安装程序（AMD64 + x86/x64 TSF）
Unicode true
!include "MUI2.nsh"
!include "x64.nsh"

Name "一炁输入法"
OutFile "../../dist/YiQi-Windows-Setup.exe"
InstallDir "$PROGRAMFILES64\YiQiInput"
InstallDirRegKey HKLM "Software\YiQi\Weasel" "WeaselRoot"
RequestExecutionLevel admin
!define MUI_ICON "../icons/YiQi.ico"
!define MUI_UNICON "../icons/YiQi.ico"
!define MUI_ABORTWARNING
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"

Function .onInit
  ${IfNot} ${IsNativeAMD64}
    MessageBox MB_ICONSTOP "此安装包适用于 AMD64 Windows。"
    Abort
  ${EndIf}
  SetShellVarContext all
FunctionEnd
Function un.onInit
  ${IfNot} ${IsNativeAMD64}
    Abort "此卸载程序适用于 AMD64 Windows。"
  ${EndIf}
  SetShellVarContext all
FunctionEnd

Section "一炁输入法" SecMain
  ; Only the independent YiQi processes are stopped; upstream Weasel stays untouched.
  nsExec::ExecToLog 'taskkill /F /IM YiQiDeployer.exe'
  nsExec::ExecToLog 'taskkill /F /IM YiQi.exe'
  nsExec::ExecToLog 'taskkill /F /IM YiQiServer.exe'
  Sleep 300
  SetOutPath "$INSTDIR"
  File "../../build/windows/stage/YiQi.exe"
  File "../../build/windows/stage/YiQiServer.exe"
  File "../../build/windows/stage/YiQiSetup.exe"
  File "../../build/windows/stage/YiQiDeployer.exe"
  File "../../build/windows/stage/*.dll"
  File "../../build/windows/stage/*.ime"
  File "../../build/windows/stage/Weasel-LICENSE.txt"
  File "../../build/windows/stage/yiqi-runtime.json"
  File /r "../../build/windows/stage/data"
  SetRegView 64
  WriteRegStr HKLM "Software\YiQi\Weasel" "WeaselRoot" "$INSTDIR"
  SetRegView 32
  WriteRegStr HKLM "Software\YiQi\Weasel" "WeaselRoot" "$INSTDIR"
  WriteRegStr HKCU "Software\YiQi\Weasel" "RimeUserDir" "$APPDATA\YiQi\Rime"
  CreateDirectory "$APPDATA\YiQi\Rime"

  nsExec::ExecToLog '"$INSTDIR\YiQiSetup.exe" /i'
  Pop $0
  StrCmp $0 "0" +3
    MessageBox MB_ICONSTOP "一炁输入法注册失败（$0）。"
    Abort "输入法注册失败"
  nsExec::ExecToLog '"$INSTDIR\YiQiDeployer.exe" /deploy'
  Pop $0
  StrCmp $0 "0" +3
    MessageBox MB_ICONSTOP "一炁输入法部署失败（$0）。"
    Abort "输入法部署失败"

  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "YiQiInputServer" '"$INSTDIR\YiQiServer.exe"'
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "YiQi" '"$INSTDIR\YiQi.exe"'
  CreateDirectory "$SMPROGRAMS\一炁输入法"
  CreateShortcut "$SMPROGRAMS\一炁输入法\一炁输入法.lnk" "$INSTDIR\YiQi.exe"
  CreateShortcut "$SMPROGRAMS\一炁输入法\卸载一炁输入法.lnk" "$INSTDIR\Uninstall.exe"
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\YiQi" "DisplayName" "一炁输入法"
  WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\YiQi" "UninstallString" '"$INSTDIR\Uninstall.exe"'
  WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\YiQi" "DisplayIcon" "$INSTDIR\YiQi.exe"
  WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\YiQi" "Publisher" "YiQi"
  WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\YiQi" "InstallLocation" "$INSTDIR"
  Exec '"$INSTDIR\YiQiServer.exe"'
  Exec '"$INSTDIR\YiQi.exe"'
SectionEnd

Section "Uninstall"
  nsExec::ExecToLog 'taskkill /F /IM YiQiServer.exe'
  nsExec::ExecToLog 'taskkill /F /IM YiQiDeployer.exe'
  nsExec::ExecToLog 'taskkill /F /IM YiQi.exe'
  Sleep 300
  nsExec::ExecToLog '"$INSTDIR\YiQiSetup.exe" /u'
  Pop $0
  StrCmp $0 "0" +3
    MessageBox MB_ICONSTOP "一炁输入法注销失败（$0），请关闭使用输入法的程序后重试。"
    Abort "输入法注销失败"
  DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "YiQiInputServer"
  DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "YiQi"
  DeleteRegKey HKCU "Software\YiQi\Weasel"
  Delete "$SMPROGRAMS\一炁输入法\一炁输入法.lnk"
  Delete "$SMPROGRAMS\一炁输入法\卸载一炁输入法.lnk"
  RMDir "$SMPROGRAMS\一炁输入法"
  !include "../../build/windows/owned-uninstall.nsh"
  DeleteRegKey HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\YiQi"
  DeleteRegKey HKLM "Software\YiQi\Weasel"
  SetRegView 64
  DeleteRegKey HKLM "Software\YiQi\Weasel"
SectionEnd

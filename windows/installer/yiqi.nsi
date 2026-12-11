; C1, C6: 一炁输入法 Windows 安装程序（AMD64 + x86/x64 TSF）
Unicode true
!include "MUI2.nsh"
!include "x64.nsh"

!ifndef STAGE_DIR
  !define STAGE_DIR "..\..\build\windows\stage"
!endif
!ifndef DIST_DIR
  !define DIST_DIR "..\..\dist"
!endif
!ifndef ICON_FILE
  !define ICON_FILE "..\icons\YiQi.ico"
!endif

Name "一炁输入法"
OutFile "${DIST_DIR}\YiQi-Windows-Setup.exe"
InstallDir "$PROGRAMFILES64\YiQi"
InstallDirRegKey HKLM "Software\YiQi\Weasel" "WeaselRoot"
RequestExecutionLevel admin
!define MUI_ICON "${ICON_FILE}"
!define MUI_UNICON "${ICON_FILE}"
!define MUI_ABORTWARNING
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"

; ADR-001: 设置窗口由 Microsoft Edge WebView2 运行时（Evergreen）承载。Windows 11 与绝大多数 Windows 10 已自带；
; 缺失时只提示并引导到微软官方下载页，输入法本体、托盘与剪贴板同步不受影响。
!define WEBVIEW2_GUID "{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}"
!define WEBVIEW2_URL "https://developer.microsoft.com/microsoft-edge/webview2/"

Function CheckWebView2
  SetRegView 64
  ReadRegStr $0 HKLM "SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\${WEBVIEW2_GUID}" "pv"
  SetRegView 32
  StrCmp $0 "" 0 +2
    ReadRegStr $0 HKLM "SOFTWARE\Microsoft\EdgeUpdate\Clients\${WEBVIEW2_GUID}" "pv"
  StrCmp $0 "" 0 +2
    ReadRegStr $0 HKCU "Software\Microsoft\EdgeUpdate\Clients\${WEBVIEW2_GUID}" "pv"
  StrCmp $0 "0.0.0.0" 0 +2
    StrCpy $0 ""
  StrCmp $0 "" 0 done
    MessageBox MB_YESNO|MB_ICONINFORMATION "一炁输入法已经安装好，可以正常打字和同步剪贴板。$\r$\n$\r$\n打开设置窗口还需要 Microsoft Edge WebView2 运行时，这台电脑上没有找到。是否现在打开微软官方下载页？" IDNO done
    ExecShell "open" "${WEBVIEW2_URL}"
  done:
FunctionEnd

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
  File "${STAGE_DIR}\YiQi.exe"
  File "${STAGE_DIR}\YiQiServer.exe"
  File "${STAGE_DIR}\YiQiSetup.exe"
  File "${STAGE_DIR}\YiQiDeployer.exe"
  File "${STAGE_DIR}\*.dll"
  File "${STAGE_DIR}\*.ime"
  File "${STAGE_DIR}\Weasel-LICENSE.txt"
  File "${STAGE_DIR}\yiqi-runtime.json"
  File /r "${STAGE_DIR}\data"
  ; 共享设置页：先清掉旧版本的页面文件，避免升级后残留
  RMDir /r "$INSTDIR\desktop-ui"
  File /r "${STAGE_DIR}\desktop-ui"
  SetRegView 64
  WriteRegStr HKLM "Software\YiQi\Weasel" "WeaselRoot" "$INSTDIR"
  SetRegView 32
  WriteRegStr HKLM "Software\YiQi\Weasel" "WeaselRoot" "$INSTDIR"
  SetShellVarContext current
  WriteRegStr HKCU "Software\YiQi\Weasel" "RimeUserDir" "$APPDATA\YiQi\Rime"
  CreateDirectory "$APPDATA\YiQi\Rime"
  SetShellVarContext all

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
  ; Desktop Explorer performs both launches with its ordinary user token.
  ; The GUI helper uses the documented IShellDispatch2 path, without plugins,
  ; console windows, or an elevated-launch fallback.
  nsExec::ExecToLog '"$INSTDIR\YiQiSetup.exe" /launch-user'
  Pop $0
  StrCmp $0 "0" +2
    MessageBox MB_ICONEXCLAMATION "一炁输入法已安装，但无法通过桌面启动（$0）。请从开始菜单打开一炁输入法。"
  Call CheckWebView2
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
  ; 设置窗口的 WebView2 缓存在当前用户的 %LOCALAPPDATA%\YiQi\WebView2（不含任何同步凭据）
  SetShellVarContext current
  RMDir /r "$LOCALAPPDATA\YiQi\WebView2"
  RMDir "$LOCALAPPDATA\YiQi"
  SetShellVarContext all
  SetOutPath "$TEMP"
  RMDir /r /REBOOTOK "$INSTDIR"
  DeleteRegKey HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\YiQi"
  DeleteRegKey HKLM "Software\YiQi\Weasel"
  SetRegView 64
  DeleteRegKey HKLM "Software\YiQi\Weasel"
SectionEnd

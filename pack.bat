@echo off
setlocal
set "CANGJIE_HOME=D:\tools\cangjie\sdk"
set "CANGJIE_STDX=D:/tools/cangjie/stdx/windows_x86_64_cjnative/static/stdx"
set "CANGJIE_STDX_ROOT=D:/tools/cangjie/stdx/windows_x86_64_cjnative"
set "WEBVIEW2_SDK_ROOT=D:/tools/cangjie/webview2sdk/sdk-1.0.2365.46"
set "PATH=%CANGJIE_HOME%\runtime\lib\windows_x86_64_cjnative;%CANGJIE_HOME%\bin;%CANGJIE_HOME%\tools\bin;%CANGJIE_HOME%\tools\lib;D:\tools\cangjie\stdx\windows_x86_64_cjnative\dynamic\stdx;D:\tools\cangjie\mingw\llvm-mingw-20260602-ucrt-x86_64\bin;%PATH%"

cd /d "%~dp0"
node scripts\build-ui.js || exit /b 1
bash scripts\pack-win-single.sh
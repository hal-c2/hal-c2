@echo off
rem Runs the MC under Task Scheduler or a console, and starts it again when it stops
rem to finish an update (exit status 75), as bin/hal-c2-service does on Linux and
rem macOS. bin\hal_c2.bat reads releases\start_erl.data each time, so the relaunch runs
rem the version the update installed. If that version fails to boot, the
rem start_erl.data it replaced is put back and the old one starts.
rem
rem `hal-c2-service install|status|restart|uninstall` manages this release with Task
rem Scheduler (`HalC2.Service.main/1`); `acp-mcp-bridge|acp-mcp-call` are the MCP bridge
rem and one-shot tool call an ACP agent runs (`HalC2.Mcp.BridgeCli`). `--home-dir <dir>`
rem and `--base-dir <dir>` choose the MC's home, as they do for bin/hal-c2-service.
setlocal
set "here=%~dp0"
set "releases=%here%..\releases"

for %%c in (install status restart uninstall) do (
  if "%~1"=="%%c" (
    call "%here%hal_c2.bat" eval "HalC2.Service.main(System.argv())" %*
    exit /b
  )
)
for %%c in (acp-mcp-bridge acp-mcp-call) do (
  if "%~1"=="%%c" (
    call "%here%hal_c2.bat" eval "HalC2.Mcp.BridgeCli.main(System.argv())" %*
    exit /b
  )
)

set "HAL_C2_SERVICE=1"

:start
call "%here%hal_c2.bat" start %*
set "status=%ERRORLEVEL%"
if "%status%"=="75" goto start
if "%status%"=="0" exit /b 0
if exist "%releases%\start_erl.data.previous" (
  move /y "%releases%\start_erl.data.previous" "%releases%\start_erl.data" >nul
  goto start
)
exit /b %status%

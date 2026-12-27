@echo off
setlocal
cd /d "%~dp0"
if "%QQ_BRIDGE_HOME%"=="" (
  python -m galaxy_qq_bridge serve %*
) else (
  python -m galaxy_qq_bridge --home "%QQ_BRIDGE_HOME%" serve %*
)

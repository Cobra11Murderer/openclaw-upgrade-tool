@echo off
node --no-warnings "%~dp0cli.js" %*
exit /b %ERRORLEVEL%

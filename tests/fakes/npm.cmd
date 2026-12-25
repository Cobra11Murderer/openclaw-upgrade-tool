@echo off
node --no-warnings "%~dp0npm.js" %*
exit /b %ERRORLEVEL%

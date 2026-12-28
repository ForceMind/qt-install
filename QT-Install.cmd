@echo off
setlocal
cd /d "%~dp0"
uv run --no-project --isolated --with tccli==3.1.230.1 --with tencentcloud-sdk-python==3.1.234 --with pycryptodome==4.8.1 python -I -B -X utf8 authorize.py
if errorlevel 1 echo Authorization did not finish. Check messages above. Do not share credentials.
pause

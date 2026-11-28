@echo off
setlocal
set "ROOT=%~dp0..\.."
cl /nologo /std:c++20 /O2 /MT /EHsc /W3 /LD /DNOMINMAX /I "%ROOT%\src\UEVR\include" "%~dp0stereofix.cpp" /Fo"%~dp0" /Fe"%~dp0stereofix.dll" /link /NOLOGO /INCREMENTAL:NO || exit /b 1
del /q "%~dp0stereofix.obj" "%~dp0stereofix.lib" "%~dp0stereofix.exp" 2>nul
echo Build OK: %~dp0stereofix.dll

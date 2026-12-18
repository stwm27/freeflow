# Compatibility entry point for the unified HTTPS deployment.
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$PSScriptRoot\..\stage08\run.ps1" Start
exit $LASTEXITCODE

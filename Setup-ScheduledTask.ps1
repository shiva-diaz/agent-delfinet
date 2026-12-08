# Registra (o re-registra) la tarea programada "DelfinNet Sync" para que corra
# oculta (sin ventana de PowerShell) cada 3 minutos.
#
# Uso: abrir PowerShell como administrador, pararse en esta carpeta, y ejecutar:
#   .\Setup-ScheduledTask.ps1

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$scriptPath = Join-Path $here 'Sync-DelfinNet.ps1'

if (-not (Test-Path $scriptPath)) {
    throw "No se encontro Sync-DelfinNet.ps1 en $here"
}

Unregister-ScheduledTask -TaskName "DelfinNet Sync" -Confirm:$false -ErrorAction SilentlyContinue

$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$scriptPath`""
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 3) -RepetitionDuration (New-TimeSpan -Days 3650)
$principal = New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\$env:USERNAME" -LogonType S4U -RunLevel Highest
# Si una corrida todavia esta activa cuando toca la siguiente, IGNORA el nuevo intento
# en vez de arrancar una segunda instancia en paralelo (eso fue lo que causo el reproceso
# masivo de historial: dos corridas simultaneas leyendo el mismo checkpoint viejo a la vez).
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -DontStopOnIdleEnd -ExecutionTimeLimit (New-TimeSpan -Minutes 10)

Register-ScheduledTask -TaskName "DelfinNet Sync" -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description "Sincroniza ventas, movimientos y stock de DelfinNet con inventario-factory"

Unregister-ScheduledTask -TaskName "DelfinNet Sync Full" -Confirm:$false -ErrorAction SilentlyContinue
$actionFull = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$scriptPath`" -Full"
$triggerFull = New-ScheduledTaskTrigger -Daily -At 3:00AM
$settingsFull = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
Register-ScheduledTask -TaskName "DelfinNet Sync Full" -Action $actionFull -Trigger $triggerFull -Principal $principal -Settings $settingsFull -Description "Reconciliacion completa diaria de stock y precios de DelfinNet"

Write-Host ""
Write-Host "Tareas registradas. Estado actual:"
Get-ScheduledTask -TaskName "DelfinNet Sync", "DelfinNet Sync Full"

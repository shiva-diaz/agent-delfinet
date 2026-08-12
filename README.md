# delfinet-sync-agent

Agente que corre en el servidor de DelfinNet-SFL (el mismo Windows Server donde está el SQL Server
`MEDICITY`). Cada vez que se ejecuta, revisa si hubo ventas nuevas (con o sin factura) desde la
última vez, y las manda por HTTPS al endpoint `/api/sync/delfinet` de `inventario-factory`
(desplegado en Vercel), que descuenta el stock correspondiente.

No requiere VPN ni abrir puertos entrantes: solo hace peticiones HTTPS salientes, igual que ya
hace el sfeAPI del servidor cuando habla con la SIN.

## Requisitos

- Windows Server con PowerShell (ya viene instalado, no hace falta nada nuevo).
- Un login de SQL Server de **solo lectura** sobre `MEDICITY` (recomendado — no usar `sa`).
  Ejemplo para crearlo:
  ```sql
  CREATE LOGIN sync_readonly WITH PASSWORD = 'una_password_fuerte';
  USE MEDICITY;
  CREATE USER sync_readonly FOR LOGIN sync_readonly;
  ALTER ROLE db_datareader ADD MEMBER sync_readonly;
  ```

## Instalación

1. Clonar este repo en el servidor, por ejemplo en `C:\DelfinNet-Sync\`.
2. Copiar `config.example.ps1` como `config.ps1` (mismo directorio) y completar:
   - `SqlUser` / `SqlPassword`: el login de solo lectura creado arriba.
   - `ApiUrl`: `https://inventario-medicity.vercel.app/api/sync/delfinet`
   - `ApiKey`: el mismo valor que la variable `SYNC_API_KEY` configurada en Vercel (pedírselo a
     quien administra el proyecto — no se sube a ningún repo).
3. Probar manualmente:
   ```powershell
   powershell -File C:\DelfinNet-Sync\Sync-DelfinNet.ps1
   ```
   Debería imprimir cuántas filas encontró y el resultado del envío. Revisar `sync.log` en la
   misma carpeta si hay errores.

## Programar la tarea (cada 3 minutos)

Desde una consola de PowerShell **como administrador**:

```powershell
$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
  -Argument '-NoProfile -ExecutionPolicy Bypass -File "C:\DelfinNet-Sync\Sync-DelfinNet.ps1"'
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 3) -RepetitionDuration (New-TimeSpan -Days 3650)
Register-ScheduledTask -TaskName "DelfinNet Sync" -Action $action -Trigger $trigger -RunLevel Highest -Description "Sincroniza ventas de DelfinNet con inventario-factory"
```

O por la interfaz gráfica: Programador de Tareas → Crear tarea básica → Desencadenador "Repetir
cada 3 minutos, indefinidamente" → Acción "Iniciar un programa" → `powershell.exe` con argumentos
`-NoProfile -ExecutionPolicy Bypass -File "C:\DelfinNet-Sync\Sync-DelfinNet.ps1"`.

## Cómo funciona el checkpoint

El agente no guarda estado localmente: en cada corrida le pregunta al propio endpoint
(`GET /api/sync/delfinet`) cuál fue el último `NotaDetId` procesado, y solo trae ventas
posteriores a ese punto. Si la tarea se reinicia, se pierde el log, o el servidor se reinicia,
no hay riesgo de perder ni duplicar sincronizaciones — el servidor (Firestore) es la única
fuente de verdad del progreso, y cada movimiento se procesa una sola vez (idempotente por
`NotaDetId`).

## Troubleshooting

- **401 unauthorized**: `ApiKey` en `config.ps1` no coincide con `SYNC_API_KEY` en Vercel.
- **Error de conexión SQL**: revisar que `sync_readonly` tenga permisos y que el server/puerto
  sean correctos (`localhost` debería andar siempre corriendo en el mismo servidor).
- **`unmatched` con NotaDetId**: el producto (`ItemId`) no existe en Firestore todavía. Pasa si
  se cargó un producto nuevo en DelfinNet después de la última carga base — hay que volver a
  correr el script de carga base (`scripts/sync-delfinet-baseline.js` en `inventario-factory`)
  para traerlo.

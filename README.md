# delfinet-sync-agent

Agente que corre en el servidor de DelfinNet-SFL (el mismo Windows Server donde está el SQL Server
`MEDICITY`). Cada 3 minutos revisa qué cambió en DelfinNet y lo manda por HTTPS al endpoint
`/api/sync/delfinet` de `inventario-factory` (desplegado en Vercel).

No requiere VPN ni abrir puertos entrantes: solo hace peticiones HTTPS salientes, igual que ya
hace el sfeAPI del servidor cuando habla con la SIN.

## Qué sincroniza

Tres feeds, cada uno con su propia marca de tiempo (basada en `dtLastUpdate_dt` de DelfinNet):

- **productos**: el stock real por almacén (`invItemSaldo`). El stock nunca se calcula restando
  ventas: siempre se copia el saldo que tiene DelfinNet, por eso entradas, traspasos, ajustes y
  anulaciones también quedan reflejados. Si el producto no existe en Firestore se crea completo
  (nombre, precio, costo, categoría); si ya existe, solo se actualiza su stock y no se toca nada
  de lo registrado antes. Los productos inactivos en DelfinNet se ignoran.
- **movimientos**: el kardex de la gestión vigente (stock inicial, entradas, salidas, traspasos y
  ajustes), con el saldo corrido por producto. Las notas anuladas no cuentan y, si una nota ya
  sincronizada se anula, se borra del kardex.
- **ventas**: la venta completa (cliente, total, método de pago, estado, cantidad de ítems).

Una vez al día (03:00) corre en modo `-Full`: revisa todos los productos y solo escribe en el
servidor lo que falta o cambió de stock. Eso corrige cualquier deriva y crea los productos nuevos
que todavía no tienen movimientos.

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

## Orden de puesta en marcha

1. En `inventario-factory`, ejecutar la carga base: `node --env-file=.env.local scripts/rebuild-delfinet.js`
   (simulación) y luego con `--apply`. Sin esto el agente se niega a correr.
2. Desplegar `inventario-factory` en Vercel con el endpoint nuevo.
3. Instalar el agente en el servidor (abajo).

## Instalación

1. Clonar este repo en el servidor, por ejemplo en `C:\DelfinNet-Sync\`.
2. Copiar `config.example.ps1` como `config.ps1` (mismo directorio) y completar:
   - `SqlUser` / `SqlPassword`: el login de solo lectura creado arriba.
   - `ApiUrl`: `https://inventario-medicity.vercel.app/api/sync/delfinet`
   - `ApiKey`: el mismo valor que la variable `SYNC_API_KEY` configurada en Vercel (pedírselo a
     quien administra el proyecto — no se sube a ningún repo).
3. Probar sin enviar nada (solo lee DelfinNet y cuenta lo que mandaría):
   ```powershell
   powershell -File C:\DelfinNet-Sync\Sync-DelfinNet.ps1 -DryRun -Since 2026-12-07T00:00:00
   ```
4. Probar de verdad:
   ```powershell
   powershell -File C:\DelfinNet-Sync\Sync-DelfinNet.ps1
   ```
   Revisar `sync.log` en la misma carpeta si hay errores.

## Programar las tareas

Desde una consola de PowerShell **como administrador**, en la carpeta del agente:

```powershell
.\Setup-ScheduledTask.ps1
```

Crea dos tareas ocultas: "DelfinNet Sync" (cada 3 minutos) y "DelfinNet Sync Full" (diaria, 03:00).

## Cómo funciona el estado

El agente no guarda estado local: en cada corrida le pregunta al endpoint (`GET /api/sync/delfinet`)
hasta dónde llegó cada feed, y pide a DelfinNet solo lo modificado desde ahí menos 10 minutos de
solape. Todo lo que se escribe es idempotente (se sobrescribe por id), así que el solape o una
corrida repetida no duplican nada. Si el servidor se reinicia o se pierde el log no se pierde
progreso.

## Troubleshooting

- **401 unauthorized**: `ApiKey` en `config.ps1` no coincide con `SYNC_API_KEY` en Vercel.
- **"El servidor aun no tiene carga base"**: falta correr `scripts/rebuild-delfinet.js --apply`.
- **Error de conexión SQL**: revisar que `sync_readonly` tenga permisos y que el server/puerto
  sean correctos (`localhost` debería andar siempre corriendo en el mismo servidor).
- **El stock de un producto no coincide**: ejecutar `Sync-DelfinNet.ps1 -Full` para forzar la
  reconciliación completa.

# Lee ventas nuevas (salidas de stock) de DelfinNet y las manda al endpoint de sync
# de inventario-factory. Pensado para correr como Tarea Programada de Windows cada 2-5 min.
#
# Uso manual: powershell -File Sync-DelfinNet.ps1

param(
    [switch]$Full,
    [switch]$DryRun,
    [string]$ConfigPath,
    [string]$Since
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ConfigPath) { $ConfigPath = Join-Path $here 'config.ps1' }
if (-not (Test-Path $ConfigPath)) {
    throw "Falta config.ps1. Copia config.example.ps1 como config.ps1 y completa los valores."
}
. $ConfigPath

$logFile = Join-Path $here 'sync.log'
$overlapMinutes = 10
$batchSize = [int]$Config.BatchSize
if (-not $batchSize -or $batchSize -le 0 -or $batchSize -gt 500) { $batchSize = 200 }

function Write-Log {
    param([string]$Message)
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Message"
    Add-Content -Path $logFile -Value $line -Encoding UTF8
    Write-Host $line
}

function Invoke-DelfinetApi {
    param([string]$Method, [object]$Body)
    $headers = @{ 'x-sync-key' = $Config.ApiKey }
    if ($Body) {
        $json = $Body | ConvertTo-Json -Depth 8 -Compress
        $bytes = [Text.Encoding]::UTF8.GetBytes($json)
        return Invoke-RestMethod -Uri $Config.ApiUrl -Method $Method -Headers $headers -Body $bytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 120
    }
    return Invoke-RestMethod -Uri $Config.ApiUrl -Method $Method -Headers $headers -TimeoutSec 60
}

function ConvertFrom-DbValue {
    param($Value)
    if ($Value -is [DBNull]) { return $null }
    return $Value
}

function Invoke-SqlRows {
    param($Connection, [string]$Query, [hashtable]$Parameters)
    $cmd = New-Object System.Data.SqlClient.SqlCommand $Query, $Connection
    $cmd.CommandTimeout = 120
    foreach ($key in $Parameters.Keys) {
        $p = $cmd.Parameters.Add("@$key", [System.Data.SqlDbType]::VarChar, 30)
        $p.Value = [string]$Parameters[$key]
    }
    $reader = $cmd.ExecuteReader()
    $rows = New-Object System.Collections.Generic.List[object]
    while ($reader.Read()) {
        $row = [ordered]@{}
        for ($i = 0; $i -lt $reader.FieldCount; $i++) {
            $row[$reader.GetName($i)] = ConvertFrom-DbValue $reader.GetValue($i)
        }
        $rows.Add($row)
    }
    $reader.Close()
    return , $rows
}

function Send-Feed {
    param([string]$Feed, $Rows, [scriptblock]$GetWatermark)
    $total = $Rows.Count
    if ($total -eq 0) {
        Write-Log "[$Feed] sin cambios"
        return
    }
    if ($DryRun) {
        Write-Log "[$Feed] DRYRUN: $total filas (no se envian)"
        return
    }
    for ($i = 0; $i -lt $total; $i += $batchSize) {
        $end = [Math]::Min($i + $batchSize - 1, $total - 1)
        $batch = @($Rows[$i..$end])
        $watermark = & $GetWatermark $batch[-1]
        $resp = Invoke-DelfinetApi -Method Post -Body @{ feed = $Feed; rows = $batch; watermark = $watermark }
        Write-Log "[$Feed] $($i + 1)-$($end + 1) de ${total}: $($resp | ConvertTo-Json -Compress)"
    }
}

$mutex = New-Object System.Threading.Mutex($false, 'Global\DelfinNetSyncAgent')
if (-not $mutex.WaitOne(0)) {
    Write-Log "Ya hay otra corrida en curso. Salgo."
    exit 0
}

$conn = $null
try {
    $mode = if ($Full) { 'FULL' } else { 'incremental' }
    Write-Log "=== Iniciando sync ($mode) ==="

    if ($DryRun) {
        if (-not $Since) { $Since = (Get-Date).AddDays(-1).ToString('yyyy-MM-ddTHH:mm:ss') }
        $state = [pscustomobject]@{ ready = $true; lastMovSync = $Since; lastSaldoSync = $Since; lastVentaSync = $Since }
    }
    else {
        $state = Invoke-DelfinetApi -Method Get
        if (-not $state.ready) {
            throw "El servidor aun no tiene carga base. Ejecutar scripts/rebuild-delfinet.js --apply en inventario-factory antes de activar el agente."
        }
    }
    Write-Log "Marcas: mov=$($state.lastMovSync) saldo=$($state.lastSaldoSync) venta=$($state.lastVentaSync)"

    $connStr = "Server=$($Config.SqlServer);Database=$($Config.SqlDatabase);User Id=$($Config.SqlUser);Password=$($Config.SqlPassword);TrustServerCertificate=True;Connect Timeout=15;"
    $conn = New-Object System.Data.SqlClient.SqlConnection $connStr
    $conn.Open()

    $gestionDecl = "DECLARE @g int = (SELECT TOP 1 GestionId FROM tblGestion WHERE CAST(GETDATE() AS date) BETWEEN FechaIni AND FechaFin);"

    $movQuery = @"
$gestionDecl
;WITH mov AS (
    SELECT nd.NotaDetId, nd.NotaId, nd.TipoNotaId, nd.ItemId, nd.AlmacenId,
           CONVERT(char(10), nd.Fecha, 23) AS Fecha,
           nd.CantidadEnt, nd.CantidadSal, nd.PrecioCos, nd.Importe,
           n.NotaNro, n.CompNro, n.ConFac, n.SinFac, n.TipoCompId, n.GestionId AS NotaGestion,
           CASE WHEN n.EstadoId = 12 THEN 1 ELSE 0 END AS Anulado,
           CASE WHEN n.dtLastUpdate_dt > nd.dtLastUpdate_dt THEN n.dtLastUpdate_dt ELSE nd.dtLastUpdate_dt END AS Upd,
           SUM(CASE WHEN n.EstadoId = 12 THEN 0 ELSE nd.CantidadEnt - nd.CantidadSal END)
               OVER (PARTITION BY nd.ItemId ORDER BY nd.NotaDetId ROWS UNBOUNDED PRECEDING) AS Balance
    FROM invNotaDet nd
    JOIN invNota n ON n.NotaId = nd.NotaId
    WHERE nd.GestionId = @g AND nd.AlmacenId <> 0
)
SELECT m.NotaDetId, m.NotaId, m.TipoNotaId, m.ItemId, i.ItemCod, i.ItemDes, m.AlmacenId, a.AlmacenDes, m.Fecha,
       m.CantidadEnt, m.CantidadSal, m.PrecioCos, m.Importe, m.NotaNro, v.VentaNro, m.ConFac, m.SinFac,
       m.Balance, m.Anulado, CONVERT(varchar(19), m.Upd, 126) AS Upd
FROM mov m
JOIN invAlmacen a ON a.AlmacenId = m.AlmacenId
LEFT JOIN invItem i ON i.ItemId = m.ItemId
LEFT JOIN venVenta v ON v.CompNro = m.CompNro AND v.GestionId = m.NotaGestion AND m.TipoNotaId = 3 AND m.TipoCompId = 3
WHERE m.Upd >= DATEADD(minute, -$overlapMinutes, CONVERT(datetime, @w, 126))
ORDER BY m.Upd, m.NotaDetId
"@

    $prodQuery = @"
$gestionDecl
SELECT s.ItemId, i.ItemCod, i.ItemDes, i.EstadoId, i.GrupoId, gr.GrupoCod, gr.GrupoDes,
       s.AlmacenId, a.AlmacenDes, s.Saldo, s.PrecioPPP,
       (SELECT AVG(ip.Precio) FROM invItemPrecio ip
          JOIN invEncPrecio ep ON ep.EncPrecioId = ip.EncPrecioId
          WHERE ip.ItemId = s.ItemId AND ip.Orden = 1 AND ip.EstadoId = 1 AND ep.EstadoId = 1) AS Precio,
       CONVERT(varchar(19), x.Upd, 126) AS Upd
FROM invItemSaldo s
JOIN (SELECT ItemId, MAX(dtLastUpdate_dt) AS Upd
      FROM invItemSaldo WHERE GestionId = @g
      GROUP BY ItemId
      HAVING MAX(dtLastUpdate_dt) >= DATEADD(minute, -$overlapMinutes, CONVERT(datetime, @w, 126))) x ON x.ItemId = s.ItemId
JOIN invItem i ON i.ItemId = s.ItemId
JOIN invAlmacen a ON a.AlmacenId = s.AlmacenId
LEFT JOIN invGrupo gr ON gr.GrupoId = i.GrupoId
WHERE s.GestionId = @g AND s.AlmacenId <> 0
ORDER BY x.Upd, s.ItemId, s.AlmacenId
"@

    $noSaldoQuery = @"
$gestionDecl
SELECT i.ItemId, i.ItemCod, i.ItemDes, i.EstadoId, i.GrupoId, gr.GrupoCod, gr.GrupoDes,
       (SELECT AVG(ip.Precio) FROM invItemPrecio ip
          JOIN invEncPrecio ep ON ep.EncPrecioId = ip.EncPrecioId
          WHERE ip.ItemId = i.ItemId AND ip.Orden = 1 AND ip.EstadoId = 1 AND ep.EstadoId = 1) AS Precio
FROM invItem i
LEFT JOIN invGrupo gr ON gr.GrupoId = i.GrupoId
WHERE i.EstadoId = 1
  AND NOT EXISTS (SELECT 1 FROM invItemSaldo s WHERE s.ItemId = i.ItemId AND s.GestionId = @g AND s.AlmacenId <> 0)
ORDER BY i.ItemId
"@

    $ventaQuery = @"
$gestionDecl
SELECT v.VentaId, v.VentaNro, CONVERT(char(10), v.Fecha, 23) AS Fecha, v.ConFac, v.SinFac, v.MontoNet, v.EstadoId,
       c.ClienteDes, tp.TipoPagoDes,
       (SELECT COUNT(*) FROM invNota n
          JOIN invNotaDet nd ON nd.NotaId = n.NotaId
          WHERE n.TipoNotaId = 3 AND n.TipoCompId = 3 AND n.EstadoId <> 12
            AND n.CompNro = v.CompNro AND n.GestionId = v.GestionId) AS Items,
       CONVERT(varchar(19), v.dtLastUpdate_dt, 126) AS Upd
FROM venVenta v
LEFT JOIN venCliente c ON c.ClienteId = v.ClienteId
LEFT JOIN comTipoPago tp ON tp.TipoPagoId = v.TipoPagoId
WHERE v.GestionId = @g
  AND v.dtLastUpdate_dt >= DATEADD(minute, -$overlapMinutes, CONVERT(datetime, @w, 126))
ORDER BY v.dtLastUpdate_dt, v.VentaId
"@

    $movRows = Invoke-SqlRows -Connection $conn -Query $movQuery -Parameters @{ w = $state.lastMovSync }
    $movPayload = New-Object System.Collections.Generic.List[object]
    foreach ($r in $movRows) {
        $movPayload.Add([ordered]@{
            notaDetId   = [int64]$r.NotaDetId
            notaId      = [int64]$r.NotaId
            tipoNotaId  = [int]$r.TipoNotaId
            itemId      = [int]$r.ItemId
            itemCod     = $r.ItemCod
            itemDes     = $r.ItemDes
            almacenId   = [int]$r.AlmacenId
            almacenDes  = $r.AlmacenDes
            fecha       = $r.Fecha
            cantidadEnt = [double]$r.CantidadEnt
            cantidadSal = [double]$r.CantidadSal
            precioCos   = if ($null -ne $r.PrecioCos) { [double]$r.PrecioCos } else { 0 }
            importe     = if ($null -ne $r.Importe) { [double]$r.Importe } else { 0 }
            notaNro     = if ($null -ne $r.NotaNro) { [int64]$r.NotaNro } else { $null }
            ventaNro    = if ($null -ne $r.VentaNro) { [int64]$r.VentaNro } else { $null }
            conFac      = [bool]$r.ConFac
            sinFac      = [bool]$r.SinFac
            balance     = [double]$r.Balance
            anulado     = ([int]$r.Anulado -eq 1)
            upd         = $r.Upd
        })
    }

    $prodWatermark = if ($Full) { '1900-01-01T00:00:00' } else { $state.lastSaldoSync }
    $saldoRows = Invoke-SqlRows -Connection $conn -Query $prodQuery -Parameters @{ w = $prodWatermark }
    $prodPayload = New-Object System.Collections.Generic.List[object]
    $byItem = [ordered]@{}
    if ($Full) {
        $noSaldoRows = Invoke-SqlRows -Connection $conn -Query $noSaldoQuery -Parameters @{}
        foreach ($r in $noSaldoRows) {
            $byItem[[string]$r.ItemId] = [ordered]@{
                itemId    = [int]$r.ItemId
                itemCod   = $r.ItemCod
                itemDes   = $r.ItemDes
                activo    = $true
                grupoId   = if ($null -ne $r.GrupoId) { [int]$r.GrupoId } else { $null }
                grupoCod  = $r.GrupoCod
                grupoDes  = $r.GrupoDes
                price     = if ($null -ne $r.Precio) { [double]$r.Precio } else { 0 }
                cost      = 0
                almacenes = New-Object System.Collections.Generic.List[object]
                upd       = '1900-01-01T00:00:00'
                costSum   = 0.0
                costN     = 0
            }
        }
    }
    foreach ($r in $saldoRows) {
        $key = [string]$r.ItemId
        if (-not $byItem.Contains($key)) {
            $byItem[$key] = [ordered]@{
                itemId   = [int]$r.ItemId
                itemCod  = $r.ItemCod
                itemDes  = $r.ItemDes
                activo   = ([int]$r.EstadoId -eq 1)
                grupoId  = if ($null -ne $r.GrupoId) { [int]$r.GrupoId } else { $null }
                grupoCod = $r.GrupoCod
                grupoDes = $r.GrupoDes
                price    = if ($null -ne $r.Precio) { [double]$r.Precio } else { 0 }
                cost     = 0
                almacenes = New-Object System.Collections.Generic.List[object]
                upd      = $r.Upd
                costSum  = 0.0
                costN    = 0
            }
        }
        $item = $byItem[$key]
        $item.almacenes.Add([ordered]@{
            almacenId  = [int]$r.AlmacenId
            almacenDes = $r.AlmacenDes
            saldo      = [double]$r.Saldo
        })
        if ($null -ne $r.PrecioPPP) {
            $item.costSum += [double]$r.PrecioPPP
            $item.costN += 1
        }
    }
    foreach ($item in $byItem.Values) {
        if ($item.costN -gt 0) { $item.cost = $item.costSum / $item.costN }
        $item.Remove('costSum')
        $item.Remove('costN')
        $prodPayload.Add($item)
    }

    $ventaRows = Invoke-SqlRows -Connection $conn -Query $ventaQuery -Parameters @{ w = $state.lastVentaSync }
    $ventaPayload = New-Object System.Collections.Generic.List[object]
    foreach ($r in $ventaRows) {
        $ventaPayload.Add([ordered]@{
            ventaId     = [int64]$r.VentaId
            ventaNro    = if ($null -ne $r.VentaNro) { [int64]$r.VentaNro } else { $null }
            fecha       = $r.Fecha
            clienteDes  = $r.ClienteDes
            montoNet    = if ($null -ne $r.MontoNet) { [double]$r.MontoNet } else { 0 }
            estadoId    = if ($null -ne $r.EstadoId) { [int]$r.EstadoId } else { $null }
            tipoPagoDes = $r.TipoPagoDes
            conFac      = [bool]$r.ConFac
            sinFac      = [bool]$r.SinFac
            items       = [int]$r.Items
            upd         = $r.Upd
        })
    }

    $conn.Close()
    $conn = $null

    Write-Log "Encontrados: movimientos=$($movPayload.Count) productos=$($prodPayload.Count) ventas=$($ventaPayload.Count)"

    $getUpd = { param($row) $row.upd }
    Send-Feed -Feed 'productos' -Rows $prodPayload -GetWatermark $getUpd
    Send-Feed -Feed 'movimientos' -Rows $movPayload -GetWatermark $getUpd
    Send-Feed -Feed 'ventas' -Rows $ventaPayload -GetWatermark $getUpd

    Write-Log "=== Sync OK ==="
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    exit 1
}
finally {
    if ($conn) { $conn.Close() }
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}

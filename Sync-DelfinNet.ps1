# Lee ventas nuevas (salidas de stock) de DelfinNet y las manda al endpoint de sync
# de inventario-factory. Pensado para correr como Tarea Programada de Windows cada 2-5 min.
#
# Uso manual: powershell -File Sync-DelfinNet.ps1

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$configPath = Join-Path $here 'config.ps1'

if (-not (Test-Path $configPath)) {
    throw "Falta config.ps1. Copia config.example.ps1 como config.ps1 y completa los valores."
}
. $configPath

$logFile = Join-Path $here 'sync.log'

function Write-Log {
    param([string]$Message)
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Message"
    Add-Content -Path $logFile -Value $line
    Write-Host $line
}

function Invoke-DelfinetApi {
    param(
        [string]$Method,
        [object]$Body
    )
    $headers = @{ 'x-sync-key' = $Config.ApiKey }
    if ($Body) {
        $json = $Body | ConvertTo-Json -Depth 6
        return Invoke-RestMethod -Uri $Config.ApiUrl -Method $Method -Headers $headers -Body $json -ContentType 'application/json'
    }
    return Invoke-RestMethod -Uri $Config.ApiUrl -Method $Method -Headers $headers
}

try {
    Write-Log "=== Iniciando sync ==="

    $checkpoint = Invoke-DelfinetApi -Method Get
    $lastId = [int64]$checkpoint.lastNotaDetId
    Write-Log "Checkpoint recibido: $lastId"

    $connStr = "Server=$($Config.SqlServer);Database=$($Config.SqlDatabase);User Id=$($Config.SqlUser);Password=$($Config.SqlPassword);TrustServerCertificate=True;"
    $conn = New-Object System.Data.SqlClient.SqlConnection $connStr
    $conn.Open()

    $query = @"
SELECT nd.NotaDetId, nd.Fecha, n.ConFac, n.SinFac, nd.ItemId, i.ItemCod, i.ItemDes,
       nd.CantidadSal, nd.PrecioCos, nd.Importe, nd.AlmacenId, a.AlmacenDes, n.CompNro,
       v.VentaId, v.VentaNro, v.MontoNet, c.ClienteDes, e.EstadoDes, tp.TipoPagoDes
FROM invNotaDet nd
JOIN invNota n ON n.NotaId = nd.NotaId
JOIN invAlmacen a ON a.AlmacenId = nd.AlmacenId
LEFT JOIN invItem i ON i.ItemId = nd.ItemId
LEFT JOIN venVenta v ON v.CompNro = n.CompNro AND n.TipoCompId = 3
LEFT JOIN venCliente c ON c.ClienteId = v.ClienteId
LEFT JOIN tblEstado e ON e.EstadoId = v.EstadoId
LEFT JOIN comTipoPago tp ON tp.TipoPagoId = v.TipoPagoId
WHERE nd.TipoNotaId = 3
  AND nd.NotaDetId > @lastId
ORDER BY nd.NotaDetId
"@
    $cmd = New-Object System.Data.SqlClient.SqlCommand $query, $conn
    $cmd.Parameters.AddWithValue('@lastId', $lastId) | Out-Null
    $reader = $cmd.ExecuteReader()

    $rows = @()
    while ($reader.Read()) {
        $rows += [ordered]@{
            notaDetId  = [int64]$reader['NotaDetId']
            fecha      = $reader['Fecha'].ToString('o')
            itemId     = [int]$reader['ItemId']
            itemCod    = if ($reader['ItemCod'] -is [DBNull]) { $null } else { $reader['ItemCod'] }
            itemDes    = if ($reader['ItemDes'] -is [DBNull]) { $null } else { $reader['ItemDes'] }
            cantidad   = [double]$reader['CantidadSal']
            unitCost   = if ($reader['PrecioCos'] -is [DBNull]) { 0 } else { [double]$reader['PrecioCos'] }
            totalCost  = if ($reader['Importe'] -is [DBNull]) { 0 } else { [double]$reader['Importe'] }
            almacenId  = [int]$reader['AlmacenId']
            almacenDes = $reader['AlmacenDes']
            conFac     = [bool]$reader['ConFac']
            sinFac     = [bool]$reader['SinFac']
            compNro    = if ($reader['CompNro'] -is [DBNull]) { $null } else { [int]$reader['CompNro'] }
            ventaId    = if ($reader['VentaId'] -is [DBNull]) { $null } else { [int64]$reader['VentaId'] }
            ventaNro   = if ($reader['VentaNro'] -is [DBNull]) { $null } else { [int]$reader['VentaNro'] }
            montoNet   = if ($reader['MontoNet'] -is [DBNull]) { $null } else { [double]$reader['MontoNet'] }
            clienteDes = if ($reader['ClienteDes'] -is [DBNull]) { $null } else { $reader['ClienteDes'] }
            estadoDes  = if ($reader['EstadoDes'] -is [DBNull]) { $null } else { $reader['EstadoDes'] }
            tipoPagoDes = if ($reader['TipoPagoDes'] -is [DBNull]) { $null } else { $reader['TipoPagoDes'] }
        }
    }
    $reader.Close()
    $conn.Close()

    Write-Log "Filas nuevas encontradas: $($rows.Count)"

    if ($rows.Count -eq 0) {
        Write-Log "Nada que sincronizar. Fin."
        exit 0
    }

    $batchSize = [int]$Config.BatchSize
    if (-not $batchSize -or $batchSize -le 0) { $batchSize = 200 }

    for ($i = 0; $i -lt $rows.Count; $i += $batchSize) {
        $end = [Math]::Min($i + $batchSize - 1, $rows.Count - 1)
        $batch = $rows[$i..$end]
        $resp = Invoke-DelfinetApi -Method Post -Body @{ rows = $batch }
        Write-Log "Batch $($i)-$($end): procesados=$($resp.processed) saltados=$($resp.skipped) sin_match=$($resp.unmatched.Count)"
        if ($resp.unmatched.Count -gt 0) {
            Write-Log "  NotaDetId sin producto match: $($resp.unmatched -join ', ')"
        }
    }

    Write-Log "=== Sync OK ==="
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    exit 1
}

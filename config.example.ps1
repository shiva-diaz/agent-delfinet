# Copia este archivo como config.ps1 (mismo directorio) y completa los valores reales.
# config.ps1 NO se sube a git (esta en .gitignore) porque tiene credenciales.

$Config = @{
    # SQL Server de DelfinNet. Como el agente corre en el mismo server, "localhost" alcanza.
    SqlServer   = "localhost"
    SqlDatabase = "MEDICITY"
    SqlUser     = "sync_readonly"   # recomendado: crear un login de solo lectura, no usar sa
    SqlPassword = "CAMBIAR_ESTO"

    # Endpoint del sync en inventario-factory (Vercel)
    ApiUrl      = "https://inventario-medicity.vercel.app/api/sync/delfinet"
    ApiKey      = "CAMBIAR_ESTO"   # debe coincidir con SYNC_API_KEY en Vercel

    # Cuantas filas mandar por request
    BatchSize   = 200
}

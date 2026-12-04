param(
    [Parameter(Mandatory = $true)][string]$ServerInstance,
    [Parameter(Mandatory = $true)][string]$ControlDatabase,
    [Parameter(Mandatory = $true)][string]$Destination
)

$ErrorActionPreference = 'Stop'
$connectionSettings = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
$connectionSettings.DataSource = $ServerInstance
$connectionSettings.InitialCatalog = $ControlDatabase
$connectionSettings.IntegratedSecurity = $true
$connectionSettings.Encrypt = $true

$connection = [System.Data.SqlClient.SqlConnection]::new($connectionSettings.ConnectionString)
$pending = [System.Collections.Generic.List[object]]::new()
$hasFailures = $false
try {
    $connection.Open()
    $query = $connection.CreateCommand()
    $query.CommandText = 'dbo.usp_GetPendingBackupCopies'
    $query.CommandType = [System.Data.CommandType]::StoredProcedure
    $reader = $query.ExecuteReader()
    try {
        while ($reader.Read()) {
            $pending.Add(@{ Id = $reader.GetGuid(0); Path = $reader.GetString(1) })
        }
    } finally {
        $reader.Dispose()
        $query.Dispose()
    }

    foreach ($backup in $pending) {
        $copied = $false
        $temporary = $null
        try {
            $name = [System.IO.Path]::GetFileName($backup.Path)
            $final = Join-Path $Destination $name
            $sourceHash = (Get-FileHash -LiteralPath $backup.Path -Algorithm SHA256).Hash
            if (![System.IO.File]::Exists($final)) {
                $temporary = Join-Path $Destination "$name.$([guid]::NewGuid()).partial"
                [System.IO.File]::Copy($backup.Path, $temporary)
                if ((Get-FileHash -LiteralPath $temporary -Algorithm SHA256).Hash -ne $sourceHash) {
                    throw 'Backup copy checksum mismatch.'
                }
                [System.IO.File]::Move($temporary, $final)
                $temporary = $null
            }
            $copied = (Get-FileHash -LiteralPath $final -Algorithm SHA256).Hash -eq $sourceHash
        } catch {
            Write-Warning "Could not copy backup $($backup.Id)."
        } finally {
            if ($temporary -and [System.IO.File]::Exists($temporary)) {
                try { [System.IO.File]::Delete($temporary) }
                catch { Write-Warning "Could not clean up temporary copy for $($backup.Id)." }
            }
        }
        if (!$copied) { $hasFailures = $true }

        $update = $connection.CreateCommand()
        try {
            $update.CommandText = 'dbo.usp_RecordBackupCopy'
            $update.CommandType = [System.Data.CommandType]::StoredProcedure
            $update.Parameters.Add('@BackupId', [System.Data.SqlDbType]::UniqueIdentifier).Value = $backup.Id
            $update.Parameters.Add('@Copied', [System.Data.SqlDbType]::Bit).Value = $copied
            $null = $update.ExecuteNonQuery()
        } finally {
            $update.Dispose()
        }
    }
} finally {
    $connection.Dispose()
}
if ($hasFailures) { throw 'One or more backup copies failed and will be retried on the next run.' }

param(
    [Parameter(Mandatory)]
    [ValidateSet('schema-only', 'dry-run', 'prod')]
    [string]$Mode
)

# ===== Configuration =====
$PgBin       = 'D:\Applications\PostgreSQL\18\bin'     # binaires de la NOUVELLE version
$DumpDir     = 'D:\tmp'
$OldPassword = '<your_value>'                              # postgres sur 5432
$NewPassword = '<your_value>'                              # postgres sur 5433
$OldConf     = 'D:\Applications\PostgreSQL\15\data\postgresql.conf'
$NewConf     = 'D:\Applications\PostgreSQL\18\data\postgresql.conf'
$OldService  = 'postgresql-x64-15'
$NewService  = 'postgresql-x64-18'
$MinFreeGB   = 20
$Jobs        = 4
# =========================

$ErrorActionPreference = 'Stop'
$env:PGCLIENTENCODING = 'UTF8'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
$Utf8 = New-Object Text.UTF8Encoding $false

$Old = @{ Port = 5432; Password = $OldPassword }
$New = @{ Port = 5433; Password = $NewPassword }

New-Item -ItemType Directory -Path $DumpDir -Force | Out-Null
$LogFile = Join-Path $DumpDir ('migration_{0}_{1:yyyyMMdd_HHmmss}.log' -f $Mode, (Get-Date))

function Write-Log([string]$Msg) {
    $stamp = '{0:yyyy-MM-dd HH:mm:ss}  ' -f (Get-Date)
    $pad   = ' ' * $stamp.Length
    $i = 0
    foreach ($part in ($Msg -split "`r?`n")) {
        $line = $(if ($i++ -eq 0) { $stamp } else { $pad }) + $part
        Write-Host $line
        Add-Content -Path $LogFile -Value $line -Encoding UTF8
    }
}

function Invoke-Pg([hashtable]$Srv, [string]$Exe, [string[]]$PgArgs) {
    $ErrorActionPreference = 'Continue'
    $env:PGPASSWORD = $Srv.Password
    $env:PGOPTIONS  = '-c client_min_messages=warning'   # masque les NOTICE du serveur
    $env:LC_MESSAGES = 'C'                                 # messages client en anglais (évite les accents en ANSI mal décodés)
    try {
        $out  = & (Join-Path $PgBin "$Exe.exe") -h localhost -p $Srv.Port -U postgres @PgArgs 2>&1
        $code = $LASTEXITCODE
    } finally {
        $env:PGPASSWORD  = $null
        $env:PGOPTIONS   = $null
        $env:LC_MESSAGES = $null
    }
    $errLines = @($out | Where-Object { $_ -is [Management.Automation.ErrorRecord] } |
        ForEach-Object { "$_".TrimEnd() } |
        Where-Object { $_ -and $_ -ne 'System.Management.Automation.RemoteException' -and $_ -notmatch '^\s*(NOTICE|INFO|DEBUG)\s*:' })
    if ($code -ne 0) {
        $msg = "$Exe a échoué (code $code) sur le port $($Srv.Port)`ncommande : $Exe $($PgArgs -join ' ')"
        if ($errLines.Count -gt 0) { $msg += "`n" + (($errLines | ForEach-Object { "  | $_" }) -join "`n") }
        else { $msg += "`n  (aucun message sur stderr)" }
        throw $msg
    }
    $errLines | ForEach-Object { Write-Log "  [$Exe] $_" }
    $out | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }
}

function Invoke-Sql([hashtable]$Srv, [string]$Sql) {
    $tmp = Join-Path $DumpDir '_query.sql'
    [IO.File]::WriteAllText($tmp, $Sql, $Utf8)
    try {
        Invoke-Pg $Srv 'psql' @('-X', '-q', '-A', '-t', '-v', 'ON_ERROR_STOP=1', '-d', 'postgres', '-f', $tmp)
    } catch {
        throw "$($_.Exception.Message)`nrequête : $Sql"
    }
}

function Lit([string]$s)   { "'" + $s.Replace("'", "''") + "'" }
function Ident([string]$s) { '"' + $s.Replace('"', '""') + '"' }

function Set-PgPort([string]$Conf, [int]$Port) {
    $text = [IO.File]::ReadAllText($Conf)
    $re = [regex]'(?m)^[ \t]*port[ \t]*=[ \t]*\d+'
    if ($re.IsMatch($text)) { $text = $re.Replace($text, "port = $Port") }
    else { $text += "`r`nport = $Port`r`n" }
    [IO.File]::WriteAllText($Conf, $text, $Utf8)
    Write-Log "Port $Port écrit dans $Conf"
}

try {
    Write-Log "=== Migration, mode $Mode ==="

    # Vérifications préalables
    $root = [IO.Path]::GetPathRoot((Resolve-Path $DumpDir).Path)
    $freeGB = [math]::Floor((New-Object IO.DriveInfo $root).AvailableFreeSpace / 1GB)
    if ($freeGB -lt $MinFreeGB) { throw "Espace libre insuffisant sur $root : $freeGB Go (minimum $MinFreeGB Go)" }

    $oldVer = [int](Invoke-Sql $Old 'SHOW server_version_num' | Select-Object -First 1)
    $newVer = [int](Invoke-Sql $New 'SHOW server_version_num' | Select-Object -First 1)
    Write-Log "Version 5432 : $oldVer / 5433 : $newVer"
    if ($oldVer -gt $newVer) { throw "La version sur 5432 ($oldVer) est plus récente que celle sur 5433 ($newVer)" }

    # Globals
    $globals      = Join-Path $DumpDir 'globals.sql'
    $globalsClean = Join-Path $DumpDir 'globals_clean.sql'
    Write-Log 'Dump des globals'
    Invoke-Pg $Old 'pg_dumpall' @('-g', '-f', $globals) | Out-Null
    $lines = [IO.File]::ReadAllLines($globals) |
        Where-Object { $_ -notmatch '^(CREATE|ALTER) ROLE postgres[ ;]' } |
        ForEach-Object {
            # CREATE ROLE idempotent : ignoré si le rôle existe déjà (les ALTER ROLE suivants mettent à jour les attributs)
            if ($_ -match '^CREATE ROLE .+;$') { 'DO $do$ BEGIN ' + $_ + ' EXCEPTION WHEN duplicate_object THEN NULL; END $do$;' }
            else { $_ }
        }
    [IO.File]::WriteAllLines($globalsClean, [string[]]$lines, $Utf8)
    Write-Log 'Restauration des globals sur 5433'
    Invoke-Pg $New 'psql' @('-X', '-q', '-d', 'postgres', '-f', $globalsClean) | Out-Null

    # Bases
    $dbs = @(Invoke-Sql $Old "SELECT datname FROM pg_database WHERE NOT datistemplate AND datallowconn AND datname <> 'postgres' ORDER BY 1" |
        Where-Object { $_ -and $_ -cne 'postgres' })   # garde-fou : jamais de nom vide (=> base par défaut postgres) ni postgres
    Write-Log ('Bases : ' + ($dbs -join ', '))

    if ($Mode -eq 'prod') {
        Write-Log 'Déconnexion de tous les clients sur 5432'
        Invoke-Sql $Old "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid()" | Out-Null
    }

    $failed = [ordered]@{}
    foreach ($db in $dbs) {
        $file = Join-Path $DumpDir "$db.dump"
        $etape = 'préparation'
        try {
            $locked = $false
            try {
                if ($Mode -eq 'prod') {
                    $locked = $true
                    Invoke-Sql $Old "ALTER DATABASE $(Ident $db) CONNECTION LIMIT 0" | Out-Null
                    Invoke-Sql $Old "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = $(Lit $db) AND pid <> pg_backend_pid()" | Out-Null
                }
                $etape = 'dump'
                Write-Log "[$db] dump depuis 5432"
                # Chaîne de connexion explicite : un nom contenant '=' ne peut pas être interprété comme conninfo
                $dumpArgs = @('-Fc', '-d', ("dbname='" + $db.Replace('\', '\\').Replace("'", "\'") + "'"), '-f', $file)
                if ($Mode -eq 'schema-only') { $dumpArgs += '--schema-only' }
                Invoke-Pg $Old 'pg_dump' $dumpArgs | Out-Null
            } finally {
                # Toujours remettre la limite à -1 sur 5432, succès ou échec
                if ($locked) {
                    try { Invoke-Sql $Old "ALTER DATABASE $(Ident $db) CONNECTION LIMIT -1" | Out-Null }
                    catch { Write-Log "[$db] ATTENTION : impossible de remettre CONNECTION LIMIT -1 sur 5432 : $($_.Exception.Message)" }
                }
            }
            $etape = 'restauration'
            Write-Log "[$db] restauration sur 5433"
            try {
                Invoke-Pg $New 'dropdb' @('--if-exists', '--force', $db) | Out-Null
                Invoke-Pg $New 'pg_restore' @('-C', '-d', 'postgres', '-j', $Jobs, $file) | Out-Null
            } finally {
                # Le dump a été pris avec CONNECTION LIMIT 0 : on force -1 sur la base restaurée (même partiellement)
                try {
                    $exists = Invoke-Sql $New "SELECT 1 FROM pg_database WHERE datname = $(Lit $db)" | Select-Object -First 1
                    if ($exists) { Invoke-Sql $New "ALTER DATABASE $(Ident $db) CONNECTION LIMIT -1" | Out-Null }
                } catch { Write-Log "[$db] ATTENTION : impossible de remettre CONNECTION LIMIT -1 sur 5433 : $($_.Exception.Message)" }
            }
            Write-Log "[$db] OK"
        } catch {
            Write-Log "[$db] ERREUR ($etape) : $($_.Exception.Message)"
            $failed[$db] = "($etape) $($_.Exception.Message)"
        }
    }

    if ($failed.Count -gt 0) {
        Write-Log "=== Récapitulatif des échecs ($($failed.Count)) ==="
        foreach ($k in $failed.Keys) { Write-Log "[$k] $($failed[$k])" }
        throw "Échec sur : $($failed.Keys -join ', ')"
    }

    # Bascule des ports
    if ($Mode -eq 'prod') {
        Write-Log 'Arrêt des services'
        Stop-Service -Name $OldService, $NewService -Force
        Copy-Item $OldConf "$OldConf.bak" -Force
        Copy-Item $NewConf "$NewConf.bak" -Force
        try {
            Set-PgPort $OldConf 5433
            Set-PgPort $NewConf 5432
            Write-Log 'Démarrage des services'
            Start-Service -Name $NewService, $OldService
            $ver = Invoke-Sql @{ Port = 5432; Password = $NewPassword } 'SHOW server_version_num' | Select-Object -First 1
            Write-Log "Version sur 5432 après bascule : $ver"
        } catch {
            Write-Log "ERREUR pendant la bascule, retour à la config d'origine : $_"
            Stop-Service -Name $OldService, $NewService -Force -ErrorAction SilentlyContinue
            Copy-Item "$OldConf.bak" $OldConf -Force
            Copy-Item "$NewConf.bak" $NewConf -Force
            Start-Service -Name $OldService, $NewService
            throw
        }

        Write-Log 'Analyse des statistiques sur 5432 (vacuumdb --analyze-in-stages)'
        Invoke-Pg @{ Port = 5432; Password = $NewPassword } 'vacuumdb' @('--all', '--analyze-in-stages') | ForEach-Object { Write-Log "  $_" }
    }

    Write-Log '=== Terminé ==='
    exit 0
} catch {
    Write-Log "ERREUR : $_"
    exit 1
}

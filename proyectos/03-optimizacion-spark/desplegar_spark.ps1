# =====================================================================
#  Paso 7 - Optimizacion de Spark + demo de streaming (eu-north-1)
#   Escenario:
#     1. Genera 3 lotes JSON de pagos (con duplicados = reintentos)
#     2. Sube lote1 y lote2 -> ejecuta en paralelo:
#          - dea-lab-spark-opt       (planes de ejecucion, broadcast, skew...)
#          - dea-lab-streaming-demo  (ejecucion 1)
#     3. Sube lote3 -> ejecuta dea-lab-streaming-demo otra vez (ejecucion 2)
#        para ver el checkpoint: solo procesa lo nuevo.
#  Uso:  powershell -ExecutionPolicy Bypass -File .\desplegar_spark.ps1
#  Coste aprox: 3 ejecuciones Flex de 2 workers G.1X -> ~0,05-0,08 USD
# =====================================================================
$ErrorActionPreference = "Continue"   # ver nota en 05_calidad/desplegar_dq.ps1
Set-Location $PSScriptRoot
$Region  = "eu-north-1"
$Account = (aws sts get-caller-identity --query Account --output text)
if ($LASTEXITCODE -ne 0) { throw "Sin credenciales: ejecuta 'aws login'" }
$Bucket  = "dea-lab-$Account-eun1"
$Role    = "dea-lab-glue-role"
$JobOpt  = "dea-lab-spark-opt"
$JobStr  = "dea-lab-streaming-demo"
$Tmp     = Join-Path $env:TEMP "dea-lab-spark"
New-Item -ItemType Directory -Force $Tmp | Out-Null

function Wait-Run($Job, $RunId) {
    while ($true) {
        $s = aws glue get-job-run --job-name $Job --run-id $RunId --region $Region --query JobRun.JobRunState --output text
        Write-Host "   $Job -> $s"
        if (@("SUCCEEDED", "FAILED", "TIMEOUT", "STOPPED", "ERROR") -contains $s) { break }
        Start-Sleep -Seconds 20
    }
    aws glue get-job-run --job-name $Job --run-id $RunId --region $Region `
        --query "JobRun.[JobRunState, ExecutionTime, DPUSeconds, ErrorMessage]" --output text
}

function Show-Log($RunId, $Tag) {
    $msgs = aws logs get-log-events --log-group-name /aws-glue/jobs/output --log-stream-name $RunId `
        --start-from-head --region $Region --query "events[].message" --output json | ConvertFrom-Json
    $msgs | ForEach-Object { $_ -split "`n" } | Where-Object { $_ -like "*$Tag*" } |
        ForEach-Object { Write-Host $_.TrimEnd() }
}

function New-GlueJob($Name, $Script, $JobArgs) {
    aws s3 cp $Script "s3://$Bucket/scripts/$Script" --region $Region | Out-Null
    aws glue get-job --job-name $Name --region $Region 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { Write-Host "   $Name ya existe (script actualizado)"; return }
    $def = @{
        Name = $Name; Role = $Role; GlueVersion = "5.0"; WorkerType = "G.1X"; NumberOfWorkers = 2
        ExecutionClass = "FLEX"; Timeout = 10; MaxRetries = 0; Tags = @{ Project = "dea-lab" }
        Command = @{ Name = "glueetl"; ScriptLocation = "s3://$Bucket/scripts/$Script"; PythonVersion = "3" }
        DefaultArguments = $JobArgs + @{ "--enable-metrics" = "false"; "--job-language" = "python";
                                         "--TempDir" = "s3://$Bucket/glue-temp/" }
    }
    $def | ConvertTo-Json -Depth 5 | Out-File -Encoding ascii "$Tmp\$Name.json"
    aws glue create-job --cli-input-json "file://$Tmp\$Name.json" --region $Region | Out-Null
    Write-Host "   $Name creado"
}

# ---------------------------------------------------------------------
# 1) Lotes de pagos (JSON Lines). Los duplicados conservan su event_ts
#    original, igual que un reintento real del productor.
# ---------------------------------------------------------------------
function New-Lote($File, $Ids) {
    $base = [datetime]"2026-11-28T10:00:00"
    $lines = foreach ($i in $Ids) {
        $ts = $base.AddSeconds($i * 3).ToString("yyyy-MM-ddTHH:mm:ss")
        $cuenta = "C{0:D2}" -f (($i % 20) + 1)
        $importe = [math]::Round((($i * 37) % 500) + 0.99, 2).ToString([Globalization.CultureInfo]::InvariantCulture)
        '{"pago_id":"P' + ('{0:D4}' -f $i) + '","cuenta_id":"' + $cuenta + '","importe":' + $importe + ',"event_ts":"' + $ts + '"}'
    }
    $lines | Out-File -Encoding ascii "$Tmp\$File"
    Write-Host ("   {0}: {1} pagos" -f $File, $lines.Count)
}
Write-Host "`n[1] Generando lotes"
New-Lote "lote1.json" (1..100)                       # 100 nuevos
New-Lote "lote2.json" ((81..100) + (101..180))       # 20 reintentos de lote1 + 80 nuevos
New-Lote "lote3.json" ((171..180) + (181..230))      # 10 reintentos de lote2 + 50 nuevos

Write-Host "[2] Reiniciando s3://$Bucket/stream/ y subiendo lote1 + lote2"
aws s3 rm "s3://$Bucket/stream/" --recursive --region $Region | Out-Null
aws s3 cp "$Tmp\lote1.json" "s3://$Bucket/stream/entrada/lote1.json" --region $Region | Out-Null
aws s3 cp "$Tmp\lote2.json" "s3://$Bucket/stream/entrada/lote2.json" --region $Region | Out-Null

Write-Host "[3] Jobs"
New-GlueJob $JobOpt "glue_job_spark_opt.py" @{ "--DATABASE" = "dea_lab"; "--enable-glue-datacatalog" = "true" }
New-GlueJob $JobStr "glue_job_streaming_demo.py" @{ "--BUCKET" = $Bucket }

Write-Host "[4] Ejecutando en paralelo: $JobOpt y $JobStr (ejecucion 1)"
$RunOpt  = aws glue start-job-run --job-name $JobOpt --region $Region --query JobRunId --output text
$RunStr1 = aws glue start-job-run --job-name $JobStr --region $Region --query JobRunId --output text
Wait-Run $JobStr $RunStr1
Wait-Run $JobOpt $RunOpt

Write-Host "`n[5] Subiendo lote3 y relanzando el consumidor (ejecucion 2, mismo checkpoint)"
aws s3 cp "$Tmp\lote3.json" "s3://$Bucket/stream/entrada/lote3.json" --region $Region | Out-Null
$RunStr2 = aws glue start-job-run --job-name $JobStr --region $Region --query JobRunId --output text
Wait-Run $JobStr $RunStr2

Write-Host "`n================ STREAMING - ejecucion 1 (lote1 + lote2) ================"
Show-Log $RunStr1 "dea-lab-stream"     # sin corchetes: en -like son comodines
Write-Host "`n================ STREAMING - ejecucion 2 (solo lote3 es nuevo) ================"
Show-Log $RunStr2 "dea-lab-stream"
Write-Host "`n================ OPTIMIZACION DE SPARK ================"
Show-Log $RunOpt "dea-lab-spark"

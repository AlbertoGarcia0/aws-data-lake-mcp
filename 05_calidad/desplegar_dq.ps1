# =====================================================================
#  Paso 5 - AWS Glue Data Quality (eu-north-1)
#   A) DQ sobre el Data Catalog: ruleset + evaluacion de raw_ventas
#   B) DQ dentro del ETL: job dea-lab-ventas-dq (cuarentena + circuit breaker)
#  Uso:  powershell -ExecutionPolicy Bypass -File .\desplegar_dq.ps1
#  Coste aprox: ~0,03-0,06 USD (dos ejecuciones de 2 workers G.1X, minimo 1 min)
# =====================================================================
# "Continue": en Windows PowerShell 5.1, con "Stop" cualquier texto que un comando nativo
# (aws) escriba en stderr aborta el script, aunque sea un "no existe" esperado.
# Los errores reales se comprueban con $LASTEXITCODE.
$ErrorActionPreference = "Continue"
Set-Location $PSScriptRoot
$Region  = "eu-north-1"
$Account = (aws sts get-caller-identity --query Account --output text)
if ($LASTEXITCODE -ne 0) { throw "Sin credenciales: ejecuta 'aws login'" }
$Bucket  = "dea-lab-$Account-eun1"
$Role    = "dea-lab-glue-role"
$Ruleset = "dea-lab-raw-ventas-rules"
$Job     = "dea-lab-ventas-dq"
$Tmp     = Join-Path $env:TEMP "dea-lab-dq"
New-Item -ItemType Directory -Force $Tmp | Out-Null

function Wait-Until($Desc, [scriptblock]$GetState, $Done) {
    while ($true) {
        $s = & $GetState
        Write-Host "   $Desc -> $s"
        if ($Done -contains $s) { return $s }
        Start-Sleep -Seconds 20
    }
}

# ---------------------------------------------------------------------
# A) DQ sobre el Data Catalog
# ---------------------------------------------------------------------
Write-Host "`n[A1] Ruleset '$Ruleset' sobre dea_lab.raw_ventas"
aws glue get-data-quality-ruleset --name $Ruleset --region $Region 2>$null | Out-Null
if ($LASTEXITCODE -eq 0) {
    aws glue update-data-quality-ruleset --name $Ruleset --ruleset file://ruleset_raw_ventas.dqdl --region $Region | Out-Null
} else {
    aws glue create-data-quality-ruleset --name $Ruleset --ruleset file://ruleset_raw_ventas.dqdl `
        --target-table "TableName=raw_ventas,DatabaseName=dea_lab" --tags Project=dea-lab --region $Region | Out-Null
}

Write-Host "[A2] Evaluacion del ruleset (2 workers, timeout 10 min)"
'{"GlueTable":{"DatabaseName":"dea_lab","TableName":"raw_ventas"}}' |
    Out-File -Encoding ascii "$Tmp\datasource.json"
$EvalRun = aws glue start-data-quality-ruleset-evaluation-run --data-source "file://$Tmp\datasource.json" `
    --role $Role --ruleset-names $Ruleset --number-of-workers 2 --timeout 10 --region $Region `
    --query RunId --output text
$st = Wait-Until "evaluacion $EvalRun" {
    aws glue get-data-quality-ruleset-evaluation-run --run-id $EvalRun --region $Region --query Status --output text
} @("SUCCEEDED", "FAILED", "STOPPED", "TIMEOUT")

if ($st -eq "SUCCEEDED") {
    $ResultId = aws glue get-data-quality-ruleset-evaluation-run --run-id $EvalRun --region $Region --query "ResultIds[0]" --output text
    Write-Host "`n[A3] Resultado ($ResultId)"
    aws glue get-data-quality-result --result-id $ResultId --region $Region --query "Score" --output text |
        ForEach-Object { Write-Host ("   Puntuacion: {0:P0}" -f [double]$_) }
    aws glue get-data-quality-result --result-id $ResultId --region $Region `
        --query "RuleResults[].[Result, Name, Description, EvaluationMessage]" --output table
} else {
    aws glue get-data-quality-ruleset-evaluation-run --run-id $EvalRun --region $Region --query ErrorString --output text
}

# ---------------------------------------------------------------------
# B) DQ dentro del ETL
# ---------------------------------------------------------------------
Write-Host "`n[B1] Subiendo script del job"
aws s3 cp glue_job_ventas_dq.py "s3://$Bucket/scripts/glue_job_ventas_dq.py" --region $Region | Out-Null

$jobDef = @{
    Name              = $Job
    Role              = $Role
    Command           = @{ Name = "glueetl"; ScriptLocation = "s3://$Bucket/scripts/glue_job_ventas_dq.py"; PythonVersion = "3" }
    DefaultArguments  = @{
        "--DATABASE"            = "dea_lab"
        "--SOURCE_TABLE"        = "raw_ventas"
        "--TARGET_TABLE"        = "processed_ventas_dq"
        "--TARGET_PATH"         = "s3://$Bucket/processed/ventas_dq/"
        "--QUARANTINE_PATH"     = "s3://$Bucket/quarantine/ventas/"
        "--MAX_FAIL_PCT"        = "10"
        "--job-bookmark-option" = "job-bookmark-disable"
        "--TempDir"             = "s3://$Bucket/glue-temp/"
        "--enable-metrics"      = "false"
        "--job-language"        = "python"
    }
    GlueVersion       = "5.0"
    WorkerType        = "G.1X"
    NumberOfWorkers   = 2
    ExecutionClass    = "FLEX"
    Timeout           = 10
    MaxRetries        = 0
    Tags              = @{ Project = "dea-lab" }
}
$jobDef | ConvertTo-Json -Depth 5 | Out-File -Encoding ascii "$Tmp\job.json"

aws glue get-job --job-name $Job --region $Region 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
    Write-Host "[B2] Creando job $Job"
    aws glue create-job --cli-input-json "file://$Tmp\job.json" --region $Region | Out-Null
} else {
    Write-Host "[B2] El job ya existe, se reutiliza"
}

Write-Host "[B3] Ejecutando job"
$RunId = aws glue start-job-run --job-name $Job --region $Region --query JobRunId --output text
$st = Wait-Until "job $Job" {
    aws glue get-job-run --job-name $Job --run-id $RunId --region $Region --query JobRun.JobRunState --output text
} @("SUCCEEDED", "FAILED", "TIMEOUT", "STOPPED", "ERROR")

aws glue get-job-run --job-name $Job --run-id $RunId --region $Region `
    --query "JobRun.[JobRunState, ExecutionTime, DPUSeconds, ErrorMessage]" --output table

Write-Host "`n[B4] Log del job (lineas [dea-lab-dq])"
$msgs = aws logs get-log-events --log-group-name /aws-glue/jobs/output --log-stream-name $RunId `
    --region $Region --query "events[].message" --output json | ConvertFrom-Json
$msgs | Where-Object { $_ -like "*dea-lab-dq*" } | ForEach-Object { Write-Host "   $($_.Trim())" }

Write-Host "`n[B5] Ficheros en cuarentena"
aws s3 ls "s3://$Bucket/quarantine/ventas/" --region $Region
Write-Host "`nListo. Consulta en Athena (workgroup dea-lab):"
Write-Host "   SELECT * FROM dea_lab.processed_ventas_dq LIMIT 10;"

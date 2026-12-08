# =====================================================================
#  Limpieza del laboratorio DEA (data lake de ventas) - eu-north-1
#  Borra TODOS los recursos creados. Es irreversible.
#  Uso:  powershell -ExecutionPolicy Bypass -File .\limpieza.ps1
# =====================================================================
$ErrorActionPreference = "Continue"
$Region  = "eu-north-1"
$Account = (aws sts get-caller-identity --query Account --output text)
$Bucket  = "dea-lab-$Account-eun1"
$Role    = "dea-lab-glue-role"

Write-Host "Se van a BORRAR en la cuenta $Account ($Region):"
Write-Host "  - Glue Jobs     dea-lab-ventas-raw-to-parquet, dea-lab-ventas-dq, dea-lab-spark-opt, dea-lab-streaming-demo"
Write-Host "  - Glue DQ       ruleset dea-lab-raw-ventas-rules"
Write-Host "  - Glue Crawler  dea-lab-raw-ventas-crawler"
Write-Host "  - Glue Database dea_lab (tablas raw_ventas, processed_ventas, processed_ventas_dq, quarantine_ventas)"
Write-Host "  - Athena WG     dea-lab (con su historial y named queries)"
Write-Host "  - IAM Role      $Role"
Write-Host "  - S3 Bucket     $Bucket (y TODO su contenido)"
Write-Host "  - Log groups    /aws-glue/crawlers, /aws-glue/jobs/{output,error,logs-v2}"
$ok = Read-Host "Escribe BORRAR para continuar"
if ($ok -ne "BORRAR") { Write-Host "Cancelado."; exit 1 }

Write-Host "`n[1/7] Glue Jobs y ruleset DQ"
aws glue delete-job --job-name dea-lab-ventas-raw-to-parquet --region $Region
aws glue delete-job --job-name dea-lab-ventas-dq --region $Region
aws glue delete-job --job-name dea-lab-spark-opt --region $Region
aws glue delete-job --job-name dea-lab-streaming-demo --region $Region
aws glue delete-data-quality-ruleset --name dea-lab-raw-ventas-rules --region $Region
Write-Host "[2/7] Glue Crawler";    aws glue delete-crawler --name dea-lab-raw-ventas-crawler --region $Region
Write-Host "[3/7] Glue Database";   aws glue delete-database --name dea_lab --region $Region
Write-Host "[4/7] Athena WG";       aws athena delete-work-group --work-group dea-lab --recursive-delete-option --region $Region

Write-Host "[5/7] IAM Role"
aws iam detach-role-policy --role-name $Role --policy-arn arn:aws:iam::aws:policy/service-role/AWSGlueServiceRole
aws iam delete-role-policy --role-name $Role --policy-name dea-lab-s3-access
aws iam delete-role --role-name $Role

Write-Host "[6/7] S3 Bucket"
aws s3 rm "s3://$Bucket" --recursive --region $Region
aws s3api delete-bucket --bucket $Bucket --region $Region

Write-Host "[7/7] CloudWatch Log groups de Glue"
foreach ($lg in "/aws-glue/crawlers", "/aws-glue/jobs/output", "/aws-glue/jobs/error", "/aws-glue/jobs/logs-v2") {
    aws logs delete-log-group --log-group-name $lg --region $Region
}

# --- Verificacion ---
Write-Host "`nVerificacion (deberian salir vacios o con error 'NotFound'):"
aws glue get-databases --region $Region --query "DatabaseList[?Name=='dea_lab'].Name" --output text
aws glue list-jobs --region $Region --query "JobNames[?starts_with(@,'dea-lab')]" --output text
aws s3api head-bucket --bucket $Bucket --region $Region
Write-Host "Limpieza terminada."

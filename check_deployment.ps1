
param(
    [string]$Region = "us-east-1",
    [string]$AccountId = "",
    [string]$ProjectPrefix = "smart-expense"
)

$ErrorActionPreference = "Stop"

# -----------------------------------
# Auto fetch AWS Account ID
# -----------------------------------
if (-not $AccountId) {
    $AccountId = (aws sts get-caller-identity --query "Account" --output text)
}

# -----------------------------------
# Resource Names
# -----------------------------------
$RawBucket = "$ProjectPrefix-raw-$AccountId"
$ProcessedBucket = "$ProjectPrefix-processed-$AccountId"

$GlueJobName = "$ProjectPrefix-etl"

$DatabaseName = "smart_expense_db"
$TableName = "processed_transactions"
$MonthlySummaryTable = "monthly_summary"
$AlertsTable = "expense_alerts"

$AthenaOutput = "s3://$ProcessedBucket/athena-results/"

# -----------------------------------
# ENV VARIABLES
# -----------------------------------
$EnvContent = @"
AWS_REGION=$Region

SEA_RAW_BUCKET=$RawBucket
SEA_PROCESSED_BUCKET=$ProcessedBucket

SEA_ATHENA_DATABASE=$DatabaseName
SEA_ATHENA_TABLE=$TableName

SEA_ATHENA_OUTPUT=$AthenaOutput
"@

Write-Host ""
Write-Host "=====================================" -ForegroundColor Green
Write-Host " GENERATED ENV VARIABLES " -ForegroundColor Green
Write-Host "=====================================" -ForegroundColor Green
Write-Host ""

Write-Host $EnvContent

# -----------------------------------
# Save .env file automatically
# -----------------------------------
$EnvPath = ".env"

$EnvContent | Out-File -FilePath $EnvPath -Encoding utf8

Write-Host ""
Write-Host ".env file created successfully at:" -ForegroundColor Cyan
Write-Host "$((Resolve-Path $EnvPath).Path)"
Write-Host ""

# -----------------------------------
# Export ENV variables for current session
# -----------------------------------
$env:AWS_REGION = $Region
$env:SEA_RAW_BUCKET = $RawBucket
$env:SEA_PROCESSED_BUCKET = $ProcessedBucket
$env:SEA_ATHENA_DATABASE = $DatabaseName
$env:SEA_ATHENA_TABLE = $TableName
$env:SEA_ATHENA_OUTPUT = $AthenaOutput

Write-Host "Environment variables loaded into current PowerShell session." -ForegroundColor Green

# -----------------------------------
# Latest Glue Run
# -----------------------------------
Write-Host ""
Write-Host "==> Latest Glue run" -ForegroundColor Cyan

$LatestRunId = aws glue get-job-runs `
    --job-name $GlueJobName `
    --max-results 1 `
    --query "JobRuns[0].Id" `
    --output text `
    --region $Region

if (-not $LatestRunId -or $LatestRunId -eq "None") {
    throw "No Glue runs found yet for $GlueJobName."
}

aws glue get-job-run `
    --job-name $GlueJobName `
    --run-id $LatestRunId `
    --query "JobRun.{RunId:Id,State:JobRunState,Started:StartedOn,Completed:CompletedOn,Error:ErrorMessage}" `
    --output table `
    --region $Region

$State = aws glue get-job-run `
    --job-name $GlueJobName `
    --run-id $LatestRunId `
    --query "JobRun.JobRunState" `
    --output text `
    --region $Region

if ($State -ne "SUCCEEDED") {

    Write-Host ""
    Write-Host "Glue is not finished successfully yet." -ForegroundColor Yellow
    Write-Host "Current state: $State" -ForegroundColor Yellow
    Write-Host "Run this checker again in 1-2 minutes."

    exit 0
}

# -----------------------------------
# Processed S3 Files
# -----------------------------------
Write-Host ""
Write-Host "==> Processed S3 output" -ForegroundColor Cyan

aws s3 ls "s3://$ProcessedBucket/processed/transactions/" `
    --recursive `
    --region $Region

# -----------------------------------
# Athena Repair
# -----------------------------------
Write-Host ""
Write-Host "==> Repairing Athena partitions" -ForegroundColor Cyan

$RepairQuery = "MSCK REPAIR TABLE $DatabaseName.$TableName;"

$RepairId = aws athena start-query-execution `
    --query-string $RepairQuery `
    --query-execution-context "Database=$DatabaseName" `
    --result-configuration "OutputLocation=$AthenaOutput" `
    --query "QueryExecutionId" `
    --output text `
    --region $Region

Start-Sleep -Seconds 5

aws athena get-query-execution `
    --query-execution-id $RepairId `
    --query "QueryExecution.Status.{State:State,Reason:StateChangeReason}" `
    --output table `
    --region $Region

$SummaryRepairQuery = "MSCK REPAIR TABLE $DatabaseName.$MonthlySummaryTable;"

$SummaryRepairId = aws athena start-query-execution `
    --query-string $SummaryRepairQuery `
    --query-execution-context "Database=$DatabaseName" `
    --result-configuration "OutputLocation=$AthenaOutput" `
    --query "QueryExecutionId" `
    --output text `
    --region $Region

Start-Sleep -Seconds 5

aws athena get-query-execution `
    --query-execution-id $SummaryRepairId `
    --query "QueryExecution.Status.{State:State,Reason:StateChangeReason}" `
    --output table `
    --region $Region

# -----------------------------------
# Athena Test Query
# -----------------------------------
Write-Host ""
Write-Host "==> Test query" -ForegroundColor Cyan

$TestQuery = @"
SELECT
    category,
    round(sum(amount), 2) AS total_spend,
    count(*) AS transactions
FROM $DatabaseName.$TableName
GROUP BY category
ORDER BY total_spend DESC;
"@

$TestId = aws athena start-query-execution `
    --query-string $TestQuery `
    --query-execution-context "Database=$DatabaseName" `
    --result-configuration "OutputLocation=$AthenaOutput" `
    --query "QueryExecutionId" `
    --output text `
    --region $Region

Start-Sleep -Seconds 5

aws athena get-query-execution `
    --query-execution-id $TestId `
    --query "QueryExecution.Status.{State:State,Reason:StateChangeReason}" `
    --output table `
    --region $Region

Write-Host ""
Write-Host "Athena result file:" -ForegroundColor Green
Write-Host "$AthenaOutput$TestId.csv"

Write-Host ""
Write-Host "==> Latest alerts" -ForegroundColor Cyan

$AlertQuery = @"
SELECT month, monthly_total, overspending_threshold, is_overspending, alert_message
FROM $DatabaseName.$AlertsTable
ORDER BY month DESC;
"@

$AlertId = aws athena start-query-execution `
    --query-string $AlertQuery `
    --query-execution-context "Database=$DatabaseName" `
    --result-configuration "OutputLocation=$AthenaOutput" `
    --query "QueryExecutionId" `
    --output text `
    --region $Region

Start-Sleep -Seconds 5

aws athena get-query-execution `
    --query-execution-id $AlertId `
    --query "QueryExecution.Status.{State:State,Reason:StateChangeReason}" `
    --output table `
    --region $Region

Write-Host ""
Write-Host "=====================================" -ForegroundColor Green
Write-Host " SETUP COMPLETE " -ForegroundColor Green
Write-Host "=====================================" -ForegroundColor Green

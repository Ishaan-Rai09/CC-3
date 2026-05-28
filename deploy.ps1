param(
    [string]$Region = "us-east-1",
    [string]$AccountId = "",
    [string]$ProjectPrefix = "smart-expense",
    [string]$RoleName = "LabRole"
)

$ErrorActionPreference = "Stop"
if (Get-Variable PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) {
    $PSNativeCommandUseErrorActionPreference = $false
}

function Write-Step($Message) {
    Write-Host ""
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Wait-AthenaQuery($QueryExecutionId, $Region) {
    while ($true) {
        $state = aws athena get-query-execution `
            --query-execution-id $QueryExecutionId `
            --query "QueryExecution.Status.State" `
            --output text `
            --region $Region

        if ($state -in @("SUCCEEDED", "FAILED", "CANCELLED")) {
            return $state
        }

        Start-Sleep -Seconds 2
    }
}

function Test-AwsResourceExists($Arguments) {
    $previousErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = "SilentlyContinue"
    try {
        $null = & aws @Arguments 2>$null
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }

    return ($exitCode -eq 0)
}

function Invoke-AwsIgnoreError($Arguments) {
    $previousErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = "SilentlyContinue"
    try {
        & aws @Arguments 2>$null | Out-Null
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
}

function New-ProjectBucket($BucketName, $Region) {
    if ($Region -eq "us-east-1") {
        & aws s3api create-bucket --bucket $BucketName --region $Region 2>$null | Out-Null
    } else {
        & aws s3api create-bucket `
            --bucket $BucketName `
            --region $Region `
            --create-bucket-configuration "LocationConstraint=$Region" 2>$null | Out-Null
    }

    if ($LASTEXITCODE -ne 0) {
        Write-Host "Bucket may already exist: $BucketName" -ForegroundColor Yellow
    }
}

function Invoke-AthenaStatement($Query, $Region, $OutputLocation, $DatabaseName = "") {
    $arguments = @(
        "athena", "start-query-execution",
        "--query-string", $Query,
        "--result-configuration", "OutputLocation=$OutputLocation",
        "--query", "QueryExecutionId",
        "--output", "text",
        "--region", $Region
    )

    if ($DatabaseName) {
        $arguments += @("--query-execution-context", "Database=$DatabaseName")
    }

    $queryId = & aws @arguments
    if ($LASTEXITCODE -ne 0) {
        throw "Athena query submission failed."
    }

    $state = Wait-AthenaQuery $queryId $Region
    if ($state -ne "SUCCEEDED") {
        throw "Athena query failed with state $state.`nQuery: $Query"
    }
}

Write-Step "Checking AWS credentials"
$identityJson = aws sts get-caller-identity --output json | ConvertFrom-Json
if (-not $AccountId) {
    $AccountId = $identityJson.Account
}

Write-Host "Using account: $AccountId"
Write-Host "Using region:  $Region"

$RawBucket = "$ProjectPrefix-raw-$AccountId"
$ProcessedBucket = "$ProjectPrefix-processed-$AccountId"
$GlueJobName = "$ProjectPrefix-etl"
$LambdaName = "$ProjectPrefix-trigger"
$DatabaseName = "smart_expense_db"
$TransactionsTable = "processed_transactions"
$MonthlySummaryTable = "monthly_summary"
$AlertsTable = "expense_alerts"
$ProcessedPrefix = "processed"
$AthenaOutput = "s3://$ProcessedBucket/athena-results/"
$GlueScriptS3 = "s3://$ProcessedBucket/scripts/expense_etl.py"

Write-Step "Finding IAM role"
$RoleArn = aws iam get-role --role-name $RoleName --query "Role.Arn" --output text
if ($LASTEXITCODE -ne 0 -or -not $RoleArn -or $RoleArn -eq "None") {
    throw "Could not find IAM role '$RoleName'. In AWS Learner Lab this is usually LabRole."
}
Write-Host "Using role: $RoleArn"

Write-Step "Creating S3 buckets"
New-ProjectBucket -BucketName $RawBucket -Region $Region
New-ProjectBucket -BucketName $ProcessedBucket -Region $Region

Write-Step "Uploading Glue PySpark script"
aws s3 cp "glue_job/expense_etl.py" $GlueScriptS3 --region $Region
if ($LASTEXITCODE -ne 0) {
    throw "Failed to upload Glue script to $GlueScriptS3."
}

Write-Step "Creating or updating Glue job"
$GlueExists = Test-AwsResourceExists -Arguments @("glue", "get-job", "--job-name", $GlueJobName, "--region", $Region)

$GlueCommand = @{
    Name = "glueetl"
    ScriptLocation = $GlueScriptS3
    PythonVersion = "3"
}

$DefaultArgs = @{
    "--job-language" = "python"
    "--enable-metrics" = "true"
    "--enable-continuous-cloudwatch-log" = "true"
    "--RAW_BUCKET" = $RawBucket
    "--RAW_KEY" = "uploads/transactions.csv"
    "--PROCESSED_BUCKET" = $ProcessedBucket
    "--PROCESSED_PREFIX" = $ProcessedPrefix
}

$GlueCreateInput = @{
    Name = $GlueJobName
    Role = $RoleArn
    Command = $GlueCommand
    DefaultArguments = $DefaultArgs
    GlueVersion = "4.0"
    WorkerType = "G.1X"
    NumberOfWorkers = 2
    Timeout = 10
} | ConvertTo-Json -Depth 10

$GlueUpdateInput = @{
    Role = $RoleArn
    Command = $GlueCommand
    DefaultArguments = $DefaultArgs
    GlueVersion = "4.0"
    WorkerType = "G.1X"
    NumberOfWorkers = 2
    Timeout = 10
} | ConvertTo-Json -Depth 10

$GlueCreatePath = Join-Path (Get-Location) "glue-create-job.json"
$GlueUpdatePath = Join-Path (Get-Location) "glue-update-job.json"
$GlueCreateInput | Out-File -LiteralPath $GlueCreatePath -Encoding ascii
$GlueUpdateInput | Out-File -LiteralPath $GlueUpdatePath -Encoding ascii

if ($GlueExists) {
    aws glue update-job `
        --job-name $GlueJobName `
        --job-update "file://$GlueUpdatePath" `
        --region $Region
} else {
    aws glue create-job `
        --cli-input-json "file://$GlueCreatePath" `
        --region $Region
}

if ($LASTEXITCODE -ne 0) {
    throw "Glue job deployment failed."
}

Write-Step "Packaging Lambda function"
$ZipPath = Join-Path (Get-Location) "lambda-trigger.zip"
if (Test-Path $ZipPath) {
    Remove-Item -LiteralPath $ZipPath -Force
}
Compress-Archive -Path "lambda\*" -DestinationPath $ZipPath -Force

Write-Step "Creating or updating Lambda function"
$LambdaExists = Test-AwsResourceExists -Arguments @("lambda", "get-function", "--function-name", $LambdaName, "--region", $Region)

if ($LambdaExists) {
    aws lambda update-function-code `
        --function-name $LambdaName `
        --zip-file "fileb://$ZipPath" `
        --region $Region

    aws lambda update-function-configuration `
        --function-name $LambdaName `
        --runtime "python3.11" `
        --handler "trigger.lambda_handler" `
        --timeout 60 `
        --role $RoleArn `
        --environment "Variables={GLUE_JOB_NAME=$GlueJobName,PROCESSED_BUCKET=$ProcessedBucket,PROCESSED_PREFIX=$ProcessedPrefix}" `
        --region $Region
} else {
    aws lambda create-function `
        --function-name $LambdaName `
        --runtime "python3.11" `
        --role $RoleArn `
        --handler "trigger.lambda_handler" `
        --zip-file "fileb://$ZipPath" `
        --timeout 60 `
        --environment "Variables={GLUE_JOB_NAME=$GlueJobName,PROCESSED_BUCKET=$ProcessedBucket,PROCESSED_PREFIX=$ProcessedPrefix}" `
        --region $Region
}

if ($LASTEXITCODE -ne 0) {
    throw "Lambda deployment failed."
}

Write-Step "Allowing S3 to invoke Lambda"
$StatementId = "AllowS3InvokeSmartExpense"
Invoke-AwsIgnoreError -Arguments @("lambda", "remove-permission", "--function-name", $LambdaName, "--statement-id", $StatementId, "--region", $Region)
aws lambda add-permission `
    --function-name $LambdaName `
    --statement-id $StatementId `
    --action "lambda:InvokeFunction" `
    --principal "s3.amazonaws.com" `
    --source-arn "arn:aws:s3:::$RawBucket" `
    --source-account $AccountId `
    --region $Region

Write-Step "Adding S3 upload trigger"
$LambdaArn = aws lambda get-function --function-name $LambdaName --query "Configuration.FunctionArn" --output text --region $Region
$NotificationJson = @{
    LambdaFunctionConfigurations = @(
        @{
            LambdaFunctionArn = $LambdaArn
            Events = @("s3:ObjectCreated:*")
            Filter = @{
                Key = @{
                    FilterRules = @(
                        @{ Name = "prefix"; Value = "uploads/" },
                        @{ Name = "suffix"; Value = ".csv" }
                    )
                }
            }
        }
    )
} | ConvertTo-Json -Depth 10 -Compress

$NotificationPath = Join-Path (Get-Location) "s3-notification.json"
$NotificationJson | Out-File -LiteralPath $NotificationPath -Encoding ascii
aws s3api put-bucket-notification-configuration `
    --bucket $RawBucket `
    --notification-configuration "file://$NotificationPath" `
    --region $Region

if ($LASTEXITCODE -ne 0) {
    throw "Failed to configure S3 notifications."
}

Write-Step "Preparing Athena database and tables"
Invoke-AthenaStatement -Query "CREATE DATABASE IF NOT EXISTS $DatabaseName;" -Region $Region -OutputLocation $AthenaOutput

$TransactionsTableQuery = @"
CREATE EXTERNAL TABLE IF NOT EXISTS $DatabaseName.$TransactionsTable (
  transaction_date date,
  description string,
  amount double,
  category string,
  processed_at timestamp
)
PARTITIONED BY (
  year int,
  month string
)
STORED AS PARQUET
LOCATION 's3://$ProcessedBucket/$ProcessedPrefix/transactions/';
"@

$MonthlySummaryTableQuery = @"
CREATE EXTERNAL TABLE IF NOT EXISTS $DatabaseName.$MonthlySummaryTable (
  category string,
  monthly_category_spend double,
  transaction_count bigint,
  average_transaction_amount double
)
PARTITIONED BY (
  year int,
  month string
)
STORED AS PARQUET
LOCATION 's3://$ProcessedBucket/$ProcessedPrefix/monthly_summary/';
"@

$AlertsTableQuery = @"
CREATE EXTERNAL TABLE IF NOT EXISTS $DatabaseName.$AlertsTable (
  month string,
  monthly_total double,
  average_monthly_spend double,
  overspending_threshold double,
  is_overspending boolean,
  alert_message string
)
STORED AS PARQUET
LOCATION 's3://$ProcessedBucket/$ProcessedPrefix/alerts/';
"@

$TransactionsTableQuery | Out-File -LiteralPath "athena-create-table.sql" -Encoding ascii
Invoke-AthenaStatement -Query $TransactionsTableQuery -Region $Region -OutputLocation $AthenaOutput -DatabaseName $DatabaseName
Invoke-AthenaStatement -Query $MonthlySummaryTableQuery -Region $Region -OutputLocation $AthenaOutput -DatabaseName $DatabaseName
Invoke-AthenaStatement -Query $AlertsTableQuery -Region $Region -OutputLocation $AthenaOutput -DatabaseName $DatabaseName

Write-Step "Uploading sample CSV to trigger Lambda and Glue"
aws s3 cp "sample_data/transactions.csv" "s3://$RawBucket/uploads/transactions.csv" --region $Region
if ($LASTEXITCODE -ne 0) {
    throw "Failed to upload sample data."
}

Write-Step "Deployment submitted"
Write-Host "Raw bucket:            s3://$RawBucket"
Write-Host "Processed bucket:      s3://$ProcessedBucket"
Write-Host "Glue job:              $GlueJobName"
Write-Host "Lambda function:       $LambdaName"
Write-Host "Athena database:       $DatabaseName"
Write-Host "Athena table:          $TransactionsTable"
Write-Host "Monthly summary table: $MonthlySummaryTable"
Write-Host "Alerts table:          $AlertsTable"
Write-Host ""
Write-Host "Set these before running Streamlit locally or on AWS:" -ForegroundColor Green
Write-Host "`$env:AWS_REGION=`"$Region`""
Write-Host "`$env:SEA_RAW_BUCKET=`"$RawBucket`""
Write-Host "`$env:SEA_PROCESSED_BUCKET=`"$ProcessedBucket`""
Write-Host "`$env:SEA_ATHENA_DATABASE=`"$DatabaseName`""
Write-Host "`$env:SEA_ATHENA_TABLE=`"$TransactionsTable`""
Write-Host "`$env:SEA_ATHENA_OUTPUT=`"$AthenaOutput`""
Write-Host ""
Write-Host "After Glue finishes, repair Athena partitions:" -ForegroundColor Yellow
Write-Host "MSCK REPAIR TABLE $DatabaseName.$TransactionsTable;"
Write-Host "MSCK REPAIR TABLE $DatabaseName.$MonthlySummaryTable;"

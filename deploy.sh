#!/usr/bin/env bash

set -euo pipefail

REGION="${1:-us-east-1}"
ACCOUNT_ID="${ACCOUNT_ID:-}"
PROJECT_PREFIX="${PROJECT_PREFIX:-smart-expense}"
ROLE_NAME="${ROLE_NAME:-LabRole}"
export AWS_PAGER=""

step() {
  printf '\n==> %s\n' "$1"
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required command: $1" >&2
    exit 1
  }
}

aws_exists() {
  if aws "$@" >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

wait_athena_query() {
  local query_id="$1"
  local state=""

  while true; do
    state="$(aws athena get-query-execution \
      --query-execution-id "$query_id" \
      --query 'QueryExecution.Status.State' \
      --output text \
      --region "$REGION")"

    case "$state" in
      SUCCEEDED|FAILED|CANCELLED)
        echo "$state"
        return 0
        ;;
    esac

    sleep 2
  done
}

wait_lambda_active() {
  local fn_name="$1"
  local state=""
  local status=""

  while true; do
    state="$(aws lambda get-function \
      --function-name "$fn_name" \
      --query 'Configuration.State' \
      --output text \
      --region "$REGION")"
    status="$(aws lambda get-function \
      --function-name "$fn_name" \
      --query 'Configuration.LastUpdateStatus' \
      --output text \
      --region "$REGION")"

    if [[ "$state" == "Active" && "$status" == "Successful" ]]; then
      return 0
    fi

    if [[ "$state" == "Failed" || "$status" == "Failed" ]]; then
      echo "Lambda is not healthy. State=$state LastUpdateStatus=$status" >&2
      exit 1
    fi

    sleep 3
  done
}

run_athena_statement() {
  local query="$1"
  local database_name="${2:-}"
  local query_id
  local state

  if [[ -n "$database_name" ]]; then
    query_id="$(aws athena start-query-execution \
      --query-string "$query" \
      --query-execution-context "Database=$database_name" \
      --result-configuration "OutputLocation=$ATHENA_OUTPUT" \
      --query 'QueryExecutionId' \
      --output text \
      --region "$REGION")"
  else
    query_id="$(aws athena start-query-execution \
      --query-string "$query" \
      --result-configuration "OutputLocation=$ATHENA_OUTPUT" \
      --query 'QueryExecutionId' \
      --output text \
      --region "$REGION")"
  fi

  state="$(wait_athena_query "$query_id")"
  if [[ "$state" != "SUCCEEDED" ]]; then
    echo "Athena query failed with state $state" >&2
    echo "$query" >&2
    exit 1
  fi
}

create_bucket() {
  local bucket_name="$1"

  if [[ "$REGION" == "us-east-1" ]]; then
    aws s3api create-bucket --bucket "$bucket_name" --region "$REGION" >/dev/null 2>&1 || true
  else
    aws s3api create-bucket \
      --bucket "$bucket_name" \
      --region "$REGION" \
      --create-bucket-configuration "LocationConstraint=$REGION" >/dev/null 2>&1 || true
  fi
}

require_cmd aws
require_cmd zip

step "Checking AWS credentials"
if [[ -z "$ACCOUNT_ID" ]]; then
  ACCOUNT_ID="$(aws sts get-caller-identity --query 'Account' --output text)"
fi
echo "Using account: $ACCOUNT_ID"
echo "Using region:  $REGION"

RAW_BUCKET="$PROJECT_PREFIX-raw-$ACCOUNT_ID"
PROCESSED_BUCKET="$PROJECT_PREFIX-processed-$ACCOUNT_ID"
GLUE_JOB_NAME="$PROJECT_PREFIX-etl"
LAMBDA_NAME="$PROJECT_PREFIX-trigger"
DATABASE_NAME="smart_expense_db"
TRANSACTIONS_TABLE="processed_transactions"
MONTHLY_SUMMARY_TABLE="monthly_summary"
ALERTS_TABLE="expense_alerts"
PROCESSED_PREFIX="processed"
ATHENA_OUTPUT="s3://$PROCESSED_BUCKET/athena-results/"
GLUE_SCRIPT_S3="s3://$PROCESSED_BUCKET/scripts/expense_etl.py"

step "Finding IAM role"
ROLE_ARN="$(aws iam get-role --role-name "$ROLE_NAME" --query 'Role.Arn' --output text)"
if [[ -z "$ROLE_ARN" || "$ROLE_ARN" == "None" ]]; then
  echo "Could not find IAM role '$ROLE_NAME'." >&2
  exit 1
fi
echo "Using role: $ROLE_ARN"

step "Creating S3 buckets"
create_bucket "$RAW_BUCKET"
create_bucket "$PROCESSED_BUCKET"

step "Uploading Glue PySpark script"
aws s3 cp "glue_job/expense_etl.py" "$GLUE_SCRIPT_S3" --region "$REGION"

step "Creating or updating Glue job"
if aws_exists glue get-job --job-name "$GLUE_JOB_NAME" --region "$REGION"; then
  cat > glue-update-job.json <<EOF
{
  "Role": "$ROLE_ARN",
  "Command": {
    "Name": "glueetl",
    "ScriptLocation": "$GLUE_SCRIPT_S3",
    "PythonVersion": "3"
  },
  "DefaultArguments": {
    "--job-language": "python",
    "--enable-metrics": "true",
    "--enable-continuous-cloudwatch-log": "true",
    "--RAW_BUCKET": "$RAW_BUCKET",
    "--RAW_KEY": "uploads/transactions.csv",
    "--PROCESSED_BUCKET": "$PROCESSED_BUCKET",
    "--PROCESSED_PREFIX": "$PROCESSED_PREFIX"
  },
  "GlueVersion": "4.0",
  "WorkerType": "G.1X",
  "NumberOfWorkers": 2,
  "Timeout": 10
}
EOF

  aws glue update-job \
    --job-name "$GLUE_JOB_NAME" \
    --job-update file://glue-update-job.json \
    --region "$REGION"
else
  cat > glue-create-job.json <<EOF
{
  "Name": "$GLUE_JOB_NAME",
  "Role": "$ROLE_ARN",
  "Command": {
    "Name": "glueetl",
    "ScriptLocation": "$GLUE_SCRIPT_S3",
    "PythonVersion": "3"
  },
  "DefaultArguments": {
    "--job-language": "python",
    "--enable-metrics": "true",
    "--enable-continuous-cloudwatch-log": "true",
    "--RAW_BUCKET": "$RAW_BUCKET",
    "--RAW_KEY": "uploads/transactions.csv",
    "--PROCESSED_BUCKET": "$PROCESSED_BUCKET",
    "--PROCESSED_PREFIX": "$PROCESSED_PREFIX"
  },
  "GlueVersion": "4.0",
  "WorkerType": "G.1X",
  "NumberOfWorkers": 2,
  "Timeout": 10
}
EOF

  aws glue create-job \
    --cli-input-json file://glue-create-job.json \
    --region "$REGION"
fi

step "Packaging Lambda function"
rm -f lambda-trigger.zip
(cd lambda && zip -r ../lambda-trigger.zip . >/dev/null)

step "Creating or updating Lambda function"
if aws_exists lambda get-function --function-name "$LAMBDA_NAME" --region "$REGION"; then
  aws lambda update-function-code \
    --function-name "$LAMBDA_NAME" \
    --zip-file fileb://lambda-trigger.zip \
    --region "$REGION"

  aws lambda update-function-configuration \
    --function-name "$LAMBDA_NAME" \
    --runtime python3.11 \
    --handler trigger.lambda_handler \
    --timeout 60 \
    --role "$ROLE_ARN" \
    --environment "Variables={GLUE_JOB_NAME=$GLUE_JOB_NAME,PROCESSED_BUCKET=$PROCESSED_BUCKET,PROCESSED_PREFIX=$PROCESSED_PREFIX}" \
    --region "$REGION"
else
  aws lambda create-function \
    --function-name "$LAMBDA_NAME" \
    --runtime python3.11 \
    --role "$ROLE_ARN" \
    --handler trigger.lambda_handler \
    --zip-file fileb://lambda-trigger.zip \
    --timeout 60 \
    --environment "Variables={GLUE_JOB_NAME=$GLUE_JOB_NAME,PROCESSED_BUCKET=$PROCESSED_BUCKET,PROCESSED_PREFIX=$PROCESSED_PREFIX}" \
    --region "$REGION"
fi

step "Waiting for Lambda to become fully ready"
wait_lambda_active "$LAMBDA_NAME"

step "Allowing S3 to invoke Lambda"
aws lambda remove-permission \
  --function-name "$LAMBDA_NAME" \
  --statement-id AllowS3InvokeSmartExpense \
  --region "$REGION" >/dev/null 2>&1 || true

aws lambda add-permission \
  --function-name "$LAMBDA_NAME" \
  --statement-id AllowS3InvokeSmartExpense \
  --action lambda:InvokeFunction \
  --principal s3.amazonaws.com \
  --source-arn "arn:aws:s3:::$RAW_BUCKET" \
  --source-account "$ACCOUNT_ID" \
  --region "$REGION"

step "Adding S3 upload trigger"
LAMBDA_ARN="$(aws lambda get-function --function-name "$LAMBDA_NAME" --query 'Configuration.FunctionArn' --output text --region "$REGION")"
cat > s3-notification.json <<EOF
{
  "LambdaFunctionConfigurations": [
    {
      "LambdaFunctionArn": "$LAMBDA_ARN",
      "Events": ["s3:ObjectCreated:*"],
      "Filter": {
        "Key": {
          "FilterRules": [
            { "Name": "prefix", "Value": "uploads/" },
            { "Name": "suffix", "Value": ".csv" }
          ]
        }
      }
    }
  ]
}
EOF

aws s3api put-bucket-notification-configuration \
  --bucket "$RAW_BUCKET" \
  --notification-configuration file://s3-notification.json \
  --region "$REGION"

step "Preparing Athena database and tables"
run_athena_statement "CREATE DATABASE IF NOT EXISTS $DATABASE_NAME;"

TRANSACTIONS_QUERY="CREATE EXTERNAL TABLE IF NOT EXISTS $DATABASE_NAME.$TRANSACTIONS_TABLE (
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
LOCATION 's3://$PROCESSED_BUCKET/$PROCESSED_PREFIX/transactions/';"

MONTHLY_SUMMARY_QUERY="CREATE EXTERNAL TABLE IF NOT EXISTS $DATABASE_NAME.$MONTHLY_SUMMARY_TABLE (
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
LOCATION 's3://$PROCESSED_BUCKET/$PROCESSED_PREFIX/monthly_summary/';"

ALERTS_QUERY="CREATE EXTERNAL TABLE IF NOT EXISTS $DATABASE_NAME.$ALERTS_TABLE (
  month string,
  monthly_total double,
  average_monthly_spend double,
  overspending_threshold double,
  is_overspending boolean,
  alert_message string
)
STORED AS PARQUET
LOCATION 's3://$PROCESSED_BUCKET/$PROCESSED_PREFIX/alerts/';"

printf '%s\n' "$TRANSACTIONS_QUERY" > athena-create-table.sql
run_athena_statement "$TRANSACTIONS_QUERY" "$DATABASE_NAME"
run_athena_statement "$MONTHLY_SUMMARY_QUERY" "$DATABASE_NAME"
run_athena_statement "$ALERTS_QUERY" "$DATABASE_NAME"

step "Uploading sample CSV to trigger Lambda and Glue"
aws s3 cp sample_data/transactions.csv "s3://$RAW_BUCKET/uploads/transactions.csv" --region "$REGION"

step "Deployment submitted"
echo "Raw bucket:            s3://$RAW_BUCKET"
echo "Processed bucket:      s3://$PROCESSED_BUCKET"
echo "Glue job:              $GLUE_JOB_NAME"
echo "Lambda function:       $LAMBDA_NAME"
echo "Athena database:       $DATABASE_NAME"
echo "Athena table:          $TRANSACTIONS_TABLE"
echo "Monthly summary table: $MONTHLY_SUMMARY_TABLE"
echo "Alerts table:          $ALERTS_TABLE"
echo
echo "Export these before running Streamlit:"
echo "export AWS_REGION=$REGION"
echo "export SEA_RAW_BUCKET=$RAW_BUCKET"
echo "export SEA_PROCESSED_BUCKET=$PROCESSED_BUCKET"
echo "export SEA_ATHENA_DATABASE=$DATABASE_NAME"
echo "export SEA_ATHENA_TABLE=$TRANSACTIONS_TABLE"
echo "export SEA_ATHENA_OUTPUT=$ATHENA_OUTPUT"
echo
echo "After Glue finishes, run:"
echo "./check_deployment.sh $REGION"

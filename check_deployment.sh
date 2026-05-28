#!/usr/bin/env bash

set -euo pipefail
export AWS_PAGER=""

REGION="${1:-us-east-1}"
ACCOUNT_ID="${ACCOUNT_ID:-$(aws sts get-caller-identity --query 'Account' --output text)}"
PROJECT_PREFIX="${PROJECT_PREFIX:-smart-expense}"

RAW_BUCKET="$PROJECT_PREFIX-raw-$ACCOUNT_ID"
PROCESSED_BUCKET="$PROJECT_PREFIX-processed-$ACCOUNT_ID"
GLUE_JOB_NAME="$PROJECT_PREFIX-etl"
DATABASE_NAME="smart_expense_db"
TABLE_NAME="processed_transactions"
MONTHLY_SUMMARY_TABLE="monthly_summary"
ALERTS_TABLE="expense_alerts"
ATHENA_OUTPUT="s3://$PROCESSED_BUCKET/athena-results/"

step() {
  printf '\n==> %s\n' "$1"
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

run_athena_statement() {
  local query="$1"
  local database_name="${2:-$DATABASE_NAME}"
  local query_id
  local state

  query_id="$(aws athena start-query-execution \
    --query-string "$query" \
    --query-execution-context "Database=$database_name" \
    --result-configuration "OutputLocation=$ATHENA_OUTPUT" \
    --query 'QueryExecutionId' \
    --output text \
    --region "$REGION")"

  state="$(wait_athena_query "$query_id")"
  echo "Athena query state: $state"
  if [[ "$state" != "SUCCEEDED" ]]; then
    exit 1
  fi
}

step "Latest Glue run"
LATEST_RUN_ID="$(aws glue get-job-runs \
  --job-name "$GLUE_JOB_NAME" \
  --max-results 1 \
  --query 'JobRuns[0].Id' \
  --output text \
  --region "$REGION")"

if [[ -z "$LATEST_RUN_ID" || "$LATEST_RUN_ID" == "None" ]]; then
  echo "No Glue runs found yet for $GLUE_JOB_NAME." >&2
  exit 1
fi

aws glue get-job-run \
  --job-name "$GLUE_JOB_NAME" \
  --run-id "$LATEST_RUN_ID" \
  --query 'JobRun.{RunId:Id,State:JobRunState,Started:StartedOn,Completed:CompletedOn,Error:ErrorMessage}' \
  --output table \
  --region "$REGION"

STATE="$(aws glue get-job-run \
  --job-name "$GLUE_JOB_NAME" \
  --run-id "$LATEST_RUN_ID" \
  --query 'JobRun.JobRunState' \
  --output text \
  --region "$REGION")"

if [[ "$STATE" != "SUCCEEDED" ]]; then
  echo
  echo "Glue is not finished successfully yet."
  echo "Current state: $STATE"
  exit 0
fi

step "Processed S3 output"
aws s3 ls "s3://$PROCESSED_BUCKET/processed/transactions/" --recursive --region "$REGION"

step "Repairing Athena partitions"
run_athena_statement "MSCK REPAIR TABLE $DATABASE_NAME.$TABLE_NAME;"
run_athena_statement "MSCK REPAIR TABLE $DATABASE_NAME.$MONTHLY_SUMMARY_TABLE;"

step "Test query"
run_athena_statement "SELECT category, round(sum(amount), 2) AS total_spend, count(*) AS transactions FROM $DATABASE_NAME.$TABLE_NAME GROUP BY category ORDER BY total_spend DESC;"

step "Latest alerts"
run_athena_statement "SELECT month, monthly_total, overspending_threshold, is_overspending, alert_message FROM $DATABASE_NAME.$ALERTS_TABLE ORDER BY month DESC;"

# Smart Expense Analyzer

Smart Expense Analyzer is a serverless AWS project for uploading CSV bank transactions, classifying spending, running PySpark ETL in AWS Glue, querying curated data in Athena, and exploring results in a Streamlit dashboard.

## What Is In This Repo

- `dashboard/app.py`: Streamlit dashboard for uploads, KPIs, charts, filtering, and CSV export.
- `glue_job/expense_etl.py`: AWS Glue PySpark job that cleans, categorizes, aggregates, and writes Parquet.
- `lambda/trigger.py`: Lambda function that starts the Glue job for each uploaded CSV.
- `deploy.ps1`: Creates or updates the AWS backend resources.
- `check_deployment.ps1`: Checks the latest Glue run, repairs Athena partitions, and runs smoke queries.
- `Dockerfile`: Container image for hosting the Streamlit dashboard on AWS.

## End-To-End Architecture

1. A CSV is uploaded through the dashboard or directly to the raw S3 bucket.
2. S3 fires an object-created event for `uploads/*.csv`.
3. Lambda starts the Glue ETL job with the new S3 key.
4. Glue reads the CSV, cleans rows, categorizes merchants, builds monthly summaries, and detects overspending.
5. Glue writes Parquet outputs to:
   - `processed/transactions/`
   - `processed/monthly_summary/`
   - `processed/alerts/`
6. Athena queries the curated Parquet data.
7. Streamlit reads either sample data or Athena data and shows the dashboard.

## Features

- CSV validation and in-app preview
- S3 upload from the dashboard
- Lambda-triggered Glue ETL
- Merchant categorization into Food, Transport, Shopping, Bills, Entertainment, Health, and Others
- Athena-ready Parquet outputs
- KPI cards, category pie, trend charts, top expenses, alerts, filters, and CSV download
- Containerized Streamlit deployment path for AWS hosting

## Prerequisites

You need these installed in the shell where you deploy:

- Python 3.11+
- AWS CLI v2
- Docker if you want to build and push the dashboard container
- AWS credentials that can create and update:
  - S3 buckets
  - Lambda functions
  - Glue jobs
  - Athena databases and tables
  - IAM role lookups for the role you pass to `deploy.ps1`

In AWS Learner Lab, the default shared role is usually `LabRole`.

## Local Run

```powershell
python -m venv .venv
.venv\Scripts\Activate.ps1
pip install -r requirements.txt
streamlit run dashboard/app.py
```

Without AWS environment variables, the app falls back to sample data.

## Environment Variables

Copy `.env.example` or set these directly:

```powershell
$env:AWS_REGION="us-east-1"
$env:SEA_RAW_BUCKET="smart-expense-raw-<account-id>"
$env:SEA_PROCESSED_BUCKET="smart-expense-processed-<account-id>"
$env:SEA_ATHENA_DATABASE="smart_expense_db"
$env:SEA_ATHENA_TABLE="processed_transactions"
$env:SEA_ATHENA_OUTPUT="s3://smart-expense-processed-<account-id>/athena-results/"
```

## Deploy The AWS Backend

This script handles the pipeline resources:

- raw S3 bucket
- processed S3 bucket
- Glue ETL job
- Lambda trigger
- S3 notification
- Athena database
- Athena tables for transactions, monthly summary, and alerts
- sample upload to trigger the pipeline

Run:

```powershell
powershell -ExecutionPolicy Bypass -File .\deploy.ps1 -Region us-east-1 -RoleName LabRole
```

Then wait a few minutes and run:

```powershell
powershell -ExecutionPolicy Bypass -File .\check_deployment.ps1 -Region us-east-1
```

If the latest Glue run succeeds, Athena partitions will be repaired and the smoke queries will confirm the outputs are readable.

## Deploy The Dashboard On AWS

The backend pipeline above is serverless. The Streamlit dashboard still needs a runtime. The cleanest AWS option for this repo is:

1. Build the dashboard container.
2. Push it to Amazon ECR.
3. Run it on AWS App Runner.
4. Attach an IAM role to the running service so Streamlit can access S3 and Athena.

### 1. Create An ECR Repository

```powershell
aws ecr create-repository --repository-name smart-expense-dashboard --region us-east-1
```

### 2. Build And Push The Image

Replace `<account-id>` with your AWS account ID.

```powershell
aws ecr get-login-password --region us-east-1 | docker login --username AWS --password-stdin <account-id>.dkr.ecr.us-east-1.amazonaws.com
docker build -t smart-expense-dashboard .
docker tag smart-expense-dashboard:latest <account-id>.dkr.ecr.us-east-1.amazonaws.com/smart-expense-dashboard:latest
docker push <account-id>.dkr.ecr.us-east-1.amazonaws.com/smart-expense-dashboard:latest
```

### 3. Create An App Runner Service

Create the service from the ECR image in the AWS console or CLI. Use:

- Port: `8501`
- Runtime env vars:
  - `AWS_REGION`
  - `SEA_RAW_BUCKET`
  - `SEA_PROCESSED_BUCKET`
  - `SEA_ATHENA_DATABASE`
  - `SEA_ATHENA_TABLE`
  - `SEA_ATHENA_OUTPUT`

Attach an instance role that allows:

- `s3:PutObject` on the raw bucket
- `s3:GetObject` on the processed bucket and Athena output
- `athena:StartQueryExecution`
- `athena:GetQueryExecution`
- `athena:GetQueryResults`
- `glue:GetDatabase`, `glue:GetTable`, and related metadata reads if your Athena setup requires them

A starter policy template is included at [iam/apprunner-instance-policy.json](iam/apprunner-instance-policy.json).

If you prefer a simpler but less managed option, run the same container on ECS Fargate or launch the app directly on EC2.

## CSV Format

```csv
date,description,amount
2026-05-01,Swiggy Order,450
2026-05-02,Uber Ride,220
2026-05-03,Amazon Shopping,1500
```

Dates should use `yyyy-MM-dd`.

## Athena Tables Created By The Deployment Script

`processed_transactions`

- `transaction_date`
- `description`
- `amount`
- `category`
- `processed_at`
- partitions: `year`, `month`

`monthly_summary`

- `category`
- `monthly_category_spend`
- `transaction_count`
- `average_transaction_amount`
- partitions: `year`, `month`

`expense_alerts`

- `month`
- `monthly_total`
- `average_monthly_spend`
- `overspending_threshold`
- `is_overspending`
- `alert_message`

## Important Notes

- `deploy.ps1` assumes the IAM role you pass is usable by Glue and Lambda in your AWS environment.
- The Streamlit app now defaults to sample mode unless AWS variables are explicitly set.
- The dashboard reads Athena transaction data and calculates charts and alerts from that dataset.
- The repo includes `dashboard-requirements.txt` so the hosted UI image does not install PySpark.

## Troubleshooting

If `aws sts get-caller-identity` fails, fix your AWS credentials first.

If Lambda is created but never fires, confirm the raw bucket notification still targets the expected function and the uploaded key matches `uploads/*.csv`.

If Glue succeeds but Athena shows no rows, run:

```sql
MSCK REPAIR TABLE smart_expense_db.processed_transactions;
MSCK REPAIR TABLE smart_expense_db.monthly_summary;
```

If the dashboard can upload to S3 but Athena mode fails, check:

- `SEA_ATHENA_OUTPUT`
- App Runner or EC2 IAM permissions
- Athena workgroup and output bucket access

## Suggested Next Improvements

- Replace the PowerShell deploy script with AWS CDK or Terraform
- Add least-privilege IAM policies instead of broad lab permissions
- Add App Runner or ECS IaC
- Add automated tests for CSV validation, categorization, and ETL schema guarantees

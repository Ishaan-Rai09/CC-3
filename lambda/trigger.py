import os
import urllib.parse

import boto3


glue = boto3.client("glue")

GLUE_JOB_NAME = os.environ["GLUE_JOB_NAME"]
PROCESSED_BUCKET = os.environ["PROCESSED_BUCKET"]
PROCESSED_PREFIX = os.environ.get("PROCESSED_PREFIX", "processed")


def lambda_handler(event, context):
    """Start the Glue PySpark ETL job when a CSV lands in the raw S3 bucket."""
    started_jobs = []

    for record in event.get("Records", []):
        bucket = record["s3"]["bucket"]["name"]
        key = urllib.parse.unquote_plus(record["s3"]["object"]["key"])

        if not key.lower().endswith(".csv"):
            continue

        response = glue.start_job_run(
            JobName=GLUE_JOB_NAME,
            Arguments={
                "--RAW_BUCKET": bucket,
                "--RAW_KEY": key,
                "--PROCESSED_BUCKET": PROCESSED_BUCKET,
                "--PROCESSED_PREFIX": PROCESSED_PREFIX,
            },
        )
        started_jobs.append({"raw_file": f"s3://{bucket}/{key}", "job_run_id": response["JobRunId"]})

    return {
        "statusCode": 200,
        "message": "Glue job trigger completed.",
        "started_jobs": started_jobs,
    }

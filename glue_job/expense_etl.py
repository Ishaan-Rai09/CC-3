import sys
import sys

from awsglue.context import GlueContext
from awsglue.job import Job
from awsglue.utils import getResolvedOptions
from pyspark.context import SparkContext
from pyspark.sql import functions as F
from pyspark.sql.types import DoubleType


args = getResolvedOptions(
    sys.argv,
    [
        "JOB_NAME",
        "RAW_BUCKET",
        "RAW_KEY",
        "PROCESSED_BUCKET",
        "PROCESSED_PREFIX",
    ],
)

sc = SparkContext()
glue_context = GlueContext(sc)
spark = glue_context.spark_session
job = Job(glue_context)
job.init(args["JOB_NAME"], args)


raw_path = f"s3://{args['RAW_BUCKET']}/{args['RAW_KEY']}"
processed_path = f"s3://{args['PROCESSED_BUCKET']}/{args['PROCESSED_PREFIX'].rstrip('/')}/transactions/"
summary_path = f"s3://{args['PROCESSED_BUCKET']}/{args['PROCESSED_PREFIX'].rstrip('/')}/monthly_summary/"
alerts_path = f"s3://{args['PROCESSED_BUCKET']}/{args['PROCESSED_PREFIX'].rstrip('/')}/alerts/"


def categorize_expression(description_column):
    """Map merchant keywords to business-friendly expense categories."""
    text = F.lower(F.coalesce(description_column, F.lit("")))
    return (
        F.when(text.rlike("swiggy|zomato|restaurant|cafe|pizza|burger|grocery"), "Food")
        .when(text.rlike("uber|ola|metro|fuel|petrol|diesel|taxi|rapido"), "Transport")
        .when(text.rlike("amazon|flipkart|myntra|ajio|shopping|store"), "Shopping")
        .when(text.rlike("electricity|wifi|internet|mobile|recharge|rent|water|gas"), "Bills")
        .when(text.rlike("netflix|prime|spotify|movie|cinema|bookmyshow"), "Entertainment")
        .when(text.rlike("pharmacy|doctor|hospital|clinic|medicine|apollo"), "Health")
        .otherwise("Others")
    )


# Read bank transaction CSVs uploaded by users. Glue will infer schema from headers.
raw_df = (
    spark.read.option("header", True)
    .option("multiLine", False)
    .option("escape", '"')
    .csv(raw_path)
)

clean_df = (
    raw_df.select(
        F.to_date(F.col("date"), "yyyy-MM-dd").alias("transaction_date"),
        F.trim(F.col("description")).alias("description"),
        F.regexp_replace(F.col("amount"), "[^0-9.-]", "").cast(DoubleType()).alias("amount"),
    )
    .dropna(subset=["transaction_date", "description", "amount"])
    .filter(F.col("amount") > 0)
    .withColumn("category", categorize_expression(F.col("description")))
    .withColumn("month", F.date_format(F.col("transaction_date"), "yyyy-MM"))
    .withColumn("year", F.year(F.col("transaction_date")))
    .withColumn("processed_at", F.current_timestamp())
)

monthly_summary_df = (
    clean_df.groupBy("year", "month", "category")
    .agg(
        F.round(F.sum("amount"), 2).alias("monthly_category_spend"),
        F.count("*").alias("transaction_count"),
        F.round(F.avg("amount"), 2).alias("average_transaction_amount"),
    )
    .orderBy("month", "category")
)

monthly_total_df = clean_df.groupBy("month").agg(F.sum("amount").alias("monthly_total"))
average_monthly_spend = monthly_total_df.agg(F.avg("monthly_total")).first()[0] or 0

alerts_df = (
    monthly_total_df.withColumn("average_monthly_spend", F.lit(float(average_monthly_spend)))
    .withColumn("overspending_threshold", F.col("average_monthly_spend") * F.lit(1.20))
    .withColumn("is_overspending", F.col("monthly_total") > F.col("overspending_threshold"))
    .withColumn(
        "alert_message",
        F.when(
            F.col("is_overspending"),
            F.concat(
                F.lit("Monthly spend is above the 20% overspending threshold for "),
                F.col("month"),
            ),
        ).otherwise(F.lit("No overspending detected")),
    )
)

# Parquet keeps Athena queries fast and cheap compared with scanning CSV.
clean_df.write.mode("overwrite").partitionBy("year", "month").parquet(processed_path)
monthly_summary_df.write.mode("overwrite").partitionBy("year", "month").parquet(summary_path)
alerts_df.write.mode("overwrite").parquet(alerts_path)

job.commit()

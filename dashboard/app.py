import io
import os
import time
from datetime import datetime

import pandas as pd
import plotly.express as px
import plotly.graph_objects as go
import streamlit as st

try:
    import boto3
except ModuleNotFoundError:
    boto3 = None


st.set_page_config(
    page_title="Smart Expense Analyzer",
    page_icon="💳",
    layout="wide",
    initial_sidebar_state="expanded",
)


# -----------------------------
# Configuration
# -----------------------------
def env_or_default(name: str, default: str) -> str:
    value = os.getenv(name)
    return value.strip() if value and value.strip() else default


AWS_REGION = env_or_default("AWS_REGION", os.getenv("AWS_DEFAULT_REGION", "us-east-1"))
RAW_BUCKET = env_or_default("SEA_RAW_BUCKET", "")
PROCESSED_BUCKET = env_or_default("SEA_PROCESSED_BUCKET", "")
ATHENA_DATABASE = env_or_default("SEA_ATHENA_DATABASE", "smart_expense_db")
ATHENA_TABLE = env_or_default("SEA_ATHENA_TABLE", "processed_transactions")
ATHENA_OUTPUT = env_or_default(
    "SEA_ATHENA_OUTPUT",
    f"s3://{PROCESSED_BUCKET}/athena-results/" if PROCESSED_BUCKET else "",
)

CATEGORY_COLORS = {
    "Food": "#7C3AED",
    "Transport": "#06B6D4",
    "Shopping": "#F97316",
    "Bills": "#2563EB",
    "Entertainment": "#EC4899",
    "Health": "#10B981",
    "Others": "#94A3B8",
}


# -----------------------------
# Styling
# -----------------------------
def inject_css() -> None:
    st.markdown(
        """
        <style>
            @import url('https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700;800&display=swap');

            html, body, [class*="css"] {
                font-family: 'Inter', sans-serif;
            }

            .stApp {
                background:
                    radial-gradient(circle at top left, rgba(124, 58, 237, .32), transparent 32rem),
                    radial-gradient(circle at top right, rgba(6, 182, 212, .26), transparent 30rem),
                    linear-gradient(135deg, #eef2ff 0%, #f8fbff 45%, #fdf2f8 100%);
                color: #111827;
            }

            section[data-testid="stSidebar"] {
                background: linear-gradient(180deg, rgba(30, 41, 59, .96), rgba(88, 28, 135, .95));
                border-right: 1px solid rgba(255, 255, 255, .20);
            }

            section[data-testid="stSidebar"] * {
                color: #F8FAFC !important;
            }

            .main .block-container {
                padding-top: 2rem;
                padding-bottom: 3rem;
                max-width: 1280px;
            }

            .hero {
                padding: 1.4rem 1.5rem;
                border: 1px solid rgba(255,255,255,.72);
                border-radius: 22px;
                background: linear-gradient(135deg, rgba(67, 56, 202, .88), rgba(14, 165, 233, .78));
                box-shadow: 0 24px 70px rgba(79, 70, 229, .23);
                color: white;
                margin-bottom: 1rem;
            }

            .hero h1 {
                margin: 0;
                font-size: clamp(2rem, 4vw, 3.7rem);
                line-height: 1;
                letter-spacing: 0;
                font-weight: 800;
            }

            .hero p {
                margin: .75rem 0 0;
                color: rgba(255,255,255,.88);
                font-size: 1rem;
                max-width: 820px;
            }

            .glass-card {
                padding: 1.1rem 1.2rem;
                border: 1px solid rgba(255,255,255,.72);
                border-radius: 18px;
                background: rgba(255, 255, 255, .62);
                box-shadow: 0 18px 48px rgba(15, 23, 42, .10);
                backdrop-filter: blur(18px);
                min-height: 116px;
            }

            .kpi-label {
                color: #64748B;
                font-weight: 700;
                font-size: .82rem;
                text-transform: uppercase;
                letter-spacing: .06em;
            }

            .kpi-value {
                margin-top: .25rem;
                color: #0F172A;
                font-weight: 800;
                font-size: clamp(1.55rem, 3vw, 2.4rem);
                line-height: 1.08;
            }

            .kpi-caption {
                color: #475569;
                font-size: .88rem;
                margin-top: .45rem;
            }

            .section-title {
                margin: 1.7rem 0 .7rem;
                color: #111827;
                font-size: 1.35rem;
                font-weight: 800;
            }

            div[data-testid="stMetric"] {
                padding: 1rem;
                border-radius: 16px;
                background: rgba(255,255,255,.68);
                border: 1px solid rgba(255,255,255,.72);
                box-shadow: 0 16px 42px rgba(15, 23, 42, .08);
            }

            .stButton > button, .stDownloadButton > button {
                border: 0;
                border-radius: 12px;
                background: linear-gradient(135deg, #4F46E5, #06B6D4);
                color: white;
                font-weight: 800;
                box-shadow: 0 12px 30px rgba(79, 70, 229, .25);
                transition: transform .18s ease, box-shadow .18s ease;
            }

            .stButton > button:hover, .stDownloadButton > button:hover {
                transform: translateY(-1px);
                box-shadow: 0 18px 38px rgba(79, 70, 229, .34);
                color: white;
            }

            div[data-testid="stDataFrame"] {
                border-radius: 16px;
                overflow: hidden;
                box-shadow: 0 16px 42px rgba(15, 23, 42, .08);
            }

            @media (max-width: 768px) {
                .main .block-container {
                    padding-left: 1rem;
                    padding-right: 1rem;
                }
                .hero {
                    border-radius: 16px;
                    padding: 1.1rem;
                }
            }
        </style>
        """,
        unsafe_allow_html=True,
    )


# -----------------------------
# Data helpers
# -----------------------------
def categorize(description: str) -> str:
    text = str(description).lower()
    category_rules = {
        "Food": ["swiggy", "zomato", "restaurant", "cafe", "pizza", "burger", "grocery"],
        "Transport": ["uber", "ola", "metro", "fuel", "petrol", "diesel", "taxi", "rapido"],
        "Shopping": ["amazon", "flipkart", "myntra", "ajio", "shopping", "store"],
        "Bills": ["electricity", "wifi", "internet", "mobile", "recharge", "rent", "water", "gas"],
        "Entertainment": ["netflix", "prime", "spotify", "movie", "cinema", "bookmyshow"],
        "Health": ["pharmacy", "doctor", "hospital", "clinic", "medicine", "apollo"],
    }
    for category, keywords in category_rules.items():
        if any(keyword in text for keyword in keywords):
            return category
    return "Others"


def clean_transactions(df: pd.DataFrame) -> pd.DataFrame:
    required_columns = {"date", "description", "amount"}
    normalized = {column.lower().strip(): column for column in df.columns}

    missing = required_columns.difference(normalized.keys())
    if missing:
        raise ValueError(f"Missing required column(s): {', '.join(sorted(missing))}")

    df = df.rename(columns={normalized["date"]: "date", normalized["description"]: "description", normalized["amount"]: "amount"})
    df = df[["date", "description", "amount"]].copy()
    df["date"] = pd.to_datetime(df["date"], errors="coerce")
    df["amount"] = pd.to_numeric(df["amount"], errors="coerce")
    df["description"] = df["description"].fillna("Unknown Transaction").astype(str).str.strip()
    df = df.dropna(subset=["date", "amount"])
    df = df[df["amount"] > 0]
    df["category"] = df["description"].apply(categorize)
    df["month"] = df["date"].dt.to_period("M").astype(str)
    df["day"] = df["date"].dt.day_name()
    return df.sort_values("date", ascending=False).reset_index(drop=True)


@st.cache_data(ttl=300)
def load_sample_data() -> pd.DataFrame:
    sample_path = os.path.join(os.path.dirname(__file__), "..", "sample_data", "transactions.csv")
    return clean_transactions(pd.read_csv(sample_path))


def upload_to_s3(file_bytes: bytes, file_name: str) -> str:
    if boto3 is None:
        raise RuntimeError("boto3 is not installed. Run `pip install boto3` before using AWS uploads.")

    if not RAW_BUCKET:
        raise RuntimeError("SEA_RAW_BUCKET is not configured.")

    safe_timestamp = datetime.utcnow().strftime("%Y%m%d%H%M%S")
    s3_key = f"uploads/{safe_timestamp}-{file_name}"
    s3_client = boto3.client("s3", region_name=AWS_REGION)
    s3_client.put_object(Bucket=RAW_BUCKET, Key=s3_key, Body=file_bytes, ContentType="text/csv")
    return f"s3://{RAW_BUCKET}/{s3_key}"


def query_athena(sql: str) -> pd.DataFrame:
    if boto3 is None:
        raise RuntimeError("boto3 is not installed. Run `pip install boto3` before using Athena.")

    if not ATHENA_DATABASE or not ATHENA_TABLE:
        raise RuntimeError("SEA_ATHENA_DATABASE and SEA_ATHENA_TABLE must be configured.")

    if not ATHENA_OUTPUT:
        raise RuntimeError("SEA_ATHENA_OUTPUT is not configured.")

    athena = boto3.client("athena", region_name=AWS_REGION)
    response = athena.start_query_execution(
        QueryString=sql,
        QueryExecutionContext={"Database": ATHENA_DATABASE},
        ResultConfiguration={"OutputLocation": ATHENA_OUTPUT},
    )
    query_id = response["QueryExecutionId"]

    with st.spinner("Athena is reading your processed Parquet data..."):
        while True:
            status = athena.get_query_execution(QueryExecutionId=query_id)["QueryExecution"]["Status"]["State"]
            if status in {"SUCCEEDED", "FAILED", "CANCELLED"}:
                break
            time.sleep(1.5)

    if status != "SUCCEEDED":
        raise RuntimeError(f"Athena query did not succeed. Final state: {status}")

    result = athena.get_query_results(QueryExecutionId=query_id)
    rows = result["ResultSet"]["Rows"]
    headers = [cell.get("VarCharValue", "") for cell in rows[0]["Data"]]
    values = [[cell.get("VarCharValue", "") for cell in row["Data"]] for row in rows[1:]]
    return pd.DataFrame(values, columns=headers)


def latest_athena_transactions() -> pd.DataFrame:
    sql = f"""
        SELECT transaction_date AS date, description, amount, category, month
        FROM {ATHENA_TABLE}
        ORDER BY transaction_date DESC
        LIMIT 1000
    """
    df = query_athena(sql)
    if df.empty:
        return load_sample_data()
    df["date"] = pd.to_datetime(df["date"], errors="coerce")
    df["amount"] = pd.to_numeric(df["amount"], errors="coerce")
    return df.dropna(subset=["date", "amount"])


def make_plotly_layout(fig: go.Figure, height: int = 390) -> go.Figure:
    fig.update_layout(
        height=height,
        paper_bgcolor="rgba(0,0,0,0)",
        plot_bgcolor="rgba(255,255,255,0)",
        font=dict(family="Inter", color="#0F172A"),
        margin=dict(l=25, r=25, t=55, b=30),
        legend=dict(orientation="h", yanchor="bottom", y=-0.28, xanchor="center", x=0.5),
    )
    return fig


def render_kpi_cards(df: pd.DataFrame) -> None:
    total_spending = df["amount"].sum()
    highest_category = df.groupby("category")["amount"].sum().idxmax() if not df.empty else "N/A"
    monthly_average = df.groupby("month")["amount"].sum().mean() if not df.empty else 0
    transaction_count = len(df)

    cards = [
        ("Total Spending", f"₹{total_spending:,.0f}", "Across selected transactions"),
        ("Highest Category", highest_category, "Largest spend concentration"),
        ("Monthly Average", f"₹{monthly_average:,.0f}", "Average by active month"),
        ("Transactions", f"{transaction_count:,}", "Clean records analyzed"),
    ]

    cols = st.columns(4)
    for col, (label, value, caption) in zip(cols, cards):
        with col:
            st.markdown(
                f"""
                <div class="glass-card">
                    <div class="kpi-label">{label}</div>
                    <div class="kpi-value">{value}</div>
                    <div class="kpi-caption">{caption}</div>
                </div>
                """,
                unsafe_allow_html=True,
            )


def render_charts(df: pd.DataFrame) -> None:
    left, right = st.columns((1.05, 1))

    category_summary = df.groupby("category", as_index=False)["amount"].sum().sort_values("amount", ascending=False)
    monthly_summary = df.groupby("month", as_index=False)["amount"].sum().sort_values("month")
    top_expenses = df.nlargest(10, "amount").sort_values("amount", ascending=True)

    with left:
        st.markdown('<div class="section-title">Category Distribution</div>', unsafe_allow_html=True)
        fig = px.pie(
            category_summary,
            names="category",
            values="amount",
            hole=0.55,
            color="category",
            color_discrete_map=CATEGORY_COLORS,
        )
        fig.update_traces(textposition="inside", textinfo="percent+label", pull=[0.04] * len(category_summary))
        st.plotly_chart(make_plotly_layout(fig), use_container_width=True)

    with right:
        st.markdown('<div class="section-title">Top Expenses</div>', unsafe_allow_html=True)
        fig = px.bar(
            top_expenses,
            x="amount",
            y="description",
            orientation="h",
            color="category",
            color_discrete_map=CATEGORY_COLORS,
            labels={"amount": "Amount", "description": ""},
        )
        fig.update_traces(marker_line_width=0, opacity=0.92)
        st.plotly_chart(make_plotly_layout(fig), use_container_width=True)

    st.markdown('<div class="section-title">Monthly Spending Trends</div>', unsafe_allow_html=True)
    fig = px.line(
        monthly_summary,
        x="month",
        y="amount",
        markers=True,
        labels={"month": "Month", "amount": "Spending"},
    )
    fig.update_traces(line=dict(color="#4F46E5", width=4), marker=dict(size=11, color="#06B6D4"))
    fig.add_trace(
        go.Bar(
            x=monthly_summary["month"],
            y=monthly_summary["amount"],
            marker_color="rgba(6, 182, 212, .22)",
            name="Monthly spend",
            hoverinfo="skip",
        )
    )
    st.plotly_chart(make_plotly_layout(fig, height=430), use_container_width=True)


def render_alerts(df: pd.DataFrame) -> None:
    st.markdown('<div class="section-title">Alerts & Insights</div>', unsafe_allow_html=True)
    monthly = df.groupby("month", as_index=False)["amount"].sum().sort_values("month")
    category = df.groupby("category", as_index=False)["amount"].sum().sort_values("amount", ascending=False)

    alerts = []
    if len(monthly) >= 2:
        latest = monthly.iloc[-1]
        previous_average = monthly.iloc[:-1]["amount"].mean()
        if latest["amount"] > previous_average * 1.20:
            alerts.append(f"Spending in {latest['month']} is more than 20% above your previous monthly average.")

    if not category.empty:
        top = category.iloc[0]
        share = top["amount"] / df["amount"].sum()
        if share > 0.40:
            alerts.append(f"{top['category']} represents {share:.0%} of total spend. Review recurring transactions here.")

    large_transactions = df[df["amount"] >= df["amount"].quantile(0.90)]
    if not large_transactions.empty:
        alerts.append(f"{len(large_transactions)} transaction(s) are in your top 10% by amount.")

    if not alerts:
        alerts.append("No overspending spikes detected in the current selection.")

    cols = st.columns(min(3, len(alerts)))
    for index, alert in enumerate(alerts):
        with cols[index % len(cols)]:
            st.info(alert)


def render_transaction_table(df: pd.DataFrame) -> pd.DataFrame:
    st.markdown('<div class="section-title">Search & Filter Transactions</div>', unsafe_allow_html=True)
    col1, col2, col3 = st.columns((1.4, 1, 1))
    with col1:
        search = st.text_input("Search description", placeholder="Try Swiggy, Uber, Amazon...")
    with col2:
        categories = st.multiselect("Category", sorted(df["category"].unique()), default=sorted(df["category"].unique()))
    with col3:
        months = st.multiselect("Month", sorted(df["month"].unique()), default=sorted(df["month"].unique()))

    filtered = df.copy()
    if search:
        filtered = filtered[filtered["description"].str.contains(search, case=False, na=False)]
    if categories:
        filtered = filtered[filtered["category"].isin(categories)]
    if months:
        filtered = filtered[filtered["month"].isin(months)]

    st.dataframe(
        filtered[["date", "description", "category", "amount", "month"]].sort_values("date", ascending=False),
        use_container_width=True,
        hide_index=True,
    )
    return filtered


def main() -> None:
    inject_css()

    st.sidebar.markdown("## Smart Expense Analyzer")
    st.sidebar.caption("Serverless fintech analytics with AWS, Glue, PySpark, Athena, and Streamlit.")
    data_source = st.sidebar.radio("Data source", ["Sample data", "Upload CSV", "Athena processed data"], index=0)
    show_diagnostics = st.sidebar.checkbox("Show AWS diagnostics", value=False)
    st.sidebar.divider()
    st.sidebar.markdown("### AWS status")
    st.sidebar.write(f"Raw bucket: `{RAW_BUCKET or 'not set'}`")
    st.sidebar.write(f"Processed bucket: `{PROCESSED_BUCKET or 'not set'}`")
    st.sidebar.write(f"Athena DB: `{ATHENA_DATABASE}`")

    st.markdown(
        """
        <div class="hero">
            <h1>Smart Expense Analyzer</h1>
            <p>Upload bank transactions, trigger cloud ETL, and explore categorized spending patterns through a premium analytics workspace.</p>
        </div>
        """,
        unsafe_allow_html=True,
    )

    df = load_sample_data()

    if data_source == "Upload CSV":
        st.markdown('<div class="section-title">Upload Transactions</div>', unsafe_allow_html=True)
        uploaded = st.file_uploader("Upload CSV with date, description, amount", type=["csv"])
        if uploaded:
            raw_bytes = uploaded.getvalue()
            with st.spinner("Cleaning file and preparing preview..."):
                df = clean_transactions(pd.read_csv(io.BytesIO(raw_bytes)))

            st.success("File validated successfully.")
            if st.button("Upload to S3 and trigger Glue pipeline"):
                try:
                    s3_path = upload_to_s3(raw_bytes, uploaded.name)
                    st.success(f"Uploaded to {s3_path}. Lambda will start the Glue job automatically.")
                except Exception as exc:
                    st.error(f"Upload failed: {exc}")
                    st.caption("For local demos, continue using the validated in-memory data below.")

    elif data_source == "Athena processed data":
        try:
            df = latest_athena_transactions()
            st.success("Loaded processed transactions from Athena.")
        except Exception as exc:
            if show_diagnostics:
                st.info("Athena cloud data is not available in this AWS session, so sample data is loaded for the demo.")
                with st.expander("Technical details"):
                    st.write(str(exc))

    with st.spinner("Building dashboard insights..."):
        time.sleep(0.35)
        render_kpi_cards(df)

    filtered = render_transaction_table(df)
    render_charts(filtered)
    render_alerts(filtered)

    st.markdown('<div class="section-title">Download Reports</div>', unsafe_allow_html=True)
    csv = filtered.to_csv(index=False).encode("utf-8")
    st.download_button(
        "Download processed CSV",
        data=csv,
        file_name="processed_expense_report.csv",
        mime="text/csv",
    )


if __name__ == "__main__":
    main()

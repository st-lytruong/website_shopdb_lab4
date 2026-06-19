import json
import time
import decimal
import socket
import urllib.request
import redis
import boto3
import pymysql
from flask import Flask, render_template, jsonify
from botocore.exceptions import ClientError
import os

# Load .env file when running locally
try:
    from dotenv import load_dotenv
    load_dotenv()
except ImportError:
    pass

app = Flask(__name__)


# ─── JSON serialization ───────────────────────────────────────────────────────

class _Encoder(json.JSONEncoder):
    """Handle types that standard json cannot serialize."""
    def default(self, obj):
        if isinstance(obj, decimal.Decimal):
            return float(obj)
        return super().default(obj)


def _dumps(obj):
    return json.dumps(obj, cls=_Encoder)


def _loads(s):
    return json.loads(s)

# ─── Server identity ─────────────────────────────────────────────────────────

def _imds_get(path, timeout=0.5):
    """Fetch a value from EC2 Instance Metadata Service v2 (IMDSv2)."""
    base = "http://169.254.169.254/latest"
    try:
        # Step 1 — get token
        token_req = urllib.request.Request(
            f"{base}/api/token",
            headers={"X-aws-ec2-metadata-token-ttl-seconds": "10"},
            method="PUT",
        )
        with urllib.request.urlopen(token_req, timeout=timeout) as r:
            token = r.read().decode()

        # Step 2 — use token to fetch metadata
        meta_req = urllib.request.Request(
            f"{base}/meta-data/{path}",
            headers={"X-aws-ec2-metadata-token": token},
        )
        with urllib.request.urlopen(meta_req, timeout=timeout) as r:
            return r.read().decode()
    except Exception:
        return None


def get_server_info():
    """
    Return a dict with server identity info.
    On EC2 → reads from IMDS.
    Local  → falls back to socket hostname / local IP.
    """
    private_ip  = _imds_get("local-ipv4")
    instance_id = _imds_get("instance-id")
    az          = _imds_get("placement/availability-zone")

    # Fallback for local dev
    if private_ip is None:
        try:
            private_ip = socket.gethostbyname(socket.gethostname())
        except Exception:
            private_ip = "127.0.0.1"

    return {
        "private_ip":  private_ip  or "N/A",
        "instance_id": instance_id or "local",
        "az":          az          or "N/A",
        "hostname":    socket.gethostname(),
    }


# Cache server info at startup — it never changes during instance lifetime
_SERVER_INFO = get_server_info()




def get_secret():
    """
    Return DB credentials as a dict.
    LOCAL_DEV=true → read from .env, otherwise → AWS Secrets Manager.
    """
    if os.environ.get("LOCAL_DEV", "").lower() == "true":
        return {
            "host":     os.environ["DB_HOST"],
            "port":     int(os.environ.get("DB_PORT", 3306)),
            "dbname":   os.environ["DB_NAME"],
            "username": os.environ["DB_USER"],
            "password": os.environ["DB_PASSWORD"],
        }

    secret_name = os.environ.get("SECRET_NAME", "rds/mysql/credentials")
    region_name = os.environ.get("AWS_REGION", "us-east-1")
    client = boto3.client("secretsmanager", region_name=region_name)
    try:
        response = client.get_secret_value(SecretId=secret_name)
    except ClientError as e:
        raise RuntimeError(f"Cannot retrieve secret '{secret_name}': {e}")
    return json.loads(response["SecretString"])


# ─── MySQL connection ─────────────────────────────────────────────────────────

def get_connection():
    secret = get_secret()

    # AWS Console "Credentials for Amazon RDS" lưu với các keys:
    #   username, password, engine, host, port, dbInstanceIdentifier
    # "dbInstanceIdentifier" ở đây chính là tên database cần kết nối.
    database = (
        secret.get("dbInstanceIdentifier")
        or secret.get("dbname")
        or secret.get("dbName")
        or secret.get("db_name")
        or secret.get("database")
    )
    if not database:
        raise RuntimeError(
            f"Cannot find database name in secret. "
            f"Keys available: {list(secret.keys())}"
        )

    return pymysql.connect(
        host=secret["host"],
        user=secret["username"],
        password=secret["password"],
        database=database,
        port=int(secret.get("port", 3306)),
        cursorclass=pymysql.cursors.DictCursor,
        connect_timeout=5,
    )


def db_query(sql, params=None):
    """Run a SELECT and return rows as list of dicts."""
    conn = get_connection()
    try:
        with conn.cursor() as cur:
            cur.execute(sql, params or ())
            return cur.fetchall()
    finally:
        conn.close()


# ─── Redis / Valkey connection ────────────────────────────────────────────────

_redis_client = None

def get_redis():
    """Lazy singleton Redis client. Returns None if cache is disabled."""
    global _redis_client
    if os.environ.get("CACHE_ENABLED", "true").lower() != "true":
        return None
    if _redis_client is None:
        _redis_client = redis.Redis(
            host=os.environ.get("REDIS_HOST", "127.0.0.1"),
            port=int(os.environ.get("REDIS_PORT", 6379)),
            db=int(os.environ.get("REDIS_DB", 0)),
            password=os.environ.get("REDIS_PASSWORD") or None,
            ssl=os.environ.get("REDIS_SSL", "false").lower() == "true",
            decode_responses=True,
            socket_connect_timeout=2,
            socket_timeout=2,
        )
    return _redis_client


# ─── Cache-aside helper ───────────────────────────────────────────────────────

CACHE_TTL = int(os.environ.get("CACHE_TTL", 300))   # seconds, default 5 min


def cached_query(cache_key, sql):
    """
    Try to serve from Redis (cache HIT).
    On miss → query RDS, store in Redis, return data.

    Returns:
        data   : list of dicts
        source : "cache" | "rds"
        elapsed: float seconds (time taken for the data fetch only)
    """
    r = get_redis()

    # ── Try cache first ───────────────────────────────────────────────────────
    if r is not None:
        try:
            t0 = time.perf_counter()
            raw = r.get(cache_key)
            elapsed = time.perf_counter() - t0
            if raw is not None:
                return _loads(raw), "cache", round(elapsed, 4)
        except redis.RedisError:
            pass   # cache unavailable → fall through to RDS

    # ── Cache MISS → query RDS ────────────────────────────────────────────────
    t0 = time.perf_counter()
    rows = db_query(sql)
    elapsed = time.perf_counter() - t0

    # Store in cache (best-effort)
    if r is not None:
        try:
            r.setex(cache_key, CACHE_TTL, _dumps(rows))
        except redis.RedisError:
            pass

    return rows, "rds", round(elapsed, 4)


# ─── SQL queries (TOP 50) ─────────────────────────────────────────────────────

SQL_TOP_CUSTOMERS_ORDERS = """
    SELECT
        c.customer_id,
        c.first_name,
        c.last_name,
        c.email,
        COUNT(o.order_id) AS total_orders
    FROM customers c
    JOIN orders o ON c.customer_id = o.customer_id
    GROUP BY c.customer_id, c.first_name, c.last_name, c.email
    ORDER BY total_orders DESC
    LIMIT 50;
"""

SQL_TOP_CUSTOMERS_SPENDING = """
    SELECT
        c.customer_id,
        c.first_name,
        c.last_name,
        c.email,
        SUM(o.total_amount) AS total_spent
    FROM customers c
    JOIN orders o ON c.customer_id = o.customer_id
    GROUP BY c.customer_id, c.first_name, c.last_name, c.email
    ORDER BY total_spent DESC
    LIMIT 50;
"""

SQL_TOP_PRODUCTS_ORDERED = """
    SELECT
        p.product_id,
        p.name,
        SUM(o.quantity) AS total_quantity
    FROM products p
    JOIN orders o ON p.product_id = o.product_id
    GROUP BY p.product_id, p.name
    ORDER BY total_quantity DESC
    LIMIT 50;
"""

SQL_TOP_PRODUCTS_REVENUE = """
    SELECT
        p.product_id,
        p.name,
        SUM(o.total_amount) AS total_revenue
    FROM products p
    JOIN orders o ON p.product_id = o.product_id
    GROUP BY p.product_id, p.name
    ORDER BY total_revenue DESC
    LIMIT 50;
"""

# ─── Route ────────────────────────────────────────────────────────────────────

@app.route("/")
def index():
    page_start = time.perf_counter()
    error = None

    queries = [
        ("top_customers_orders",   "analytics:top_customers_orders",   SQL_TOP_CUSTOMERS_ORDERS),
        ("top_customers_spending", "analytics:top_customers_spending",  SQL_TOP_CUSTOMERS_SPENDING),
        ("top_products_ordered",   "analytics:top_products_ordered",    SQL_TOP_PRODUCTS_ORDERED),
        ("top_products_revenue",   "analytics:top_products_revenue",    SQL_TOP_PRODUCTS_REVENUE),
    ]

    results = {}
    meta    = {}   # {key: {"source": "cache"|"rds", "elapsed": float}}

    for key, cache_key, sql in queries:
        try:
            rows, source, elapsed = cached_query(cache_key, sql)
        except Exception as e:
            rows, source, elapsed = [], "error", 0.0
            error = str(e)
        results[key] = list(enumerate(rows, start=1))
        meta[key]    = {"source": source, "elapsed": elapsed}

    page_elapsed = round(time.perf_counter() - page_start, 4)

    return render_template(
        "index.html",
        top_customers_orders=results["top_customers_orders"],
        top_customers_spending=results["top_customers_spending"],
        top_products_ordered=results["top_products_ordered"],
        top_products_revenue=results["top_products_revenue"],
        meta=meta,
        page_elapsed=page_elapsed,
        cache_ttl=CACHE_TTL,
        server=_SERVER_INFO,
        error=error,
    )


@app.route("/cache/flush", methods=["POST"])
def flush_cache():
    """Manually invalidate all analytics cache keys (for demo/testing)."""
    r = get_redis()
    if r is None:
        return jsonify({"status": "cache disabled"}), 200
    keys = [
        "analytics:top_customers_orders",
        "analytics:top_customers_spending",
        "analytics:top_products_ordered",
        "analytics:top_products_revenue",
    ]
    deleted = sum(1 for k in keys if r.delete(k))
    return jsonify({"status": "flushed", "keys_deleted": deleted}), 200


@app.route("/health")
def health():
    return jsonify({"status": "ok", "server": _SERVER_INFO}), 200


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000, debug=False)

import os
import socket
from flask import Flask, jsonify, request
import psycopg2
from psycopg2.extras import RealDictCursor

app = Flask(__name__)

API_KEY = os.environ.get("API_KEY")

# psycopg2 driver is using tcp connection to the postgresql container
def get_conn():
    conn_params = dict(
        host=os.environ["DB_HOST"], # 'postgres-service'
        # host = 'postgres-service',
        database=os.environ["DB_NAME"],
        user=os.environ["DB_USER"],
        password=os.environ["DB_PASSWORD"],
        port=os.environ.get("DB_PORT", 5432),
    )
    sslmode = os.environ.get("DB_SSLMODE")
    if sslmode:
        conn_params["sslmode"] = sslmode
    return psycopg2.connect(**conn_params)

@app.before_request
def check_api_key():
    if not API_KEY:
        return None # allow all requests - skips auth entirely
    if request.path in ("/health", "/ready"):
        return None
    key = request.headers.get("X-API-Key")
    if key != API_KEY:
        return jsonify({"error": "Unauthorized"}), 401

@app.route("/")
def index():
    return {"message":"ACA demo API running"}

@app.route("/health")
def health():
    return {"status":"ok", "hostname": socket.gethostname()}

@app.route("/ready")
def ready():
    conn = get_conn()
    cur = conn.cursor()
    cur.execute("SELECT 1")
    cur.fetchone()
    cur.close()
    conn.close()
    return {"status":"ready"}

@app.route("/init")
def init():
    conn = get_conn()
    cur = conn.cursor()

    cur.execute("""
    CREATE TABLE IF NOT EXISTS products(
        id SERIAL PRIMARY KEY,
        name VARCHAR(100),
        price NUMERIC
    )
    """)

    cur.execute("INSERT INTO products(name,price) VALUES('Keyboard',100) ON CONFLICT DO NOTHING")

    conn.commit()
    cur.close()
    conn.close()

    return {"status":"initialized"}

@app.route("/products")
def products():
    conn = get_conn()
    cur = conn.cursor(cursor_factory=RealDictCursor)
    cur.execute("SELECT * FROM products")
    rows = cur.fetchall()
    cur.close()
    conn.close()
    return jsonify(rows)

if __name__ == "__main__":
    app.run(host="0.0.0.0",port=5000)

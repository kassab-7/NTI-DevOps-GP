import logging
import os

from dotenv import load_dotenv
from flask import Flask

load_dotenv()  # reads a local .env file if one exists; real env vars take precedence

from db import get_pool  # noqa: E402  (import after env is loaded)

logging.basicConfig(level=logging.INFO)
log = logging.getLogger(__name__)

app = Flask(__name__)


@app.get("/")
def index():
    return "Welcome to the Python App! (v2)"


@app.get("/healthz")
def healthz():
    return "OK", 200


@app.get("/db-check")
def db_check():
    try:
        with get_pool().connection(timeout=5) as conn:
            now = conn.execute("SELECT NOW()").fetchone()[0]
        return f"DB connection successful: {now}", 200
    except Exception as error:  # report any DB failure as 500, like the Node.js version
        log.error("DB connection failed: %s", error)
        return "Database connection failed", 500


if __name__ == "__main__":
    # Development server only. In production run: gunicorn --bind 0.0.0.0:3000 app:app
    port = int(os.environ.get("PORT", 3000))
    log.info("App is running on port %s", port)
    app.run(host="0.0.0.0", port=port)

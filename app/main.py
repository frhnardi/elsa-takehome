"""quote-api: a small HTTP service used to exercise the platform.

Endpoints
  GET /healthz    liveness: the process is up and serving HTTP
  GET /readyz     readiness: the worker has booted and can take traffic
  GET /metrics    Prometheus exposition format
  GET /api/quote  a random quote, after ~100 ms of real CPU work
"""

import hashlib
import os
import random
import socket
import time

from flask import Flask, Response, g, jsonify, request
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

CPU_WORK_MS = float(os.environ.get("CPU_WORK_MS", "100"))
VERSION = os.environ.get("APP_VERSION", "dev")
POD = socket.gethostname()

QUOTES = [
    ("The best way to get started is to quit talking and begin doing.", "Walt Disney"),
    ("It always seems impossible until it's done.", "Nelson Mandela"),
    ("Simplicity is prerequisite for reliability.", "Edsger W. Dijkstra"),
    ("Hope is not a strategy.", "Traditional SRE saying"),
    ("Well begun is half done.", "Aristotle"),
    ("Quality is not an act, it is a habit.", "Will Durant"),
    ("Done is better than perfect.", "Sheryl Sandberg"),
    ("What gets measured gets managed.", "Peter Drucker"),
]

REQUESTS = Counter(
    "quote_api_requests_total",
    "HTTP requests handled, by route and status code.",
    ["method", "route", "status"],
)
LATENCY = Histogram(
    "quote_api_request_duration_seconds",
    "HTTP request latency, by route.",
    ["route"],
    # Tuned around the ~100 ms CPU floor of /api/quote.
    buckets=(0.05, 0.1, 0.15, 0.2, 0.3, 0.5, 0.75, 1, 2, 5),
)

app = Flask(__name__)
app.json.sort_keys = False


def burn_cpu(ms: float) -> int:
    """Spend `ms` of this thread's CPU time (not wall time) hashing.

    thread_time() only advances while this thread is on a CPU, so under
    contention or CPU throttling the request takes longer in wall time but
    always costs the same CPU. That is what makes CPU-based HPA meaningful.
    """
    deadline = time.thread_time() + ms / 1000
    digest, rounds = b"quote", 0
    while time.thread_time() < deadline:
        digest = hashlib.sha256(digest).digest()
        rounds += 1
    return rounds


@app.before_request
def _start_timer():
    g.start = time.perf_counter()


@app.after_request
def _record(response):
    # url_rule is the route template, so unknown paths collapse into one
    # label value instead of creating a new time series per URL.
    route = request.url_rule.rule if request.url_rule else "unmatched"
    if route != "/metrics":
        REQUESTS.labels(request.method, route, str(response.status_code)).inc()
        LATENCY.labels(route).observe(time.perf_counter() - g.start)
    return response


@app.get("/healthz")
def healthz():
    return jsonify(status="ok")


@app.get("/readyz")
def readyz():
    # No external dependencies, so "ready" means the gunicorn worker has
    # imported the app and answers HTTP. Draining on shutdown is handled by
    # Kubernetes (preStop sleep) plus gunicorn's graceful SIGTERM handling,
    # not by flipping a flag here.
    return jsonify(status="ready")


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), mimetype=CONTENT_TYPE_LATEST)


@app.get("/api/quote")
def quote():
    burn_cpu(CPU_WORK_MS)
    text, author = random.choice(QUOTES)
    return jsonify(quote=text, author=author, pod=POD, version=VERSION)


# DELIBERATELY INSECURE - demo branch only, never merged.
# Proves the Semgrep gate fails the pipeline (see MIGRATION-NOTES.md).
@app.get("/debug/calc")
def calc():
    return jsonify(result=eval(request.args.get("expr", "0")))

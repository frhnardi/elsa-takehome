# One process per pod: /api/quote is CPU-bound and the GIL serialises CPU
# work inside a process, so extra workers would only fight over the pod's CPU
# limit. Scale-out is the HPA's job.
import os
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

bind = f"0.0.0.0:{os.environ.get('PORT', '8000')}"
workers = int(os.environ.get("WEB_CONCURRENCY", "1"))
threads = int(os.environ.get("GUNICORN_THREADS", "4"))
worker_class = "gthread"

# Read-only root filesystem: keep gunicorn's heartbeat file in memory.
worker_tmp_dir = "/dev/shm"

# gunicorn >= 25.1 opens a control socket for `gunicornc` under $HOME, which
# fails on a read-only rootfs. The kubelet owns the process lifecycle here, so
# turn the management interface off instead of giving it a writable path.
control_socket_disable = True

# Kubernetes sends SIGTERM after the preStop hook; finish in-flight requests.
graceful_timeout = 20
timeout = 30

accesslog = None  # request metrics go to /metrics; keep logs for errors
errorlog = "-"
loglevel = os.environ.get("LOG_LEVEL", "info")


# --- Kubernetes probes, off the request queue --------------------------------
# The 4 request threads share one queue. Under overload, probes on that port
# wait behind hundreds of 100 ms CPU requests, time out, and the kubelet kills
# pods that are only busy: capacity drops and the rest collapse (seen in the
# capacity test, see LOADTEST.md). So the kubelet probes a separate tiny
# server in its own thread. It answers within milliseconds while the worker
# is alive (the GIL is handed over every 5 ms), and stops answering only if
# the process hangs or dies. /healthz and /readyz on the main port remain for
# humans and other clients.
HEALTH_PORT = int(os.environ.get("HEALTH_PORT", "8081"))


class _Probe(BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802 (http.server API)
        if self.path in ("/healthz", "/readyz"):
            body = b"ok\n"
            self.send_response(200)
        else:
            body = b"not found\n"
            self.send_response(404)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):  # probes every few seconds: keep logs quiet
        pass


def post_worker_init(worker):
    server = ThreadingHTTPServer(("0.0.0.0", HEALTH_PORT), _Probe)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, name="probe-server", daemon=True).start()
    worker.log.info("probe server listening on :%d", HEALTH_PORT)

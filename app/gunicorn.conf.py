# One process per pod: /api/quote is CPU-bound and the GIL serialises CPU
# work inside a process, so extra workers would only fight over the pod's CPU
# limit. Scale-out is the HPA's job. Threads keep /healthz and /readyz
# answering while a quote request is burning CPU.
import os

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

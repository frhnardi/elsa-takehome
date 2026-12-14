import time

import pytest

import main


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setattr(main, "CPU_WORK_MS", 20.0)
    return main.app.test_client()


def test_healthz(client):
    r = client.get("/healthz")
    assert r.status_code == 200
    assert r.get_json() == {"status": "ok"}


def test_readyz(client):
    assert client.get("/readyz").status_code == 200


def test_quote_shape(client):
    body = client.get("/api/quote").get_json()
    assert set(body) == {"quote", "author", "pod", "version"}
    assert (body["quote"], body["author"]) in main.QUOTES


def test_burn_cpu_spends_cpu_time():
    start = time.thread_time()
    main.burn_cpu(50)
    assert time.thread_time() - start >= 0.05


def test_metrics_count_requests_by_route(client):
    client.get("/api/quote")
    client.get("/does-not-exist")
    text = client.get("/metrics").get_data(as_text=True)
    assert 'quote_api_requests_total{method="GET",route="/api/quote",status="200"}' in text
    assert 'route="unmatched",status="404"' in text
    assert "quote_api_request_duration_seconds_bucket" in text
    # /metrics scrapes must not count themselves
    assert 'route="/metrics"' not in text

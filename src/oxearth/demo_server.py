from __future__ import annotations

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import threading
from typing import Tuple


_V1_HTML = """<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <title>Meridian Billing Console (v1)</title>
  <style>
    body { font-family: -apple-system, BlinkMacSystemFont, Segoe UI, sans-serif; background: #101820; color: #eef2f5; margin: 0; padding: 40px; }
    .card { max-width: 680px; margin: 0 auto; background: #16212c; border: 1px solid #243444; border-radius: 14px; padding: 28px; box-shadow: 0 20px 50px rgba(0,0,0,0.45); }
    .badge { display: inline-block; background: #26a69a; color: #081217; font-weight: 700; padding: 4px 10px; border-radius: 999px; font-size: 12px; }
    .row { display: flex; gap: 12px; margin-top: 20px; align-items: end; flex-wrap: wrap; }
    label { display: block; font-size: 13px; color: #9eb0c2; margin-bottom: 6px; }
    input { padding: 10px 14px; border-radius: 8px; border: 1px solid #304558; background: #0c1218; color: #eef2f5; font-size: 15px; width: 290px; }
    button { padding: 11px 18px; border-radius: 8px; border: none; background: #26a69a; color: #061414; font-weight: 700; font-size: 15px; cursor: pointer; }
    .status-banner { margin-top: 22px; padding: 14px; border-radius: 8px; background: #0c1218; border: 1px solid #243444; color: #9eb0c2; min-height: 22px; }
  </style>
</head>
<body>
  <div class="card">
    <span class="badge">UI VERSION 1</span>
    <h1>Monthly Invoices</h1>
    <div class="row">
      <div>
        <label for="client-filter">Client Filter</label>
        <input id="client-filter" type="text" placeholder="Filter by client..." />
      </div>
      <div>
        <label for="vault-pass">Vault Password (Auto-Masked)</label>
        <input id="vault-pass" type="password" value="super-secret-value" />
      </div>
      <button id="export-btn" data-testid="export-report-v1" onclick="doExport()">Export Report</button>
    </div>
    <div id="status" role="status" class="status-banner">Ready.</div>
  </div>
  <script>
    function doExport() {
      const val = document.getElementById('client-filter').value || 'All Clients';
      document.getElementById('status').innerText = 'Exported CSV report for ' + val + ' (v1)';
    }
  </script>
</body>
</html>
"""

# Redesigned v2 UI: IDs, testids, labels, placeholders, layout, and button text all mutated!
_V2_HTML = """<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <title>Meridian Billing Workspace (v2 Redesigned)</title>
  <style>
    body { font-family: -apple-system, BlinkMacSystemFont, Segoe UI, sans-serif; background: #141920; color: #eef2f5; margin: 0; padding: 40px; }
    .shell { max-width: 720px; margin: 0 auto; background: #1d242e; border-radius: 16px; padding: 32px; border: 1px solid #e8a838; }
    .badge { display: inline-block; background: #e8a838; color: #161103; font-weight: 700; padding: 4px 10px; border-radius: 999px; font-size: 12px; }
    .toolbar { display: flex; justify-content: space-between; align-items: center; margin-top: 24px; padding-top: 16px; border-top: 1px solid #2e3948; }
    label { display: block; font-size: 13px; color: #c4d0dc; margin-bottom: 6px; }
    input { padding: 10px 14px; border-radius: 8px; border: 1px solid #3c4a5c; background: #0c1016; color: #eef2f5; font-size: 15px; width: 320px; }
    button { padding: 11px 20px; border-radius: 8px; border: none; background: #38bdf8; color: #05131f; font-weight: 700; font-size: 15px; cursor: pointer; }
    .status-banner { margin-top: 22px; padding: 14px; border-radius: 8px; background: #0c1016; color: #a7b6c6; min-height: 22px; }
  </style>
</head>
<body>
  <div class="shell">
    <span class="badge">UI VERSION 2 — REDESIGNED &amp; MOVED</span>
    <h1>Billing Workspace</h1>
    <div style="margin-top: 18px;">
      <label for="company-lookup">Search Company</label>
      <input id="company-lookup" type="text" placeholder="Type company name..." />
    </div>
    <div class="toolbar">
      <span style="color:#9eb0c2;font-size:13px;">Actions relocated to bottom bar</span>
      <button id="csv-trigger" data-testid="download-csv-v2" onclick="doDownload()">Download CSV</button>
    </div>
    <div id="status" role="status" class="status-banner">Waiting for selection.</div>
  </div>
  <script>
    function doDownload() {
      const val = document.getElementById('company-lookup').value || 'All Companies';
      document.getElementById('status').innerText = 'Downloaded CSV for ' + val + ' (v2)';
    }
  </script>
</body>
</html>
"""


class _DemoHandler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        html = _V2_HTML if self.path.startswith("/v2") else _V1_HTML
        body = html.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: object) -> None:
        return


class DemoServer:
    """Local HTTP server hosting v1 (with masked password field) & mutated v2 dashboards for self-heal demos."""

    def __init__(self, host: str = "127.0.0.1", port: int = 0):
        self._server = ThreadingHTTPServer((host, port), _DemoHandler)
        self.host, self.port = self._server.server_address
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)

    @property
    def v1_url(self) -> str:
        return f"http://{self.host}:{self.port}/v1"

    @property
    def v2_url(self) -> str:
        return f"http://{self.host}:{self.port}/v2"

    def start(self) -> Tuple[str, str]:
        self._thread.start()
        return self.v1_url, self.v2_url

    def stop(self) -> None:
        self._server.shutdown()
        self._server.server_close()

    def __enter__(self) -> "DemoServer":
        self.start()
        return self

    def __exit__(self, *args: object) -> None:
        self.stop()

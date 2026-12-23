"""A throttled HTTP server with byte ranges and ETags, for trying the app's windows by hand.
Usage: slow-server.py <folder> <port> <bytes per second per connection>"""
import http.server, os, re, sys, time

ROOT, PORT, RATE = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *args): pass
    def do_GET(self):
        # A path inside ROOT only (no ".."); a folder serves its index.html.
        rel = os.path.normpath(self.path.split("?")[0].lstrip("/")) if self.path.split("?")[0] != "/" else ""
        path = os.path.join(ROOT, rel) if rel and not rel.startswith("..") and not os.path.isabs(rel) else ROOT
        if os.path.isdir(path): path = os.path.join(path, "index.html")
        if not os.path.realpath(path).startswith(os.path.realpath(ROOT) + os.sep) or not os.path.isfile(path):
            self.send_response(404); self.send_header("Content-Length", "0"); self.end_headers(); return
        size = os.path.getsize(path); start, end, status = 0, size - 1, 200
        m = re.match(r"bytes=(\d+)-(\d*)", self.headers.get("Range", ""))
        if m:
            start = int(m.group(1)); end = min(int(m.group(2)) if m.group(2) else size - 1, size - 1); status = 206
        m = re.match(r"bytes=-(\d+)$", self.headers.get("Range", ""))
        if m:  # the last N bytes
            start, end, status = max(0, size - int(m.group(1))), size - 1, 206
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8" if path.endswith(".html") else "application/octet-stream")
        self.send_header("Accept-Ranges", "bytes"); self.send_header("ETag", '"preview-1"')
        self.send_header("Content-Length", str(end - start + 1))
        if status == 206: self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.send_header("Connection", "close"); self.end_headers()
        with open(path, "rb") as f:
            f.seek(start); left = end - start + 1
            try:
                while left > 0:
                    chunk = f.read(min(left, max(1, RATE // 10))); self.wfile.write(chunk); left -= len(chunk); time.sleep(0.1)
            except (BrokenPipeError, ConnectionResetError):
                pass

http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()

"""Runs iroh-relay for Bridge: keeps count, and stops it before it costs money.

The relay only passes on encrypted data it can't read. This script
 - starts it, and starts it again if it dies;
 - adds up what it sent this month, and stops it at LIMIT_GB. Bridge then uses
   iroh's public relays, and comes back here when the next month begins;
 - counts the phones and computers that connected each day. It stores a scrambled
   form of each device's public key, never an address or a name.

See the numbers:  fly ssh console -a <app> -C "python3 /gate.py stats"
"""
import hashlib, http.server, json, os, re, secrets, signal, socket, subprocess, sys, threading, time, urllib.request

DATA = os.environ.get("DATA", "/data/usage.json")
LIMIT = float(os.environ.get("LIMIT_GB", "50")) * 1e9
OVERHEAD = 1.1          # TLS and TCP headers: billed, but not counted by the relay
RELAY = os.environ.get("RELAY", "/iroh-relay --config-path /relay.toml").split()
METRICS = "http://127.0.0.1:9090/metrics"
KEEP_DAYS = 90

lock = threading.Lock()


def load():
    try:
        with open(DATA) as f:
            return json.load(f)
    except FileNotFoundError:
        return {"salt": secrets.token_hex(16), "months": {}, "days": {}}


def save(state):
    with open(DATA + ".new", "w") as f:
        json.dump(state, f)
    os.replace(DATA + ".new", DATA)


def month():
    return time.strftime("%Y-%m", time.gmtime())


def seen(state, endpoint_id):
    """Notes a device. Bridge's computers use keys that start with a zero byte (see ../tunnel)."""
    kind = "computers" if endpoint_id.startswith("00") else "phones"
    name = hashlib.sha256((state["salt"] + endpoint_id).encode()).hexdigest()[:16]
    day = state["days"].setdefault(time.strftime("%Y-%m-%d", time.gmtime()), {"phones": [], "computers": 0})
    if kind == "computers":      # a new key every time, so this is connections, not machines
        day["computers"] += 1
    elif name not in day["phones"]:
        day["phones"].append(name)
    for old in sorted(state["days"])[:-KEEP_DAYS]:
        del state["days"][old]


def sent_so_far():
    """Bytes the running relay has sent since it started, or None if it doesn't answer."""
    try:
        text = urllib.request.urlopen(METRICS, timeout=5).read().decode()
    except OSError:
        return None
    m = re.search(r"^relayserver_bytes_sent(?:_total)?(?:\{[^}]*\})? ([0-9.e+]+)$", text, re.M)
    if not m:
        raise SystemExit("The relay's traffic counter is missing, so the limit can't work.")
    return float(m.group(1))


class Closed(http.server.BaseHTTPRequestHandler):
    """Answers in the relay's place when the month is used up, so nobody waits for it."""
    def do_GET(self):
        self.send_error(503, "Used up for this month")

    def log_message(self, *_):
        pass


class ClosedSign(http.server.ThreadingHTTPServer):
    address_family = socket.AF_INET6


def stats():
    state = load()
    for m, b in sorted(state["months"].items()):
        phones = {p for d, v in state["days"].items() if d.startswith(m) for p in v["phones"]}
        print(f"{m}: {len(phones)} phones, {b / 1e9:.2f} GB of {LIMIT / 1e9:.0f} GB")
    for d, v in sorted(state["days"].items())[-14:]:
        print(f"  {d}: {len(v['phones'])} phones, {v['computers']} computer connections")


def main():
    state = load()
    save(state)

    class Access(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            endpoint_id = self.headers.get("X-Iroh-NodeId") or self.headers.get("X-Iroh-Endpoint-Id") or ""
            if endpoint_id:
                with lock:
                    seen(state, endpoint_id.lower())
            self.send_response(200)
            self.send_header("Content-Length", "4")
            self.end_headers()
            self.wfile.write(b"true")

        def log_message(self, *_):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 8081), Access)
    threading.Thread(target=server.serve_forever, daemon=True).start()

    relay, counted, over, sign = None, 0.0, False, None

    def stop(*_):
        if relay and relay.poll() is None:
            relay.terminate()
        with lock:
            save(state)
        sys.exit(0)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    last_report = 0.0
    while True:
        running = relay is not None and relay.poll() is None
        now = sent_so_far() if running else None
        with lock:
            used = state["months"].get(month(), 0.0)
            if now is not None:
                used += max(0.0, now - counted) * OVERHEAD
                counted = now
            state["months"][month()] = used
            save(state)
        if used >= LIMIT:
            if running:
                print(f"{used / 1e9:.1f} GB this month: limit reached, relay off until next month", flush=True)
                relay.terminate()
                relay.wait()
            over = True
            if sign is None:
                sign = ClosedSign(("::", int(os.environ.get("PORT", "3340"))), Closed)
                threading.Thread(target=sign.serve_forever, daemon=True).start()
        elif not running:
            if sign:
                sign.shutdown()
                sign.server_close()
                sign = None
            print("starting the relay" + (" again" if relay and not over else ""), flush=True)
            relay, counted, over = subprocess.Popen(RELAY), 0.0, False
        if time.time() - last_report > 3600:
            last_report = time.time()
            today = state["days"].get(time.strftime("%Y-%m-%d", time.gmtime()), {"phones": []})
            print(f"today {len(today['phones'])} phones; this month {used / 1e9:.2f} GB", flush=True)
        time.sleep(float(os.environ.get("EVERY", "20")))


if __name__ == "__main__":
    stats() if sys.argv[1:] == ["stats"] else main()

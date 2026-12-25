"""Receives what people send with "Report a problem" in Bridge, and counts installs.

A report is what they typed, how to reach them if they said so, the versions,
and (if they left that on) the end of Bridge's log. It's kept as a text file for
KEEP_DAYS and nowhere else. No address of the sender is stored.

Read them:  ./read.sh  (wakes this up and copies new reports into inbox/)

An install is counted once, when Bridge first runs (or first runs a version that
does this): which app, its version and the system's. Only totals per day are kept.
See them:   ./installs.sh

Moving somewhere else: put the new address in address.txt on the main branch.
Every Bridge looks there first; it keeps a report it can't send and tries later.
"""
import collections, http.server, json, os, re, secrets, socket, sys, threading, time

FOLDER = os.environ.get("FOLDER", "/data")
PORT = int(os.environ.get("PORT", "8080"))
KEEP_DAYS = 90
BIGGEST = 128 * 1024            # bytes, of one report
PER_SENDER, PER_DAY = 5, 200    # reports: from one address in an hour, and from everyone in a day

INSTALLS_PER_SENDER, INSTALLS_PER_DAY = 20, 3000     # in a day; people behind one router share an address
APPS = ("phone", "mac", "windows", "linux")

lock = threading.Lock()
recent = collections.deque()    # (when, sender), in memory only
recent_installs = collections.deque()


def clean(text, most):
    """Plain text: control characters could play tricks on the terminal it's read in. And no
    pairing secrets; the apps take those out already, this is for the one that forgets."""
    text = "".join(c for c in str(text or "") if c in "\n\t" or c.isprintable())
    text = re.sub(r"endpoint[a-z0-9]{20,}", "endpoint…", text)
    return re.sub(r"\b[0-9a-fA-F]{32,}\b", "…", text)[-most:].strip()


def names():
    return sorted(n for n in os.listdir(FOLDER) if re.fullmatch(r"[0-9-]+-[0-9a-f]{6}\.txt", n))


def allowed(sender, recent, per_sender, within, per_day):
    now = time.time()
    with lock:
        while recent and recent[0][0] < now - 86400:
            recent.popleft()
        if len(recent) >= per_day or sum(1 for t, s in recent if s == sender and t > now - within) >= per_sender:
            return False
        recent.append((now, sender))
        return True


def installs():
    try:
        with open(os.path.join(FOLDER, "installs.json")) as f:
            return json.load(f)
    except FileNotFoundError:
        return {}


def install_of(report):
    """"phone|0.4.1|Android 15", or None if it isn't from Bridge."""
    app, bridge, system = (str(report.get(k) or "") for k in ("app", "bridge", "system"))
    if app not in APPS or not re.fullmatch(r"[0-9]{1,3}(\.[0-9]{1,4}){1,3}", bridge) or not re.fullmatch(r"[\w .()/-]{1,48}", system, re.A):
        return None
    return f"{app}|{bridge}|{system}"


def count_install(name):
    with lock:
        days = installs()
        day = days.setdefault(time.strftime("%Y-%m-%d", time.gmtime()), {})
        day[name] = day.get(name, 0) + 1
        path = os.path.join(FOLDER, "installs.json")
        with open(path + ".new", "w") as f:
            json.dump(days, f)
        os.replace(path + ".new", path)


def show_installs():
    days = installs()
    def by(part, only=APPS):
        count = collections.Counter()
        for day in days.values():
            for name, n in day.items():
                if name.split("|")[0] in only:
                    count[name.split("|")[part]] += n
        return count
    def line(count):
        return ", ".join(f"{n} {k}" for k, n in count.most_common(12)) or "none"
    print("Installs: ", line(by(0)))
    print("Bridge:   ", line(by(1)))
    for app in APPS:
        if by(2, (app,)):
            print(f"{app + ':':10}", line(by(2, (app,))))
    for d, day in sorted(days.items())[-14:]:
        count = collections.Counter()
        for name, n in day.items():
            count[name.split("|")[0]] += n
        print(f"  {d}: {line(count)}")


def keep(report):
    message = clean(report.get("message"), 5000)
    if not message:
        return None
    for old in names():
        if os.path.getmtime(os.path.join(FOLDER, old)) < time.time() - KEEP_DAYS * 86400:
            os.remove(os.path.join(FOLDER, old))
    name = time.strftime("%Y-%m-%d-%H%M%S-", time.gmtime()) + secrets.token_hex(3) + ".txt"
    text = (f"{message}\n\nReply to: {clean(report.get('contact'), 200) or 'not given'}\n"
            f"{clean(report.get('facts'), 1000)}\n\n--- log ---\n{clean(report.get('log'), 60000) or 'not included'}\n")
    with open(os.path.join(FOLDER, name), "w") as f:
        f.write(text)
    print("new report", name, flush=True)
    return name


class Door(http.server.BaseHTTPRequestHandler):
    timeout = 20

    def answer(self, code, text):
        body = text.encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def do_GET(self):
        self.answer(200, "Bridge reports") if self.path == "/" else self.answer(404, "Nothing here")

    def do_POST(self):
        if self.path not in ("/report", "/installed"):
            return self.answer(404, "Nothing here")
        length = self.headers.get("Content-Length", "")
        if not length.isdigit() or int(length) > BIGGEST:
            return self.answer(413, "Too long")
        try:
            report = json.loads(self.rfile.read(int(length)))
            assert isinstance(report, dict)
        except (ValueError, AssertionError):
            return self.answer(400, "Not a report")
        sender = self.headers.get("Fly-Client-IP") or self.client_address[0]
        if self.path == "/installed":
            name = install_of(report)
            if not name:
                return self.answer(400, "Not an install")
            if not allowed(sender, recent_installs, INSTALLS_PER_SENDER, 86400, INSTALLS_PER_DAY):
                return self.answer(429, "Too many for now")
            count_install(name)
            return self.answer(200, "OK")
        if not clean(report.get("message"), 5000):
            return self.answer(400, "Empty")
        if not allowed(sender, recent, PER_SENDER, 3600, PER_DAY):
            return self.answer(429, "Too many for now")
        self.answer(200, "OK " + keep(report))

    def log_message(self, *_):
        pass


class Server(http.server.ThreadingHTTPServer):
    address_family = socket.AF_INET6
    daemon_threads = True


if __name__ == "__main__":
    if sys.argv[1:] == ["dump"]:
        print(json.dumps({n: open(os.path.join(FOLDER, n)).read() for n in names()}))
    elif sys.argv[1:] == ["installs"]:
        show_installs()
    elif sys.argv[1:] == ["list"]:
        for n in names():
            with open(os.path.join(FOLDER, n)) as f:
                print(n[:-4], " ", f.readline().strip()[:100])
        print(len(names()), "reports")
    elif len(sys.argv) == 3 and sys.argv[1] == "show":
        print(next((open(os.path.join(FOLDER, n)).read() for n in names() if n[:-4] == sys.argv[2]), "No such report"))
    else:
        Server(("::", PORT), Door).serve_forever()

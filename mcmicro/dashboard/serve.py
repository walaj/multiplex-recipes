#!/usr/bin/env python3
"""Local dashboard for mcmicro_spot runs.

    ./serve.py                         # then open http://localhost:8765
    ./serve.py --batch prostate-dec    # only runs launched with --batch prostate-dec
    ./serve.py --out gs://other/prefix # results prefix (default: $MCMICRO_SPOT_OUT or gs://wala-lab-private/mcmicro-spot)
    ./serve.py --dump                  # print one status snapshot as JSON and exit
    ./serve.py --snapshot file.json    # serve a saved snapshot (no cloud calls)

Reads, every --interval seconds, with your gcloud login (read-only calls):
  <out>/<run>/bundle/run.conf     written by `mcmicro_spot.sh launch` (batch, image, machine)
  <out>/<run>/events/*            BOOT, FETCH_DONE, RUN_DONE, DONE, FAILED, ... written by job.sh
  <out>/<run>/heartbeat.json      phase, bytes fetched, running container; job.sh, every 60 s
  Compute Engine VMs and disks whose name starts with mcmicro-
and serves them as /status.json to index.html. Listens on 127.0.0.1 only.
Python standard library only; needs `gcloud` on PATH (for the access token and project).
"""
import argparse, datetime as dt, json, os, re, subprocess, sys, threading, time
import urllib.parse, urllib.request
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
STALE_S = 300          # heartbeat older than this while the VM runs -> "stale"
PIPELINE = [           # container image substring -> step label, in pipeline order
    ("unmicst", "UnMICST"), ("ilastik", "ilastik"), ("mesmer", "Mesmer"), ("cypository", "Cypository"),
    ("s3seg", "S3segmenter"), ("quantification", "MCquant"), ("mcquant", "MCquant"), ("scimap", "SCIMAP"),
]

# List prices, us-central1, USD, read 2026-12-30; edit here when they change or for another machine type.
# VM: gcloud-compute.com (third party); disk and external IP: cloud.google.com. Spot prices move.
VM_PER_H = {"n2-standard-32": {"SPOT": 0.9321, "ONDEMAND": 1.5539},   # vCPU + memory
            "n2-highmem-32": {"SPOT": 1.2575, "ONDEMAND": 2.0962}}
IP_PER_H = {"SPOT": 0.0025, "ONDEMAND": 0.005}
DISK_PER_GB_H = 0.000136986                                          # pd-balanced
B2_EGRESS_PER_GB = 0.01    # billed to the bucket owner by Backblaze, only beyond 3x the average monthly storage
BOOT_DISK_GB = 50
BOOT_LAG = dt.timedelta(seconds=60)    # VM start -> BOOT event, when the VM itself is gone


def now():
    return dt.datetime.now(dt.timezone.utc)


def parse_t(s):
    if not s:
        return None
    s = s.strip().replace("Z", "+00:00")
    for f in ("%Y%m%dT%H%M%S%z",):
        try:
            return dt.datetime.strptime(s, f)
        except ValueError:
            pass
    try:
        return dt.datetime.fromisoformat(s)
    except ValueError:
        return None


class Cloud:
    """Minimal GCS JSON + Compute API client using `gcloud auth print-access-token`."""

    def __init__(self):
        self._tok, self._tok_t = None, 0
        self.project = subprocess.run(["gcloud", "config", "get-value", "project"],
                                      capture_output=True, text=True).stdout.strip()

    def token(self):
        if not self._tok or time.time() - self._tok_t > 1800:
            r = subprocess.run(["gcloud", "auth", "print-access-token"], capture_output=True, text=True)
            if r.returncode:
                raise RuntimeError("gcloud auth print-access-token failed: " + r.stderr.strip()[-300:])
            self._tok, self._tok_t = r.stdout.strip(), time.time()
        return self._tok

    def get(self, url, params=None, raw=False, retry=True):
        if params:
            url += "?" + urllib.parse.urlencode(params)
        req = urllib.request.Request(url, headers={"Authorization": "Bearer " + self.token()})
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                body = r.read()
        except urllib.error.HTTPError as e:
            if e.code == 401 and retry:     # gcloud may hand out a token that has only minutes left
                self._tok = None
                return self.get(url, None, raw, retry=False)
            msg = e.read().decode(errors="replace")
            try:
                msg = json.loads(msg)["error"]["message"]
            except Exception:
                pass
            raise RuntimeError(f"HTTP {e.code} for {url.split('?')[0]}: {msg}") from None
        return body if raw else json.loads(body)

    def list_objects(self, bucket, prefix, glob):
        out, page = [], None
        while True:
            p = {"prefix": prefix, "matchGlob": glob, "fields": "items(name,size,updated),nextPageToken"}
            if page:
                p["pageToken"] = page
            j = self.get(f"https://storage.googleapis.com/storage/v1/b/{bucket}/o", p)
            out += j.get("items", [])
            page = j.get("nextPageToken")
            if not page:
                return out

    def read_object(self, bucket, name):
        q = urllib.parse.quote(name, safe="")
        return self.get(f"https://storage.googleapis.com/storage/v1/b/{bucket}/o/{q}", {"alt": "media"},
                        raw=True).decode(errors="replace")

    def aggregated(self, kind, fields):
        j = self.get(f"https://compute.googleapis.com/compute/v1/projects/{self.project}/aggregated/{kind}",
                     {"filter": 'name eq "mcmicro-.*"', "fields": f"items/*/{kind}({fields})"})
        return [x for v in j.get("items", {}).values() for x in v.get(kind, [])]


class Collector:
    def __init__(self, cloud, out, batch):
        m = re.match(r"gs://([^/]+)/?(.*)$", out.rstrip("/"))
        if not m:
            sys.exit(f"--out must be gs://bucket[/prefix], got {out}")
        self.cloud, self.out, self.batch = cloud, out.rstrip("/"), batch
        self.bucket, self.prefix = m.group(1), (m.group(2) + "/" if m.group(2) else "")
        self.cache = {}  # object name -> (updated, text)
        self.outputs = {}  # run id -> (time listed, files) for finished runs
        self.status = {"generated": None, "out": self.out, "runs": [], "resources": {}, "error": "starting..."}
        self.lock = threading.Lock()

    def text(self, o):
        c = self.cache.get(o["name"])
        if c and c[0] == o["updated"]:
            return c[1]
        t = self.cloud.read_object(self.bucket, o["name"])
        self.cache[o["name"]] = (o["updated"], t)
        return t

    def output_files(self, rid, names):
        """Files in <run>/results/, once uploading has begun. A finished run is re-listed every 10 min."""
        if "RUN_DONE" not in names and "DONE" not in names:
            return []
        c = self.outputs.get(rid)
        if c and time.time() - c[0] < 600:
            return c[1]
        base = f"{self.prefix}{rid}/results/"
        files = [{"path": o["name"][len(base):], "size": int(o.get("size", 0))}
                 for o in self.cloud.list_objects(self.bucket, base, "**") if not o["name"].endswith("/")]
        if "DONE" in names:
            self.outputs[rid] = (time.time(), files)
        return files

    def collect(self):
        objs = self.cloud.list_objects(self.bucket, self.prefix,
                                       "**/{run.conf,job.sh,heartbeat.json,summary.txt,*Z.*}")
        runs = {}
        for o in objs:
            rel = o["name"][len(self.prefix):].split("/")
            if len(rel) < 2:
                continue
            rid, rest = rel[0], "/".join(rel[1:])
            if rid == "image-build":
                continue
            r = runs.setdefault(rid, {"id": rid, "events": [], "conf": {}, "heartbeat": None,
                                      "has_summary": False})
            if rest == "bundle/run.conf":
                r["conf"] = dict(l.split("=", 1) for l in self.text(o).splitlines() if "=" in l)
            elif rest == "heartbeat.json":
                try:
                    r["heartbeat"] = json.loads(self.text(o))
                except ValueError:
                    pass
            elif rest == "results/run_info/summary.txt":
                r["has_summary"] = True
            elif len(rel) == 3 and rel[1] == "events":
                m = re.match(r"(\d{8}T\d{6}Z)\.(\w+)$", rel[2])
                if m:
                    line = self.text(o).strip().split(None, 5)  # time vm machine model NAME text
                    r["events"].append({"time": parse_t(m.group(1)).isoformat(), "name": m.group(2),
                                        "vm": line[1] if len(line) > 1 else "",
                                        "machine": line[2] if len(line) > 2 else "",
                                        "model": line[3] if len(line) > 3 else "",
                                        "text": line[5] if len(line) > 5 else ""})
        vms = self.cloud.aggregated("instances", "name,status,labels,machineType,zone,"
                                    "scheduling/provisioningModel,creationTimestamp")
        disks = self.cloud.aggregated("disks", "name,sizeGb,labels,users,zone,creationTimestamp")
        stops = self.preemptions()
        out = []
        for rid, r in runs.items():
            if self.batch and r["conf"].get("BATCH") != self.batch:
                continue
            out.append(derive(r, [v for v in vms if v.get("labels", {}).get("mcmicro-run") == rid],
                              [d for d in disks if d["name"] == f"mcmicro-{rid}-data"], stops))
            out[-1]["outputs"] = self.output_files(rid, [e["name"] for e in r["events"]])
        known = {r["id"] for r in runs.values()}
        res = {
            "vms": [{"name": v["name"], "status": v["status"], "run": v.get("labels", {}).get("mcmicro-run"),
                     "machine": v["machineType"].rsplit("/", 1)[-1],
                     "model": v.get("scheduling", {}).get("provisioningModel", "STANDARD"),
                     "since": v.get("creationTimestamp")} for v in vms],
            "disks": [{"name": d["name"], "size_gb": int(d.get("sizeGb", 0)),
                       "run": d.get("labels", {}).get("mcmicro-run"),
                       "attached": bool(d.get("users")), "since": d.get("creationTimestamp")} for d in disks],
        }
        vm_run = {v["name"]: v["run"] for v in res["vms"]}
        for d in res["disks"]:      # a boot disk has its VM's name and no label
            d["run"] = d["run"] or vm_run.get(d["name"])
        for x in res["vms"] + res["disks"]:
            x["orphan"] = x["run"] not in known
        out.sort(key=lambda r: r["launched"] or "", reverse=True)
        batches = sorted({r["conf"].get("BATCH") for r in runs.values() if r["conf"].get("BATCH")})
        return {"generated": now().isoformat(), "out": self.out, "project": self.cloud.project,
                "batch": self.batch, "batches": batches, "runs": out, "resources": res, "error": None}

    def preemptions(self):
        """[(vm name, time)] of recent preemptions; only sharpens the cost estimate, so errors are ignored."""
        zone = os.environ.get("ZONE", "us-central1-a")
        url = f"https://compute.googleapis.com/compute/v1/projects/{self.cloud.project}/zones/{zone}/operations"
        try:
            j = self.cloud.get(url, {"filter": 'operationType="compute.instances.preempted"',
                                     "fields": "items(targetLink,insertTime)"})
            return [(o["targetLink"].rsplit("/", 1)[-1], parse_t(o["insertTime"])) for o in j.get("items", [])]
        except Exception:
            return []

    def loop(self, interval):
        while True:
            try:
                s = self.collect()
            except Exception as e:  # keep serving the last good snapshot
                with self.lock:
                    self.status = dict(self.status, error=str(e), error_at=now().isoformat())
            else:
                with self.lock:
                    self.status = s
            time.sleep(interval)


def step_of(containers):
    for key, label in PIPELINE:
        if key in (containers or ""):
            return label
    return (containers or "").split(":")[0].rsplit("/", 1)[-1] or None


def cost(ev, hb, conf, vm, disk, stops, t_now):
    """Estimated USD so far: VM time (vCPU + memory + IP) and disks (data + boot)."""
    # one entry per VM that has existed: [start, name, machine, model]
    segs = [[parse_t(e["time"]) - BOOT_LAG, e["vm"], e["machine"], e["model"]] for e in ev if e["name"] == "BOOT"]
    if vm:
        t = parse_t(vm.get("creationTimestamp")) or t_now
        live = [t, vm["name"], vm["machineType"].rsplit("/", 1)[-1],
                "SPOT" if vm.get("scheduling", {}).get("provisioningModel") == "SPOT" else "ONDEMAND"]
        if segs and segs[-1][0] + BOOT_LAG >= t:
            segs[-1] = live
        else:                       # recreated, not booted far enough to report yet
            segs.append(live)
    ends = [parse_t(e["time"]) for e in ev if e["name"] in ("DONE", "FAILED", "STEP_UP", "SWITCH_ONDEMAND")]
    vm_usd = boot_usd = 0.0
    unpriced = None
    for i, (t0, name, machine, model) in enumerate(segs):
        last = i == len(segs) - 1
        if last and vm:
            t1 = t_now
        else:
            limit = t_now if last else segs[i + 1][0]
            seen = [t for t in ends + [t for n, t in stops if n == name] if t0 < t <= limit]
            if not seen and last:   # gone without a trace: last sign of life
                t = parse_t((hb or {}).get("time"))
                seen = [t] if t and t0 < t <= limit else [t0 + BOOT_LAG]
            t1 = min(seen) if seen else limit
        h = max(0.0, (t1 - t0).total_seconds() / 3600)
        price = VM_PER_H.get(machine)
        if price:
            vm_usd += h * (price[model] + IP_PER_H[model])
        else:
            unpriced = machine
        boot_usd += h * BOOT_DISK_GB * DISK_PER_GB_H
    # data disk: from its creation until now, or (deleted) from launch to the last event
    gb = int(disk.get("sizeGb", 0)) if disk else None
    t0 = parse_t(disk.get("creationTimestamp")) if disk else parse_t(conf.get("LAUNCHED"))
    if not t0 and segs:
        t0 = segs[0][0]
    t1 = t_now if disk else parse_t(ev[-1]["time"]) if ev else None
    if gb is None:                  # same sizing rule as mcmicro_spot.sh: image + 40% + 10
        m = next((re.match(r"([\d.]+)([GT])", e["text"]) for e in ev if e["name"] == "FETCH_DONE"), None)
        gb = float(m.group(1)) * (1024 if m.group(2) == "T" else 1) * 1.4 + 10 if m else 0
    data_usd = max(0.0, (t1 - t0).total_seconds() / 3600) * gb * DISK_PER_GB_H if t0 and t1 else 0.0
    rate = gb * DISK_PER_GB_H if disk else 0.0
    if vm:
        _, _, machine, model = segs[-1]
        rate += BOOT_DISK_GB * DISK_PER_GB_H
        if machine in VM_PER_H:
            rate += VM_PER_H[machine][model] + IP_PER_H[model]
    return {"vm": None if unpriced else vm_usd, "disk": data_usd + boot_usd,
            "total": None if unpriced else vm_usd + data_usd + boot_usd,
            "per_h": None if unpriced else rate, "unpriced": unpriced}


def egress(ev, hb, conf):
    """Most the image download can cost (USD), or None if the source has no known price.
    Google does not charge for data coming in; Backblaze charges only beyond its free allowance."""
    host = urllib.parse.urlparse(conf.get("IMAGE_URL", "")).hostname or ""
    if not host.endswith(".backblazeb2.com"):
        return None
    n = (hb or {}).get("have") or 0
    if not n:
        m = next((re.match(r"([\d.]+)([GT])", e["text"]) for e in ev if e["name"] == "FETCH_DONE"), None)
        n = float(m.group(1)) * 1024 ** (4 if m.group(2) == "T" else 3) if m else 0
    return n / 1e9 * B2_EGRESS_PER_GB


def derive(r, vms, disks, stops=()):
    """One run -> stage, health and the numbers the page shows."""
    ev = sorted(r["events"], key=lambda e: e["time"])
    names = [e["name"] for e in ev]
    hb, conf = r["heartbeat"], r["conf"]
    vm = vms[0] if vms else None
    t_now = now()
    last_boot = max((i for i, n in enumerate(names) if n == "BOOT"), default=-1)
    after = names[last_boot + 1:] if last_boot >= 0 else names   # what happened on the latest boot

    hb_age = None
    if hb and parse_t(hb.get("time")):
        hb_age = (t_now - parse_t(hb["time"])).total_seconds()
    # a heartbeat from before the latest BOOT belongs to an earlier VM
    hb_current = hb and (last_boot < 0 or hb.get("time", "") >= ev[last_boot]["time"][:19])

    step, fetch_pct = None, None
    if "DONE" in names:
        stage = "done"
    elif "FAILED" in after or (last_boot < 0 and "FAILED" in names):
        stage = "failed"
    elif "RUN_DONE" in names:
        stage = "upload"
    elif "FETCH_DONE" in names or (hb_current and hb.get("phase") == "run"):
        stage = "pipeline"
        step = step_of(hb.get("containers")) if hb_current else None
    elif last_boot >= 0:
        stage = "fetch"
    else:
        stage = "launched"
    if stage == "fetch" and hb_current and hb.get("want"):
        fetch_pct = min(100.0, 100.0 * hb.get("have", 0) / hb["want"])

    # health: is something actually working on it?
    terminal = stage in ("done", "failed")
    if terminal:
        health = "ok" if stage == "done" else "failed"
    elif not vm:
        health = "no_vm"          # preempted and waiting for the group to recreate, or Spot stockout
    elif vm["status"] != "RUNNING":
        health = "vm_" + vm["status"].lower()
    elif stage != "launched" and hb_age is not None and hb_age > STALE_S:
        health = "stale"
    else:
        health = "running"

    boots = [e for e in ev if e["name"] == "BOOT"]
    ups = [e for e in ev if e["name"] == "STEP_UP"]
    moving = ups[-1]["text"].split()[0] if ups and ups[-1] is ev[-1] and ups[-1]["text"] else None
    if moving:
        health = "moving"         # out of memory; the larger VM has not started yet
    launched = conf.get("LAUNCHED") or (ev[0]["time"] if ev else None)
    end = next((e["time"] for e in reversed(ev) if e["name"] in ("DONE", "FAILED")), None) if terminal else None
    t0, t1 = parse_t(launched), parse_t(end) or t_now
    fail = next((e["text"] for e in reversed(ev) if e["name"] == "FAILED"), None) if stage == "failed" else None
    return {
        "id": r["id"], "conf": conf, "stage": stage, "step": step, "health": health,
        "fetch_pct": fetch_pct, "steps_done": hb.get("steps_done") if hb_current else None,
        "heartbeat": hb, "heartbeat_age_s": hb_age, "launched": launched, "ended": end,
        "elapsed_s": (t1 - t0).total_seconds() if t0 else None,
        "boots": len(boots), "spot_boots": sum(1 for e in boots if e["model"] == "SPOT"),
        "machine": boots[-1]["machine"] if boots else None,
        "stepped_up": len(ups), "moving_to": moving,
        "switched_ondemand": "SWITCH_ONDEMAND" in names, "failure": fail,
        "vm": {"name": vm["name"], "status": vm["status"],
               "model": vm.get("scheduling", {}).get("provisioningModel", "STANDARD"),
               "machine": vm["machineType"].rsplit("/", 1)[-1]} if vm else None,
        "disk": {"name": disks[0]["name"], "size_gb": int(disks[0].get("sizeGb", 0))} if disks else None,
        "cost": dict(cost(ev, hb, conf, vm, disks[0] if disks else None, stops, t_now),
                     egress_max=egress(ev, hb, conf)),
        "events": ev[-12:], "has_summary": r["has_summary"],
    }


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", default=os.environ.get("MCMICRO_SPOT_OUT", "gs://wala-lab-private/mcmicro-spot"))
    ap.add_argument("--batch", help="show only runs with this batch label")
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--interval", type=int, default=30, help="seconds between cloud polls (default 30)")
    ap.add_argument("--dump", action="store_true", help="print one snapshot as JSON and exit")
    ap.add_argument("--snapshot", help="serve this saved status JSON instead of polling the cloud")
    a = ap.parse_args()

    if a.snapshot:
        snap = json.load(open(a.snapshot))
        get_status = lambda: snap
    else:
        col = Collector(Cloud(), a.out, a.batch)
        if a.dump:
            json.dump(col.collect(), sys.stdout, indent=1)
            return
        threading.Thread(target=col.loop, args=(a.interval,), daemon=True).start()

        def get_status():
            with col.lock:
                return col.status

    class H(SimpleHTTPRequestHandler):
        def __init__(self, *x, **k):
            super().__init__(*x, directory=HERE, **k)

        def do_GET(self):
            if self.path.split("?")[0] == "/status.json":
                b = json.dumps(get_status()).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(b)))
                self.end_headers()
                self.wfile.write(b)
            elif self.path.split("?")[0] in ("/", "/index.html"):
                self.path = "/index.html"
                super().do_GET()
            else:
                self.send_error(404)

        def log_message(self, *x):
            pass

    srv = ThreadingHTTPServer(("127.0.0.1", a.port), H)
    print(f"mcmicro dashboard: http://localhost:{a.port}   ({a.snapshot or a.out}"
          f"{', batch ' + a.batch if a.batch else ''}; Ctrl-C to stop)", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()

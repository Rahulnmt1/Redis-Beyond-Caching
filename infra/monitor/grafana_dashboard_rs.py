#!/usr/bin/env python3
# श्री राधा
"""Grafana dashboard for a Redis Software database, built from what its cluster Prometheus endpoint (:8070) exports.

  python3 infra/monitor/grafana_dashboard_rs.py --uid UID --title TITLE --names names.json --meta metadata.json > dashboard.json

names.json is Prometheus' reply to the query  count by (__name__, job) ({job=~"..."}) : every series name of every
scrape job. metadata.json is its GET /api/v1/targets/metadata reply: type and help text, where the cluster gives
them (its v1 format gives none for the shard series). infra/up.sh fetches both and installs the result in Grafana.

Rows, following the Cluster Manager UI's metrics pages:
  Database: operations | resources      bdb_* (v1 format)
  Shards: one line per shard            redis_* (v1 format, label redis = shard id)
  Node                                  node_* (v1 format)
  Docker Desktop VM                     node_exporter, the machine under the cluster
  then collapsed rows with every series the cluster exports, v1 (path /) and v2 (path /v2), grouped by prefix.

Units: bdb_* are already per-second rates or gauges (bdb_total_req = ops/s), latencies are in seconds, CPU is in
cores. Shard redis_* v1 metrics mirror INFO, so the cumulative ones are shown as rate(); so are all counters.
A curated panel is left out when the cluster exports none of the series it reads, so a RAM-only database gets no
empty flash panels. UI names and definitions: https://redis.io/docs/latest/operate/rs/references/metrics/
"""
import argparse
import itertools
import json
import re

ap = argparse.ArgumentParser()
ap.add_argument("--uid", required=True)
ap.add_argument("--title", required=True)
ap.add_argument("--names", required=True, help="Prometheus reply to: count by (__name__, job) ({job=~...}) (JSON file)")
ap.add_argument("--meta", required=True, help="Prometheus /api/v1/targets/metadata reply (JSON file)")
ap.add_argument("--v1-job", default="redis-software")
ap.add_argument("--v2-job", default="redis-software-v2")
ap.add_argument("--host-job", default="node")
ap.add_argument("--host-name", default="Docker Desktop VM")
a = ap.parse_args()

META, SERIES = {}, {}   # job -> {metric name: (type, help)}; job -> set of series names
for m in json.load(open(a.meta))["data"]:
    META.setdefault(m["target"].get("job", ""), {})[m["metric"]] = (m.get("type", ""), m.get("help", ""))
for r in json.load(open(a.names))["data"]["result"]:
    SERIES.setdefault(r["metric"].get("job", ""), set()).add(r["metric"]["__name__"])


def catalog(job):
    """{metric: (type, help)} for a job: every series name, with a histogram's or summary's parts folded into one."""
    meta, out = META.get(job, {}), {}
    for n in SERIES.get(job, ()):
        base = re.sub(r"_(bucket|sum|count)$", "", n)
        if base != n and meta.get(base, ("",))[0] in ("histogram", "summary"):
            out[base] = meta[base]
        else:
            out[n] = meta.get(n, ("", ""))
    return out


V1, V2, HOST = (catalog(j) for j in (a.v1_job, a.v2_job, a.host_job))

DS = {"type": "prometheus", "uid": "prom"}
PID = itertools.count(1)
panels = []
TOKEN = re.compile(r"[a-zA-Z_:][a-zA-Z0-9_:]*")
B = f'job="{a.v1_job}"'                     # database and node series (v1)
S = f'job="{a.v1_job}",redis=~".+"'         # every shard (v1)
H = f'job="{a.host_job}"'                   # node_exporter
SL = "shard {{redis}} {{role}} {{slots}}"


def row(title, collapsed=False):
    p = {"type": "row", "title": title, "collapsed": collapsed, "gridPos": {"h": 1, "w": 24, "x": 0, "y": 0},
         "id": next(PID), "panels": []}
    panels.append(p)
    return p


def ts(title, targets, unit="short", desc="", names=None, w=8, h=7, into=None, stack=False):
    """One time-series panel. With names, targets that read no exported metric are dropped (and so is an empty panel)."""
    if names is not None:
        targets = [(e, l) for e, l in targets if any(t in names for t in TOKEN.findall(e))]
        if not targets:
            return None
    p = {"type": "timeseries", "title": title, "description": desc, "datasource": DS, "id": next(PID),
         "gridPos": {"h": h, "w": w, "x": 0, "y": 0},
         "fieldConfig": {"defaults": {"unit": unit, "custom": {"lineWidth": 1, "fillOpacity": 10 if stack else 0,
                                                                "stacking": {"mode": "normal" if stack else "none"}}},
                         "overrides": []},
         "options": {"legend": {"displayMode": "table", "placement": "bottom", "calcs": ["lastNotNull", "max", "mean"]},
                     "tooltip": {"mode": "multi"}},
         "targets": [{"datasource": DS, "expr": e, "legendFormat": l, "refId": chr(65 + i)} for i, (e, l) in enumerate(targets)]}
    (into["panels"] if into is not None else panels).append(p)
    return p


def grid(ps, y):
    """Place panels left to right, wrapping at 24 columns; returns the y below them."""
    x = line_h = 0
    for p in ps:
        w, h = p["gridPos"]["w"], p["gridPos"]["h"]
        if x + w > 24:
            x, y, line_h = 0, y + line_h, 0
        p["gridPos"].update({"x": x, "y": y})
        x, line_h = x + w, max(line_h, h)
    return y + line_h


def layout():
    out, y, i = [], 0, 0
    while i < len(panels):
        p = panels[i]
        i += 1
        p["gridPos"]["y"] = y
        y += 1
        out.append(p)
        if p["type"] != "row":
            continue
        if p["collapsed"]:
            grid(p["panels"], y)
            continue
        own = []
        while i < len(panels) and panels[i]["type"] != "row":
            own.append(panels[i])
            i += 1
        y = grid(own, y)
        out.extend(own)
    return out


def drop_if_empty(r):
    if panels[-1] is r:
        panels.pop()


# ---------------------------------------------------------------- Database: operations (UI: "Database operations")
r = row("Database: operations")
ts("Ops/sec", [(f"sum(bdb_total_req{{{B}}})", "ops/sec")], "ops", "All requests on the database per second (bdb_total_req).", V1)
ts("Reads/sec, Writes/sec, Other commands/sec", [(f"sum(bdb_read_req{{{B}}})", "reads/sec"), (f"sum(bdb_write_req{{{B}}})", "writes/sec"),
   (f"sum(bdb_other_req{{{B}}})", "other commands/sec")], "ops", names=V1)
ts("Latency: average, reads, writes, other commands", [(f"avg(bdb_avg_latency{{{B}}})", "latency"), (f"avg(bdb_avg_read_latency{{{B}}})", "read latency"),
   (f"avg(bdb_avg_write_latency{{{B}}})", "write latency"), (f"avg(bdb_avg_other_latency{{{B}}})", "other commands latency")], "s",
   "Server-side latency from the proxy's point of view, without the client network (bdb_avg_*_latency, seconds).", V1)
ts("Hit ratio", [(f"sum(bdb_read_hits{{{B}}}) / clamp_min(sum(bdb_read_hits{{{B}}}) + sum(bdb_read_misses{{{B}}}), 1)", "hit ratio")], "percentunit", names=V1)
ts("Read misses/sec, Write misses/sec", [(f"sum(bdb_read_misses{{{B}}})", "read misses/sec"), (f"sum(bdb_write_misses{{{B}}})", "write misses/sec")], "ops", names=V1)
ts("Evicted objects/sec, Expired objects/sec", [(f"sum(bdb_evicted_objects{{{B}}})", "evicted/sec"), (f"sum(bdb_expired_objects{{{B}}})", "expired/sec")], "ops", names=V1)
drop_if_empty(r)

# ---------------------------------------------------------------- Database: resources (UI: "Resource usage")
r = row("Database: resources")
ts("Used memory and memory limit", [(f"sum(bdb_used_memory{{{B}}})", "used memory"), (f"sum(bdb_memory_limit{{{B}}})", "memory limit")], "bytes", names=V1)
ts("Memory usage", [(f"sum(bdb_used_memory{{{B}}}) / sum(bdb_memory_limit{{{B}}})", "memory usage")], "percentunit", names=V1)
ts("Total keys", [(f"sum(bdb_no_of_keys{{{B}}})", "keys"), (f"sum(bdb_no_of_expires{{{B}}})", "keys with a TTL")], "short", names=V1)
ts("Connections", [(f"sum(bdb_conns{{{B}}})", "connections")], "short", names=V1)
ts("Incoming and outgoing traffic", [(f"sum(bdb_ingress_bytes{{{B}}})", "incoming"), (f"sum(bdb_egress_bytes{{{B}}})", "outgoing")], "Bps", names=V1)
ts("CPU: main thread, fork, all shard threads (cores)", [(f"sum(bdb_main_thread_cpu_user{{{B}}}) + sum(bdb_main_thread_cpu_system{{{B}}})", "main thread"),
   (f"sum(bdb_fork_cpu_user{{{B}}}) + sum(bdb_fork_cpu_system{{{B}}})", "fork"),
   (f"sum(bdb_shard_cpu_user{{{B}}}) + sum(bdb_shard_cpu_system{{{B}}})", "all shard threads")],
   "short", "In cores (1 = one full core), summed over the database's shards.", V1)
ts("Memory fragmentation ratio", [(f"avg(bdb_mem_frag_ratio{{{B}}})", "RAM fragmentation")], "short", names=V1)
drop_if_empty(r)

# ---------------------------------------------------------------- Shards (UI: shard metrics), one line per shard
r = row("Shards: one line per shard")
ts("Ops/sec", [(f"redis_instantaneous_ops_per_sec{{{S}}}", SL)], "ops", names=V1)
ts("Commands processed/sec", [(f"rate(redis_total_commands_processed{{{S}}}[1m])", SL)], "ops", names=V1)
ts("CPU usage (%, 100 = one core)", [(f"redis_process_cpu_usage_percent{{{S}}}", SL)], "percent", names=V1)
ts("Main thread CPU (cores)", [(f"rate(redis_process_main_thread_cpu_user_seconds_total{{{S}}}[1m]) + rate(redis_process_main_thread_cpu_system_seconds_total{{{S}}}[1m])", SL)],
   "short", "The single-threaded part of each shard: near 1.0 means that shard is saturated.", V1)
ts("Used memory", [(f"redis_used_memory{{{S}}}", SL)], "bytes", names=V1)
ts("Total keys", [(f"redis_db_keys{{{S}}}", SL)], "short", names=V1)
ts("Hit ratio", [(f"rate(redis_keyspace_read_hits{{{S}}}[1m]) / clamp_min(rate(redis_keyspace_read_hits{{{S}}}[1m]) + rate(redis_keyspace_read_misses{{{S}}}[1m]), 1e-9)", SL)],
   "percentunit", names=V1)
ts("Evicted and expired objects/sec", [(f"rate(redis_evicted_keys{{{S}}}[1m])", "evicted " + SL), (f"rate(redis_expired_keys{{{S}}}[1m])", "expired " + SL)], "ops", names=V1)
ts("Connections", [(f"redis_connected_clients{{{S}}}", SL)], "short", names=V1)
ts("Network in/out", [(f"rate(redis_total_net_input_bytes{{{S}}}[1m])", "in " + SL), (f"rate(redis_total_net_output_bytes{{{S}}}[1m])", "out " + SL)], "Bps", names=V1)
ts("Memory fragmentation ratio", [(f"redis_mem_fragmentation_ratio{{{S}}}", SL)], "short", names=V1)
ts("AOF rewrite and fork", [(f"redis_aof_rewrite_in_progress{{{S}}}", "AOF rewrite " + SL), (f"redis_current_fork_perc{{{S}}}", "fork % " + SL)], "short",
   "An AOF rewrite or snapshot forks the shard.", V1)
drop_if_empty(r)

# ---------------------------------------------------------------- Node (UI: node metrics)
r = row("Node")
ts("CPU usage", [(f"avg(node_cpu_user{{{B}}})", "user"), (f"avg(node_cpu_system{{{B}}})", "system"), (f"avg(node_cpu_iowait{{{B}}})", "iowait"),
   (f"avg(node_cpu_steal{{{B}}})", "steal")], "percentunit", names=V1, stack=True)
ts("Free RAM", [(f"sum(node_free_memory{{{B}}})", "free"), (f"sum(node_available_memory{{{B}}})", "available for databases"),
   (f"sum(node_provisional_memory{{{B}}})", "provisional (for new shards)")], "bytes", names=V1)
ts("Free disk space", [(f"sum(node_ephemeral_storage_free{{{B}}})", "ephemeral"), (f"sum(node_persistent_storage_free{{{B}}})", "persistent")], "bytes", names=V1)
ts("Network", [(f"sum(node_ingress_bytes{{{B}}})", "incoming"), (f"sum(node_egress_bytes{{{B}}})", "outgoing")], "Bps", names=V1)
ts("Requests/sec and connections", [(f"sum(node_total_req{{{B}}})", "requests/sec"), (f"sum(node_conns{{{B}}})", "connections")], "short", names=V1)
ts("Average latency (node)", [(f"avg(node_avg_latency{{{B}}})", "latency")], "s", names=V1)
drop_if_empty(r)

# ---------------------------------------------------------------- the machine under the cluster (node_exporter)
r = row(f"{a.host_name} (node_exporter)")
ts("CPU busy", [(f'1 - avg by (instance) (rate(node_cpu_seconds_total{{{H},mode="idle"}}[1m]))', "{{instance}}")], "percentunit",
   "Close to 100% means the machine, not Redis, is the limit.", HOST)
ts("Memory", [(f"node_memory_MemAvailable_bytes{{{H}}}", "available"), (f"node_memory_MemTotal_bytes{{{H}}}", "total")], "bytes", names=HOST)
ts("Disk bytes/sec", [(f"sum(rate(node_disk_read_bytes_total{{{H}}}[1m]))", "read"), (f"sum(rate(node_disk_written_bytes_total{{{H}}}[1m]))", "written")], "Bps", names=HOST)
ts("Load average", [(f"node_load1{{{H}}}", "1 min"), (f"node_load5{{{H}}}", "5 min")], "short", names=HOST)
drop_if_empty(r)

# ---------------------------------------------------------------- every series the cluster exports (collapsed)
V1_CTR = re.compile(r"(_total$|_processed$|_bytes$|_reads$|_writes$|_dels$|_hits$|_misses$|^redis_evicted_|^redis_expired_|_rewrites$|"
                    r"_ratio_(redis|flash|ram)$|_time$|_received$|_rejected$|_metaonly$|_evictions$|_cycles|_sum$|_errors$|_count$|_milliseconds$)")
V1_LEGEND = {"bdb": "db {{bdb}}", "redis": SL, "node": "node {{node}}"}


def all_rows(fmt, names, job, v1):
    groups = {}
    for m in sorted(names):
        if v1 and re.search(r"_(max|min|median)$", m):      # v1 repeats most series with these suffixes
            continue
        groups.setdefault(m.split("_", 1)[0], []).append(m)
    small = sorted(m for ms in groups.values() if len(ms) < 5 for m in ms)
    big = sorted(((p, ms) for p, ms in groups.items() if len(ms) >= 5), key=lambda kv: -len(kv[1]))
    for prefix, ms in big + ([("other", small)] if small else []):
        title = f"{fmt} format, {prefix}_*" if prefix != "other" else f"{fmt} format, other"
        r = row(f"{title}: all {len(ms)} series", collapsed=True)
        for m in ms:
            typ, help_ = names[m]
            flt = f'job="{job}"'
            legend = V1_LEGEND.get(prefix, "__auto") if v1 else "__auto"
            if typ == "histogram":
                ts(m + " (p99)", [(f"histogram_quantile(0.99, sum by (le) (rate({m}_bucket{{{flt}}}[1m])))", "p99")], "short", help_, w=6, h=6, into=r)
            elif typ == "summary":
                ts(m + " (average)", [(f"sum(rate({m}_sum{{{flt}}}[1m])) / sum(rate({m}_count{{{flt}}}[1m]))", "average")], "short", help_, w=6, h=6, into=r)
            elif typ == "counter" or (v1 and prefix == "redis" and V1_CTR.search(m)):
                ts(m + " (per second)", [(f"rate({m}{{{flt}}}[1m])", legend)], "short", help_, w=6, h=6, into=r)
            else:
                ts(m, [(f"{m}{{{flt}}}", legend)], "short", help_, w=6, h=6, into=r)


all_rows("v1", V1, a.v1_job, True)
all_rows("v2", V2, a.v2_job, False)

json.dump({"uid": a.uid, "title": a.title, "tags": ["redis-software", "beyond-caching", "local"], "timezone": "browser",
           "refresh": "10s", "schemaVersion": 39, "time": {"from": "now-30m", "to": "now"}, "panels": layout(),
           "templating": {"list": []}},
          open("/dev/stdout", "w"), indent=1)

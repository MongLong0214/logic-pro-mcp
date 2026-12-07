# Drives logic_tracks mute/solo/arm on track 1 over stdio and reads the input source around each call.
# usage: python3 Scripts/observations/track-key-commands-under-input-source.py <LogicProMCP> <out.json> <select-input-source binary> <expected source id> mute:true mute:false ...
# Build the selector with: swiftc Scripts/observations/select-input-source.swift -o <dir>/select-input-source
import json, subprocess, sys, time, threading, queue, os
binary, out, selsrc, expect = sys.argv[1:5]; calls = sys.argv[5:]
errf = open(out + ".stderr", "w")
p = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errf, text=True, bufsize=1)
q = queue.Queue(); threading.Thread(target=lambda: [q.put(l) for l in p.stdout], daemon=True).start()
n = [0]
def call(method, params, timeout=60):
    n[0] += 1; i = n[0]
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params}) + "\n"); p.stdin.flush()
    end = time.time() + timeout
    while time.time() < end:
        try: l = q.get(timeout=max(0.1, end - time.time()))
        except queue.Empty: break
        try: m = json.loads(l)
        except ValueError: continue
        if m.get("id") == i: return m
    return {"no_reply": True}
def source():
    return subprocess.run([selsrc, "-"], capture_output=True, text=True).stdout.strip().split(": ", 1)[-1]
call("initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "verify", "version": "1"}})
p.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n"); p.stdin.flush()
time.sleep(3)
res = []
for c in calls:
    cmd, _, en = c.partition(":")
    params = {"index": 1} if not en else {"index": 1, "enabled": en == "true"}
    before = source(); t = time.time()
    m = call("tools/call", {"name": "logic_tracks", "arguments": {"command": cmd, "params": params}})
    after = source()
    sc = (m.get("result") or {}).get("structuredContent") or {}
    row = {"call": c, "seconds": round(time.time() - t, 3), "source_before": before, "source_after": after,
           "source_kept": before == after == expect, "state": sc.get("state"), "action": sc.get("action"),
           "error": sc.get("error"), "hint": sc.get("hint"), "observed": sc.get("observed"), "response": m}
    res.append(row)
    print(c, row["state"], row["action"], row["error"], "kept=%s" % row["source_kept"], (row["hint"] or "")[:200])
    time.sleep(1)
p.stdin.close(); p.terminate(); p.wait(timeout=10)
json.dump(res, open(out, "w"), indent=1, ensure_ascii=False)

#!/usr/bin/env python3
"""Drive logic_transport set_tempo repeatedly through a LogicProMCP binary over stdio.

usage: set-tempo-repeat.py <LogicProMCP> <out.json> [count] [tempoA] [tempoB]
Alternates tempoA/tempoB `count` times and writes every response with its state.
"""
import json, subprocess, sys, time

def main():
    binary, out = sys.argv[1], sys.argv[2]
    count = int(sys.argv[3]) if len(sys.argv) > 3 else 16
    a, b = (sys.argv[4], sys.argv[5]) if len(sys.argv) > 5 else ("97", "120")
    proc = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, text=True)
    next_id = [0]
    def rpc(method, params, notify=False):
        msg = {"jsonrpc": "2.0", "method": method, "params": params}
        if not notify:
            next_id[0] += 1
            msg["id"] = next_id[0]
        proc.stdin.write(json.dumps(msg) + "\n"); proc.stdin.flush()
        if notify:
            return None
        while True:
            reply = json.loads(proc.stdout.readline())
            if reply.get("id") == next_id[0]:
                return reply
    rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                       "clientInfo": {"name": "set-tempo-repeat", "version": "1"}})
    rpc("notifications/initialized", {}, True)
    calls = []
    for i in range(count):
        tempo = a if i % 2 == 0 else b
        start = time.time()
        reply = rpc("tools/call", {"name": "logic_transport",
                                   "arguments": {"command": "set_tempo", "params": {"tempo": tempo}}})
        text = reply.get("result", {}).get("content", [{}])[0].get("text", "")
        try:
            body = json.loads(text)
        except ValueError:
            body = {"raw": text}
        calls.append({"tempo": tempo, "seconds": round(time.time() - start, 2), "response": body})
    proc.terminate()
    state_a = sum(1 for c in calls
                  if c["response"].get("state") == "A" and c["response"].get("via") == "slider")
    json.dump({"binary": binary, "calls": calls, "state_a": state_a, "count": count},
              open(out, "w"), indent=1)
    print(f"{state_a}/{count} State A via slider")
    return 0 if count > 0 and state_a == count else 1

if __name__ == "__main__":
    sys.exit(main())

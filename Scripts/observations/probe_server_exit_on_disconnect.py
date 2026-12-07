"""#1565: does the stdio server exit when its client goes away, and how fast?

Usage: python3 Scripts/observations/probe_server_exit_on_disconnect.py <binary> eof|parentkill|sighup|stdoutclose

Each mode spawns the server, sends initialize, waits for its result, then:
  eof          closes the server's stdin;
  parentkill   SIGKILLs the server's parent while this script still holds the stdin write end,
               so no EOF arrives (then closes that last writer and times the exit again);
  sighup       sends SIGHUP;
  stdoutclose  closes the read end of the server's stdout and sends tools/list.
It polls every 20 ms for up to 10 s and prints whether and when the process ended.
No tool call is made. The server starts its normal background poller, so an open Logic is read.
"""
import json, os, subprocess, sys, time, signal, select
binary, mode = sys.argv[1], sys.argv[2]
INIT = json.dumps({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"repro","version":"0"}}}) + "\n"
def alive(pid):
    try: os.kill(pid, 0); return True
    except ProcessLookupError: return False
def wait_gone(pid, limit):
    t0 = time.monotonic()
    while time.monotonic() - t0 < limit:
        if not alive(pid): return time.monotonic() - t0
        time.sleep(0.02)
    return None
def readline(fd, limit=20):
    buf=b""; t0=time.monotonic()
    while b"\n" not in buf and time.monotonic()-t0<limit:
        r,_,_=select.select([fd],[],[],0.5)
        if r:
            c=os.read(fd,65536)
            if not c: break
            buf+=c
    return buf
if mode == "eof":
    p = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    p.stdin.write(INIT.encode()); p.stdin.flush()
    got = readline(p.stdout.fileno())
    print("initialize reply:", b'"result"' in got)
    t0 = time.monotonic(); p.stdin.close()
    gone = None
    while time.monotonic()-t0 < 10:
        if p.poll() is not None: gone = time.monotonic()-t0; break
        time.sleep(0.02)
    print(f"eof: exited={gone is not None} seconds={gone if gone is None else round(gone,3)} status={p.returncode}")
    if p.poll() is None: p.kill(); p.wait()
elif mode == "parentkill":
    r, w = os.pipe(); outr, outw = os.pipe()
    os.set_inheritable(r, True); os.set_inheritable(outw, True)
    code = ("import subprocess,sys,time;"
            f"p=subprocess.Popen([{binary!r}],stdin={r},stdout={outw},stderr=subprocess.DEVNULL);"
            "print(p.pid,flush=True);time.sleep(3600)")
    parent = subprocess.Popen([sys.executable, "-c", code], stdout=subprocess.PIPE, pass_fds=(r, outw))
    os.close(r); os.close(outw)
    spid = int(parent.stdout.readline())
    os.write(w, INIT.encode())
    got = readline(outr)
    print("initialize reply:", b'"result"' in got, "server pid", spid)
    t0 = time.monotonic(); os.kill(parent.pid, signal.SIGKILL); parent.wait()
    gone = wait_gone(spid, 10)
    print(f"parentkill (stdin writer still open elsewhere): exited={gone is not None} seconds={gone if gone is None else round(gone,3)}")
    if gone is None:
        os.close(w); g2 = wait_gone(spid, 10)
        print(f"  after closing the last writer: exited={g2 is not None} seconds={g2 if g2 is None else round(g2,3)}")
        if g2 is None: os.kill(spid, signal.SIGKILL)
if mode in ("sighup", "stdoutclose"):
    p = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    p.stdin.write(INIT.encode()); p.stdin.flush()
    print("initialize reply:", b'"result"' in readline(p.stdout.fileno()))
    t0 = time.monotonic()
    if mode == "sighup":
        p.send_signal(signal.SIGHUP)
    else:
        p.stdout.close()
        p.stdin.write((json.dumps({"jsonrpc":"2.0","id":2,"method":"tools/list"})+"\n").encode()); p.stdin.flush()
    gone = None
    while time.monotonic()-t0 < 10:
        if p.poll() is not None: gone = time.monotonic()-t0; break
        time.sleep(0.02)
    rc = p.returncode
    print(f"{mode}: exited={gone is not None} seconds={gone if gone is None else round(gone,3)} returncode={rc} (negative = killed by that signal)")
    if p.poll() is None: p.kill(); p.wait()

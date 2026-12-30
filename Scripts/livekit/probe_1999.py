#!/usr/bin/env python3
"""Use an unstripped local debug binary. Trace only its own AX reads, never Logic's."""
from bisect import bisect_right
import ctypes
from pathlib import Path
import subprocess
import tempfile
import time
from unittest.mock import patch

from recipe_runner import Live, sha256
from probe_2000 import browser, pane, skip_tables
from probe_2001 import run


def uptime_ns():
    # Python 3.9's monotonic_ns subtracts a process-local origin on macOS.
    # Use Darwin CLOCK_UPTIME_RAW on both sides of the pipe.
    clock = ctypes.CDLL(None).clock_gettime_nsec_np
    clock.restype = ctypes.c_uint64
    return clock(8)


# Sampled stacks can miss the last request. Record both sides of the actual reads,
# including a timeout-straddling call. Only delay responses in the region search.
TRACE = r"""
#include <ApplicationServices/ApplicationServices.h>
#include <execinfo.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static struct { uintptr_t lo, hi; char kind; } ranges[16384];
static unsigned n;
static uintptr_t slide;
static _Atomic uint64_t serial;
static FILE *logfile;
static const char *slow;
__attribute__((constructor)) static void setup(void) {
    FILE *f = fopen(getenv("PROBE_RANGES"), "r");
    if (!f) return;
    unsigned image = 0;
    while (image < _dyld_image_count() && _dyld_get_image_header(image)->filetype != MH_EXECUTE) image++;
    if (image == _dyld_image_count()) { fclose(f); return; }
    slide = _dyld_get_image_vmaddr_slide(image);
    while (n < 16384 && fscanf(f, "%lx %lx %c", &ranges[n].lo, &ranges[n].hi, &ranges[n].kind) == 3) {
        ranges[n].lo += slide;
        ranges[n++].hi += slide;
    }
    fclose(f);
    fprintf(stderr, "AX trace image=%s slide=%lx ranges=%u first=%lx last=%lx\n",
            _dyld_get_image_name(image), slide, n, ranges[0].lo, n ? ranges[n-1].hi : 0);
    logfile = fopen(getenv("PROBE_LOG"), "a");
    slow = getenv("PROBE_SLOW");
}
static char kind(uint64_t id) {
    void *frames[64];
    int count = backtrace(frames, 64);
    if (atomic_load(&serial) % 256 == 0) {
        fprintf(stderr, "AX stack %llu", clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
        for (int i=1; i<count; i++) fprintf(stderr, " %lx", (uintptr_t)frames[i]-slide-1);
        fputc('\n',stderr);
    }
    char result = 'O';
    for (int i=1; i<count; i++) {
        uintptr_t pc = (uintptr_t)frames[i] - 1;
        unsigned l=0, h=n;
        while (l<h) {
            unsigned m=(l+h)/2;
            if (pc < ranges[m].lo) h=m;
            else if (pc >= ranges[m].hi) l=m+1;
            else {
                if (ranges[m].kind == 'P' || ranges[m].kind == 'C') return ranges[m].kind;
                if (ranges[m].kind == 'R' || result == 'O') result = ranges[m].kind;
                break;
            }
        }
    }
    if (result == 'O' && access(slow,F_OK)==0) {
        char line[1200];
        int len = snprintf(line, sizeof line, "AX other %llu", id);
        for (int i=1; i<count; i++)
            len += snprintf(line+len, sizeof line-len, " %lx", (uintptr_t)frames[i]-slide-1);
        fprintf(stderr, "%s\n", line);
    }
    return result;
}
#define NOW clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
#define READ(call) do { \
    if (!logfile) return call; \
    uint64_t id=++serial; char k=kind(id); \
    fprintf(logfile,"+ %llu %c %llu\n", id, k, NOW); fflush(logfile); \
    AXError status=call; \
    fprintf(logfile,"- %llu %c %llu\n", id, k, NOW); fflush(logfile); \
    if (k=='R' && access(slow,F_OK)==0) usleep(100000); \
    return status; \
} while(0)
static AXError one(AXUIElementRef e, CFStringRef a, CFTypeRef *v) {
    READ(AXUIElementCopyAttributeValue(e,a,v));
}
static AXError many(AXUIElementRef e, CFArrayRef a, AXCopyMultipleAttributeOptions o, CFArrayRef *v) {
    READ(AXUIElementCopyMultipleAttributeValues(e,a,o,v));
}
static AXError slice(AXUIElementRef e, CFStringRef a, CFIndex i, CFIndex count, CFArrayRef *v) {
    READ(AXUIElementCopyAttributeValues(e,a,i,count,v));
}
__attribute__((used,section("__DATA,__interpose")))
static const struct { const void *hook, *original; } hooks[] = {
    {one, AXUIElementCopyAttributeValue}, {many, AXUIElementCopyMultipleAttributeValues},
    {slice, AXUIElementCopyAttributeValues}
};
"""


def poller_root(symbol):
    # An async hop loses the StatePoller frame. These are the five AX
    # entry points it calls during these trials (StatePoller.swift:983, 1019,
    # 1118, 1130, 1255). Keep synchronous readTrackStates(from:) in the search.
    return ("logicpromcp11statepollerc" in symbol.lower()
            or symbol.startswith("_$s11LogicProMCP20AccessibilityChannelC21defaultGetProjectInfo7runtime")
            or symbol.startswith("_$s11LogicProMCP20AccessibilityChannelC15readTrackStates12stoppingWhen")
            or symbol.startswith("_$s11LogicProMCP20AccessibilityChannelC15readMixerStates12stoppingWhen")
            or symbol.startswith("_$s11LogicProMCP20AccessibilityChannelC17defaultGetMarkers7runtime")
            or symbol.startswith("_$s11LogicProMCP20AccessibilityChannelC24defaultGetTransportState7runtime"))


def other_stacks(lines, ids, symbols):
    addresses = sorted(symbols)
    stacks = {}
    for line in lines:
        if line.startswith("AX other "):
            _, _, seq, *pcs = line.split()
            if seq in ids:
                slots = (bisect_right(addresses, int(pc, 16)) - 1 for pc in pcs)
                stacks[seq] = [symbols[addresses[i]] for i in slots if 0 <= i < len(addresses)-1]
    return stacks


class Timed(Live):
    def start(self):
        self.log = self.out / "ax.tsv"
        self.slow = self.out / "delay"
        ranges = self.out / "ranges.txt"
        # Inspect the executable beside a script gate. Live.start still launches the supplied path.
        program = Path(self.binary)
        with program.open("rb") as stream:
            if stream.read(2) == b"#!":
                program = program.with_name(program.name + "-gated")
        digest = sha256(program)
        self.note(program=str(program), sha256=digest)
        symbols = subprocess.check_output(["nm", "-n", str(program)], text=True, timeout=30)
        entries = {}
        for line in symbols.splitlines():
            fields = line.split(maxsplit=2)
            if len(fields) == 3 and fields[1] in ("t", "T"):
                entries[int(fields[0], 16)] = fields[2]
        self.symbols = entries
        with ranges.open("w") as file:
            addresses = sorted(entries)
            for lo, hi in zip(addresses, addresses[1:]):
                name = entries[lo].lower()
                if poller_root(entries[lo]):
                    kind = "P"
                elif "cleanup" in name or "restore" in name:
                    kind = "C"
                elif "enumerateregionitems" in name or "trackcontent" in name or "defaultgetregions" in name:
                    kind = "R"
                elif any(word in name for word in ("trackheader", "descendant", "observedtrackstates", "deadlinesearch")):
                    kind = "S"
                else:
                    continue
                print(f"{lo:x} {hi:x} {kind}", file=file)
        if not 0 < len(ranges.read_text().splitlines()) < 16384:
            raise RuntimeError("need readable search symbols")
        with tempfile.TemporaryDirectory() as folder:
            lib = folder + "/reads.dylib"
            subprocess.run(["clang", "-dynamiclib", "-framework", "ApplicationServices", "-x", "c",
                            "-", "-o", lib], input=TRACE, text=True, check=True, timeout=40)
            launch = subprocess.Popen

            def traced(args, **kwargs):
                if args == [self.binary]:
                    env = kwargs["env"]
                    env.update(PROBE_RANGES=str(ranges), PROBE_LOG=str(self.log), PROBE_SLOW=str(self.slow))
                    if program == Path(self.binary):
                        env["DYLD_INSERT_LIBRARIES"] = lib
                    else:
                        # bash drops inherited DYLD variables on startup. Set it inside
                        # bash, then run the original gate including its holds-for check.
                        # $0 must remain the supplied path for the gate's sibling lookup.
                        env["PROBE_LIBRARY"] = lib
                        args = ["/bin/bash", "-c", 'export DYLD_INSERT_LIBRARIES="$PROBE_LIBRARY"; . "$0"',
                                str(Path(self.binary).absolute())]
                return launch(args, **kwargs)

            with patch.object(subprocess, "Popen", traced):
                super().start()
        if sha256(program) != digest:
            raise RuntimeError("server executable changed during symbol lookup or startup")
        if not self.log.exists():
            raise RuntimeError("AX timing unavailable on this binary")

    def receive(self, request, limit=90):
        answer = super().receive(request, limit)
        self.received = uptime_ns()
        return answer


def requests(lines, start):
    pending = {}
    calls = []
    for line in lines:
        event, seq, kind, ns = line.split()
        if event == "+":
            pending[seq] = kind, int(ns)
        else:
            original, began = pending.pop(seq)
            if event != "-" or kind != original or began > int(ns):
                raise RuntimeError("invalid AX trace")
            if began >= start:
                calls.append((kind, began, int(ns)))
    return calls, pending


def added_audio(it, before, after):
    positions = [i for i in range(len(after)) if after[:i]+after[i+1:] == before]
    if len(positions) != 1 or it.read_tracks_selected() != positions:
        return False
    index, = positions
    with it.mixer_for_read():
        mixer, = it.project_mixers(it.window())
        strips = [e for e in it.ax.children(mixer) if it.get(e, "AXRole") == "AXLayoutItem"]
        selected, = it.get(mixer, "AXSelectedChildren")
        if strips.index(selected) != index or it.strip(selected)["name"] != after[index]:
            return False
        tips = [it.get(c, "AXHelp") for c in it.ax.children(selected)]
        inputs = sum(it.L.matches(t, "inputSlotHelpKeyword") for t in tips)
        midi = sum(it.L.matches(t, "midiEffectSlotHelpKeyword") for t in tips)
        it.note(inserted=index, input_slots=inputs, midi_effect_slots=midi)
        return inputs > 0 and midi == 0


def five_audio(it):
    # The runner closes this private copy without saving.
    pane(it, "library", False)
    tracks = it.read_tracks()
    if len(tracks) != 4 or len(it.regions()) != 1:
        raise RuntimeError("unexpected R11 fixture")
    it.steps([{"regions": "first"}], {})
    if it.read_regions_selected() != 1:
        raise RuntimeError("fixture region not selected")
    it.call("edit.delete")
    if it.regions() or it.read_tracks() != tracks:
        raise RuntimeError("fixture region not removed")
    for index in (3, 2):
        it.call("tracks.delete", dict(index=index, expected_name=tracks[index]))
        if it.read_tracks() != tracks[:index]:
            raise RuntimeError("wrong remaining headers")
    for _ in range(3):
        before = it.read_tracks()
        it.call("tracks.create_audio")
        if not added_audio(it, before, it.read_tracks()):
            raise RuntimeError("fixture audio creation unverified")
    names = it.read_tracks()
    with it.mixer_for_read():
        mixer, = it.project_mixers(it.window())
        strips = [s for s in it.ax.children(mixer) if it.get(s, "AXRole") == "AXLayoutItem"]
        if len(names) != 5 or len(strips) < 5:
            raise RuntimeError("expected five tracks")
        for name, strip in zip(names, strips):
            tips = [it.get(c, "AXHelp") for c in it.ax.children(strip)]
            if (it.strip(strip)["name"] != name or not any(it.L.matches(t, "inputSlotHelpKeyword") for t in tips)
                    or any(it.L.matches(t, "midiEffectSlotHelpKeyword") for t in tips)):
                raise RuntimeError(f"unverified audio strip {name}")
    pane(it, "library", True)
    if it.read_region_names() or it.read_tracks() != names:
        raise RuntimeError("expected five empty tracks")


def populated(it):
    return it.read_library_visible() and len(it.get(browser(it)[2], "AXRows") or []) >= 200


def reporter_environment(environment):
    return (environment["version"] == "13.0.1"
            and environment["locale"].replace("_", "-").split("-")[0].lower() == "en")


def complete_empty(reply, headers):
    debug = reply.get("_debug") or {}
    return (len(headers) == 5 and reply.get("complete") is True and reply.get("scope") == "whole_arrangement"
            and debug.get("track_headers") == debug.get("track_headers_in_viewport") == len(headers)
            and reply.get("regions") == [] and reply.get("returned_count") == 0)


def measure(it, check):
    print("NOTE installed_logic", it.environment,
          "reporter environment" if reporter_environment(it.environment) else "diagnostic only", flush=True)
    skip_tables(it)
    pid = it.L.logic_pid()

    def trial(label, create=False, slow=False):
        opened = not label.startswith("closed_")
        if opened and not populated(it):
            raise RuntimeError("Browser not populated before " + label)
        before = it.read_tracks()
        regions = it.read_region_names()
        cpu = []
        if slow:
            it.slow.touch()
        start = uptime_ns()
        reply, refused = it.call("tracks.create_audio" if create else "project.get_regions")
        end = it.received
        stayed = not opened or populated(it)
        for _ in range(6):
            cpu.append(subprocess.check_output(["ps", "-p", str(pid), "-o", "%cpu="],
                                               timeout=3, text=True).strip())
            time.sleep(.5)
        after = it.read_tracks()
        calls, pending = requests(it.log.read_text().splitlines(), start)
        # A snapshot can split an entry/completion pair. Follow the exact
        # outstanding IDs, retaining every late search in the enlarged window.
        for _ in range(5):
            if not any(k != "P" for k, _ in pending.values()):
                break
            time.sleep(.1)
            calls, pending = requests(it.log.read_text().splitlines(), start)
        pending = {seq: pair for seq, pair in pending.items() if pair[0] != "P"}
        searches = [(a, b) for k, a, b in calls if k in "RS"]
        last = max((b for a, b in searches), default=None)
        elapsed = (end-start)/1e9
        evidence = dict(trial=label, reply_s=elapsed, start_ns=start, reply_ns=end, cpu_after=cpu,
                        headers=[before, after], unmatched=pending, searches=len(searches), last_search_ns=last,
                        last_search_minus_reply_ms=None if last is None else (last-end)/1e6,
                        late_searches=sum(a > end for a, b in searches),
                        cleanup_after=sum(k == "C" and a > end for k, a, b in calls),
                        poller_after=sum(k == "P" and a > end for k, a, b in calls),
                        other_after=sum(k == "O" and b > end for k, a, b in calls))
        if slow:
            it.slow.unlink()
            unknown = {seq for line in it.log.read_text().splitlines()
                       for event, seq, kind, ns in [line.split()]
                       if event == "-" and kind == "O" and int(ns) > end}
            unknown.update(seq for seq, (kind, _) in pending.items() if kind == "O")
            if unknown:
                stacks = other_stacks((it.out / "server.stderr").read_text().splitlines(), unknown, it.symbols)
                it.note(unknown_ids=sorted(unknown), stacks=stacks)
                print("UNKNOWN AX", {seq: [s[:90] for s in stack[-5:]] for seq, stack in stacks.items()}, flush=True)
        it.note(**evidence)
        print("TIMING", label, "reply_s", elapsed, "last_search_ns", last,
              "minus_reply_ms", evidence["last_search_minus_reply_ms"],
              "late", evidence["late_searches"], "poller_after", evidence["poller_after"], flush=True)
        if slow:
            ok = (before == after and 24 <= elapsed < 30 and reply.get("error") == "operation_timeout"
                  and last is not None and abs(last-end) < 1_000_000_000)
        elif create:
            ok = (len(after) == len(before)+1 and added_audio(it, before, after)
                  and not refused and reply.get("state") == "A" and elapsed < 25)
        else:
            ok = (before == after and not refused and elapsed < 25 and "regions" in reply
                  and type(reply.get("returned_count")) is int and reply["returned_count"] == len(regions)
                  and sorted(r["name"] for r in reply["regions"]) == sorted(regions) == sorted(it.read_region_names()))
        evidence["browser_preserved"] = stayed and (not opened or populated(it))
        ok = ok and evidence["browser_preserved"]
        if label.startswith("five_audio_"):
            ok = ok and len(before) == 5 and regions == [] and it.read_region_names() == []
            if not create:
                ok = ok and complete_empty(reply, before)
        check(label, ok, evidence)
        # An unclassified late read on the forced read-only timeout cannot prove quiescence.
        stopped = (any(k == ("R" if not create else "S") for k, _, _ in calls) and not pending and not evidence["late_searches"]
                   and last <= end and (not slow or not evidence["other_after"]))
        check(label + "_search_end", stopped, evidence)
        # Missing symbols cannot qualify timing. Still collect the functional
        # comparisons if all reads returned and no continuing search was seen.
        if not ok or pending or evidence["late_searches"] or (last and last > end):
            raise RuntimeError(f"stopped after {label}: {evidence}")
        if create:
            it.call("edit.undo")
            if it.read_tracks() != before:
                raise RuntimeError("undo did not restore original headers")

    for opened in (False, True):
        pane(it, "library", opened)
        if opened:
            table = browser(it)[2]
            rows = it.get(table, "AXRows")
            if not rows or len(rows) < 200:
                raise RuntimeError("Browser not populated")
            it.note(browser_rows=len(rows))
        for create in (False, True):
            pane(it, "library", opened)
            trial(("open_" if opened else "closed_") + ("create_audio" if create else "get_regions"), create)
    pane(it, "library", True)
    trial("timeout", slow=True)
    five_audio(it)
    trial("five_audio_get_regions")
    trial("five_audio_create_audio", create=True)


if __name__ == "__main__":
    labels = ("closed_get_regions", "closed_create_audio", "open_get_regions", "open_create_audio", "timeout",
              "five_audio_get_regions", "five_audio_create_audio")
    run(measure, *(point for label in labels for point in (label, label + "_search_end")), live=Timed)

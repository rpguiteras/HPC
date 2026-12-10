#!/usr/bin/env python3
###############################################################################
# pick_gpu_type.py -- choose a GPU type for Slurm's --gres, from live sinfo data.
#
# WHY THIS EXISTS
# ---------------
# marker needs only ~5 GB VRAM, so the GPU model does not matter -- only the queue
# wait does. The ideal request would be "any modern Hazel GPU". Slurm cannot
# express that. Two hard constraints from NCSU's GPU docs:
#   1. the GPU TYPE is MANDATORY -- an untyped `--gres=gpu:1` is REJECTED; and
#   2. types CANNOT be OR'd, and GPU model names are NOT valid --constraint
#      features either (only CPU/vendor/ISA features are).
# So exactly one type must be named at submit time.
#
# This script approximates "any of these types" -- widest pool, shortest wait --
# by working out which acceptable type has the most GPUs you could START on right now
# and printing that one. convert_pdf_marker.sh substitutes it into --gres.
#
# Nothing here is specific to marker: set MARKER_GPU_TYPES to the types YOUR program
# can use. "Lesson N" refers to the Lessons section of README_marker_hpc.md.
#
# CONTRACT: this script must NEVER block a submission. If sinfo is missing,
# errors, or reports nothing free, it warns on stderr and prints the FIRST
# acceptable type, exiting 0 either way. A stale-by-seconds
# choice is fine; a driver that refuses to submit is not.
#
# QOS FILTER
# ----------
# Before counting, it drops every type the lane's QOS forbids: a `gres/gpu:TYPE=0`
# in the QOS's MaxTRESPU (per user) or GrpTRES (all users) -- 0 means FORBIDDEN, not
# unlimited (Lesson 1). NCSU changes these without notice: on 2026-11-02
# short_gpu flipped from l40s=20/a100=h100=h200=0 to l40s=0/a100=h100=h200=2, and
# every l40s submit failed with QOSMaxGRESPerUser while sinfo showed 15 l40s free.
# Reading the limits live (sacctmgr) instead of trusting the driver's constants
# makes the next flip a non-event. If sacctmgr fails, the filter is skipped (warn).
#
# QOS HEADROOM
# ------------
# A free GPU in sinfo is not one we can start on. The QOS caps how many GPUs of each
# type may RUN at once: GrpTRES across ALL its users, MaxTRESPU per user, each per
# type and in total (`gres/gpu=N`). On 2026-12-08 short_gpu allowed 8 l40s in all
# (of ~88 on the nodes), 8 a10, 4 a30, 4 h200, 2 h100. Once 8 short_gpu l40s jobs are
# running, the next one waits however many l40s sinfo shows idle -- which is the
# likeliest reason for l40s waits of hours while a10 jobs started in seconds
# (Lesson 3). So each type is ranked by
#     usable = min(free on the nodes,
#                  GrpTRES limit   - GPUs in use under the QOS (all users),
#                  MaxTRESPU limit - GPUs running under the QOS (this user))
#              - GPUs of OUR OWN jobs already pending for that type
# for both the per-type and the total GPU limits. Ties go to the type with fewer of
# our jobs pending, then to preference order.
#
# Where each count comes from (Hazel sets PrivateData=jobs,usage,users, so `squeue`
# lists ONLY YOUR OWN jobs -- confirmed 2026-12-08):
#   - all users' usage: `scontrol show assoc_mgr flags=qos qos=QOS`, whose GrpTRES
#     line reads `gres/gpu:l40s=8(6)` = limit 8, 6 in use right now. Ordinary users
#     can read it. If it fails, our own running jobs stand in (a lower bound; warn).
#   - our running and pending jobs: `squeue -u USER -q QOS -o "%t %b"`.
# Subtracting our own PENDING jobs is what spreads a batch: a 25-PDF batch is
# submitted in ~30 s, before any job starts, so counting running jobs alone gave
# every pick the same room and the 2026-12-08 batch stacked 9 a10 / 8 l40s / 8 a30
# jobs against per-user caps of 4, with h200 room left unused. (The pending-job count
# was written after that batch and has not yet been exercised by another large one.)
# If squeue fails, our usage counts as 0 (warn) -- the limits and sinfo still cap.
#
# Environment:
#   MARKER_GPU_TYPES       comma-separated, preference order.  default: see DEFAULT_TYPES
#   MARKER_GPU_PARTITIONS  comma-separated, passed to sinfo -p. default: gpu,gpu_partners
#   MARKER_GPU_QOS         QOS whose limits filter the types.  default: none (no filter)
#   MARKER_GPU_RANKED      1 = print EVERY remaining type, one per line, most startable
#                          first, instead of just the best one.  default: unset
#
# convert_pdf_marker.sh ALWAYS sets the first three explicitly, scoped to the lane it
# picked, and sets MARKER_GPU_RANKED=1: it then asks `sbatch --test-only` about each
# type in turn and submits the first one the scheduler accepts. That catches what
# neither sinfo nor the QOS shows: on 2026-11-02 short_gpu allowed a100 and gpu26 sat
# idle with 4 a100s, yet every a100 request on gpu_partners was refused with
# "Requested node configuration is not available" (Lesson 3).
# The defaults below matter only when this script is run standalone.
#
# Usage (standalone, on a login node, for debugging):
#   python pick_gpu_type.py          # prints the chosen type on stdout, a table on stderr
###############################################################################

import getpass
import os
import re
import subprocess
import sys

DEFAULT_TYPES = "a10,l40s,h100,l40,a100,a30,h200"
DEFAULT_PARTITIONS = "gpu,gpu_partners"

# Only these node states are counted as placeable. `allocated` has no free GPUs by
# definition; down/drain/reserved/planned cannot take our job now. ANY trailing
# non-letter flag (`*` unresponsive, `~` powered down, `$` reserved, `#` powering
# up, `@` pending reboot, `-` seen in the wild on this cluster) disqualifies the
# node regardless of the base state. The flag set is matched open-endedly rather
# than as a fixed list, so an unfamiliar flag makes us SKIP the node (conservative:
# it can only undercount free GPUs, never send the job somewhere it cannot run).
PLACEABLE_STATES = {"idle", "mixed"}
_STATE = re.compile(r"^([a-z]+)(.*)$")

# `gpu:l40s:4(S:0-1)` / `gpu:l40s:2(IDX:0-1)` / `gpu:h100:4`. Untyped `gpu:4` does
# not match, which is what we want -- an untyped node cannot satisfy a typed --gres.
_GRES = re.compile(r"\bgpu:([A-Za-z0-9_]+):(\d+)")

# sinfo -O pads every field to the requested width, so the row can be sliced by
# column position. That is immune to values containing spaces; whitespace splitting
# is kept only as a fallback in case a future sinfo changes the padding behaviour.
FIELDS = (("StateLong", 30), ("Gres", 120), ("GresUsed", 120))


def _sinfo_rows(partitions):
    """Return [(state, gres, gres_used)] for every node in `partitions`, or None."""
    fmt = ",".join(f"{name}:{width}" for name, width in FIELDS)
    cmd = ["sinfo", "-N", "-h", "-p", partitions, "-O", fmt]
    try:
        out = subprocess.run(
            cmd, capture_output=True, text=True, timeout=30, check=True
        ).stdout
    except (OSError, subprocess.SubprocessError) as exc:
        print(f"[pick_gpu_type] WARNING: {' '.join(cmd)} failed: {exc}", file=sys.stderr)
        return None

    rows = []
    for line in out.splitlines():
        if not line.strip():
            continue
        cut, sliced = 0, []
        for _name, width in FIELDS:
            sliced.append(line[cut:cut + width].strip())
            cut += width
        # Fallback: a real `sinfo -O` pads every field, so the state slice is always
        # exactly one token. If it came back empty, or with embedded whitespace (which
        # means the line was SHORTER than the first field width and we just sliced the
        # whole row into it), the padding is not what we assumed -- split on whitespace
        # instead (these three fields never contain a space in practice).
        if len(sliced[0].split()) != 1:
            parts = line.split()
            sliced = (parts + ["", "", ""])[:3]
        rows.append(tuple(sliced))
    return rows


# `gres/gpu:l40s=4` (one type) and `gres/gpu=24` (all types together), as they appear
# in sacctmgr's TRES limits. The untyped form must not be preceded by anything but a
# comma or the start, so it never matches a typed entry.
_TRES_GPU = re.compile(r"gres/gpu:([A-Za-z0-9_]+)=(\d+)")
_TRES_GPU_ALL = re.compile(r"(?:^|,)gres/gpu=(\d+)")
ALL = "*"   # key for the all-types total in the dicts below


def _tres_gpus(text):
    """{type: n, ALL: n} from one TRES string; keys absent when not listed."""
    out = {t: int(n) for t, n in _TRES_GPU.findall(text)}
    total = _TRES_GPU_ALL.search(text)
    if total:
        out[ALL] = int(total.group(1))
    return out


def _qos_limits(qos):
    """Return (per_user, group) GPU limits of `qos` as _tres_gpus dicts, or None.

    A type missing from a dict is unlimited by that limit; 0 means FORBIDDEN.
    """
    cmd = ["sacctmgr", "-n", "-P", "show", "qos", qos, "format=MaxTRESPU,GrpTRES"]
    try:
        out = subprocess.run(
            cmd, capture_output=True, text=True, timeout=30, check=True
        ).stdout
    except (OSError, subprocess.SubprocessError) as exc:
        print(f"[pick_gpu_type] WARNING: {' '.join(cmd)} failed: {exc}", file=sys.stderr)
        return None
    line = next((ln for ln in out.splitlines() if ln.strip()), "")
    if not line:
        print(f"[pick_gpu_type] WARNING: sacctmgr knows no QOS '{qos}'.", file=sys.stderr)
        return None
    per_user, _, group = line.partition("|")
    return _tres_gpus(per_user), _tres_gpus(group)


# scontrol's assoc_mgr dump writes each TRES as `limit(used)`, limit `N` = none:
#   GrpTRES=cpu=N(98),...,gres/gpu=54(24),gres/gpu:a10=8(4),gres/gpu:h100=2(2),...
# GrpTRESMins= and GrpTRESRunMins= lines follow with the same shape; only the first
# `GrpTRES=` line (the QOS's own, not a per-user record) is the running usage.
_GRP_LINE = re.compile(r"^\s*GrpTRES=(\S+)", re.M)
_USED_GPU = re.compile(r"gres/gpu:([A-Za-z0-9_]+)=(?:\d+|N)\((\d+)\)")
_USED_GPU_ALL = re.compile(r"(?:^|,)gres/gpu=(?:\d+|N)\((\d+)\)")

# squeue %b (tres-per-node), e.g. `gres/gpu:l40s:1`, `gres:gpu:l40s:1`, `gres/gpu:h100`.
# The type must start with a letter, so an untyped `gres/gpu:1` is not read as type "1".
_PER_NODE_GPU = re.compile(r"\bgpu:([A-Za-z][A-Za-z0-9_]*)(?:[:=](\d+))?")


def _run(cmd):
    """stdout of `cmd`, or None (warned) if it cannot be run or exits non-zero."""
    try:
        return subprocess.run(
            cmd, capture_output=True, text=True, timeout=30, check=True
        ).stdout
    except (OSError, subprocess.SubprocessError) as exc:
        print(f"[pick_gpu_type] WARNING: {' '.join(cmd)} failed: {exc}", file=sys.stderr)
        return None


def _qos_group_used(qos):
    """GPUs in use under `qos` by ALL users, as {type: n, ALL: n}, or None.

    squeue cannot give this on Hazel (PrivateData=jobs hides other users' jobs), but
    the QOS's own usage counters in scontrol's assoc_mgr dump are readable.
    """
    out = _run(["scontrol", "show", "assoc_mgr", "flags=qos", f"qos={qos}"])
    if out is None:
        return None
    line = _GRP_LINE.search(out)
    if not line:
        print(f"[pick_gpu_type] WARNING: no GrpTRES line for QOS '{qos}' in "
              "scontrol's assoc_mgr output.", file=sys.stderr)
        return None
    used = {t: int(n) for t, n in _USED_GPU.findall(line.group(1))}
    total = _USED_GPU_ALL.search(line.group(1))
    if total:
        used[ALL] = int(total.group(1))
    return used


def _my_jobs(qos, user):
    """GPUs of `user`'s jobs under `qos`: (running, pending) {type: n, ALL: n}, or None."""
    if not user:
        return None
    out = _run(["squeue", "-h", "-u", user, "-q", qos, "-t", "RUNNING,PENDING",
                "-o", "%t %b"])
    if out is None:
        return None
    running, pending = {}, {}
    for line in out.splitlines():
        state, _, tres = line.strip().partition(" ")
        counts = running if state == "R" else pending if state == "PD" else None
        if counts is None:
            continue
        for gpu_type, n in _PER_NODE_GPU.findall(tres):
            n = int(n) if n else 1
            counts[gpu_type] = counts.get(gpu_type, 0) + n
            counts[ALL] = counts.get(ALL, 0) + n
    return running, pending


def _headroom(gpu_type, limits, group_used, mine_running, mine_pending):
    """(all-users room, my room) for `gpu_type`, None where uncapped.

    Each is limit - in use - OUR jobs already pending, over the per-type and the
    all-types limit, whichever is tighter. Our pending jobs will take those slots
    first, so a new job only gets what is left after them.
    """
    if limits is None:
        return None, None
    per_user, group = limits
    grp, me = [], []
    for key in (gpu_type, ALL):
        queued = mine_pending.get(key, 0)
        if key in group:
            grp.append(group[key] - group_used.get(key, 0) - queued)
        if key in per_user:
            me.append(per_user[key] - mine_running.get(key, 0) - queued)
    return (min(grp) if grp else None), (min(me) if me else None)


def _free_by_type(rows, wanted):
    """Sum free GPUs (configured minus used) per type over placeable nodes."""
    free = {t: 0 for t in wanted}
    for state, gres, gres_used in rows:
        matched = _STATE.match(state.lower())
        if not matched:
            continue
        base, flags = matched.group(1), matched.group(2)
        if flags or base not in PLACEABLE_STATES:
            continue
        used = {t: int(n) for t, n in _GRES.findall(gres_used)}
        for gpu_type, total in _GRES.findall(gres):
            if gpu_type in free:
                free[gpu_type] += max(0, int(total) - used.get(gpu_type, 0))
    return free


def main():
    wanted = [t.strip() for t in
              os.environ.get("MARKER_GPU_TYPES", DEFAULT_TYPES).split(",") if t.strip()]
    partitions = os.environ.get("MARKER_GPU_PARTITIONS", DEFAULT_PARTITIONS).strip()
    if not wanted:
        sys.exit("ERROR: MARKER_GPU_TYPES is empty -- nothing to choose from.")

    qos = os.environ.get("MARKER_GPU_QOS", "").strip()
    limits = None
    group_used, mine_running, mine_pending = {}, {}, {}
    if qos:
        limits = _qos_limits(qos)
        if limits is not None:
            forbidden = {t for d in limits for t, n in d.items() if n == 0 and t != ALL}
            try:
                user = os.environ.get("USER") or getpass.getuser()
            except Exception:  # no USER and no passwd entry: count nobody as "mine"
                user = ""
            mine = _my_jobs(qos, user)
            if mine is None:
                print("[pick_gpu_type] own QOS jobs unknown -- counting none.",
                      file=sys.stderr)
            else:
                mine_running, mine_pending = mine
            used = _qos_group_used(qos)
            if used is None:
                # Our own running jobs are part of the group's usage: a lower bound.
                print("[pick_gpu_type] all-users QOS usage unknown -- counting only "
                      "our own running jobs against the group limit.", file=sys.stderr)
                group_used = mine_running
            else:
                group_used = used
            dropped = [t for t in wanted if t in forbidden]
            if dropped:
                print(f"[pick_gpu_type] QOS {qos} forbids {','.join(dropped)} "
                      "(limit 0) -- skipping.", file=sys.stderr)
            allowed = [t for t in wanted if t not in forbidden]
            if allowed:
                wanted = allowed
            else:
                # Never block: submit anyway and let sbatch say why it is rejected.
                print(f"[pick_gpu_type] WARNING: QOS {qos} forbids EVERY candidate type; "
                      "sbatch will reject the job. Re-read `sqos -v`.", file=sys.stderr)

    fallback = wanted[0]
    ranked_mode = os.environ.get("MARKER_GPU_RANKED", "") == "1"
    rows = _sinfo_rows(partitions)
    if not rows:
        print(f"[pick_gpu_type] no sinfo data for partitions '{partitions}' -- "
              f"falling back to '{fallback}'.", file=sys.stderr)
        print("\n".join(wanted) if ranked_mode else fallback)
        return

    free = _free_by_type(rows, wanted)
    usable = {}
    # Both rooms are net of our own queued jobs; `free` is shown raw.
    print(f"[pick_gpu_type] {'type':<10} {'free':>4} {'all room':>8} {'my room':>7} "
          f"{'queued':>6} {'usable':>6}", file=sys.stderr)
    for gpu_type in wanted:
        queued = mine_pending.get(gpu_type, 0)
        grp_room, my_room = _headroom(gpu_type, limits, group_used,
                                      mine_running, mine_pending)
        caps = [free[gpu_type] - queued] + [r for r in (grp_room, my_room) if r is not None]
        usable[gpu_type] = max(0, min(caps))
        print(f"[pick_gpu_type] {gpu_type:<10} {free[gpu_type]:>4} "
              f"{'-' if grp_room is None else grp_room:>8} "
              f"{'-' if my_room is None else my_room:>7} {queued:>6} "
              f"{usable[gpu_type]:>6}", file=sys.stderr)

    # Most usable first; then fewest of OUR jobs already queued for that type (other
    # users' pending jobs are invisible under PrivateData); then preference order --
    # sorted() is stable and `wanted` is in preference order, so a full tie leaves
    # `fallback` first.
    ranked = sorted(wanted, key=lambda t: (-usable[t], mine_pending.get(t, 0)))
    if usable[ranked[0]] == 0:
        print(f"[pick_gpu_type] nothing startable right now -- '{ranked[0]}' has the "
              "fewest of our jobs queued (the job will simply wait).", file=sys.stderr)
    print("\n".join(ranked) if ranked_mode else ranked[0])


if __name__ == "__main__":
    main()

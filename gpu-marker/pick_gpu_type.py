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
# by asking sinfo which acceptable type has the most FREE GPUs right now and
# printing that one. convert_pdf_marker.sh substitutes it into --gres. (Under LSF a
# single `select[a || b || ...]` did this; see notes/lsf-legacy/marker-on-lsf.md.)
#
# It parses external tool output, which is exactly the fragile string handling
# README TRAP T3 says belongs in committed Python rather than in shell.
#
# CONTRACT: this script must NEVER block a submission. If sinfo is missing,
# errors, or reports nothing free, it warns on stderr and prints the FIRST
# acceptable type (the largest fleet), exiting 0 either way. A stale-by-seconds
# choice is fine; a driver that refuses to submit is not.
#
# Environment:
#   MARKER_GPU_TYPES       comma-separated, preference order.  default: see DEFAULT_TYPES
#   MARKER_GPU_PARTITIONS  comma-separated, passed to sinfo -p. default: gpu,gpu_partners
#
# convert_pdf_marker.sh ALWAYS sets both explicitly, scoped to the lane it picked,
# because the two GPU QOSes allow different hardware (`sqos -v`: short_gpu forbids
# h100/h200/a100, the gpu QOS forbids l40s/h200). The defaults below matter only
# when this script is run standalone for debugging.
#
# Usage (standalone, on a login node, for debugging):
#   python pick_gpu_type.py          # prints the chosen type on stdout, a table on stderr
###############################################################################

import os
import re
import subprocess
import sys

DEFAULT_TYPES = "l40s,h100,l40,a100,a30,a10"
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

    fallback = wanted[0]
    rows = _sinfo_rows(partitions)
    if not rows:
        print(f"[pick_gpu_type] no sinfo data for partitions '{partitions}' -- "
              f"falling back to '{fallback}'.", file=sys.stderr)
        print(fallback)
        return

    free = _free_by_type(rows, wanted)
    for gpu_type in wanted:
        print(f"[pick_gpu_type] {gpu_type:<10} {free[gpu_type]:>3} free", file=sys.stderr)

    # max() keeps the FIRST maximum, and `wanted` is in preference order, so ties
    # break toward the earlier (larger-fleet) type.
    best = max(wanted, key=lambda t: free[t])
    if free[best] == 0:
        print(f"[pick_gpu_type] nothing free right now -- falling back to '{fallback}' "
              "(the job will simply queue).", file=sys.stderr)
        best = fallback
    print(best)


if __name__ == "__main__":
    main()

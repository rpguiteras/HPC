#!/bin/bash
###############################################################################
# check_gpu_limits.sh  --  show the Slurm limits that decide whether a marker job
#                          can be submitted, and which GPU type it would get.
#
# Usage (run on a LOGIN node; read-only, submits nothing unless --test):
#     bash check_gpu_limits.sh [--test]
#
#   --test   also run `sbatch --test-only` once per (lane, candidate GPU type), with
#            run_marker.sh's #SBATCH request (4 CPUs, 16G -- the driver's smallest;
#            it asks for more memory on long PDFs). This asks the controller
#            whether the job WOULD be accepted, without queuing anything. Slower
#            (one RPC per type), so it is opt-in. (The driver itself runs the
#            same test on its ranked candidates before every submit.)
#
# WHY THIS EXISTS (README_marker_hpc.md, Lessons 1 to 3)
# ------------------------------------------------------
# NCSU changes the GPU QOS limits without notice. On 2026-11-02 short_gpu flipped
# l40s from 20 to 0, and every l40s submit failed with
#     sbatch: error: QOSMaxGRESPerUser
# although sinfo showed 15 l40s free and the user had nothing running. This script
# puts everything needed to diagnose that kind of failure on one screen:
#   1. your associations  -- which account(s) may use which QOS;
#   2. each lane's QOS    -- flags, wall cap, and the per-GPU-type limits, with
#                            0 marked FORBIDDEN (0 means forbidden, NOT unlimited),
#                            plus how many GPUs ALL users hold under it right now;
#   3. free GPUs + choice -- pick_gpu_type.py run exactly as the driver runs it;
#   4. your GPU jobs      -- what you already hold against the per-user limits;
#   5. (--test) a test-only submit per candidate type.
#
# The lane definitions and candidate type lists are read from convert_pdf_marker.sh
# in this folder, so this script cannot drift from what the driver actually does.
# The same MARKER_SHORT_GPU_TYPES / MARKER_GENERAL_GPU_TYPES / MARKER_ACCOUNT
# environment overrides apply. To use it for another program, edit the LANES array and
# the type lists; only --test needs run_marker.sh.
###############################################################################

set -uo pipefail

TEST=0
case "${1:-}" in
    --test) TEST=1 ;;
    "") ;;
    -h|--help) sed -n '2,35p' "$0"; exit 0 ;;
    *) echo "Usage: bash check_gpu_limits.sh [--test]" >&2; exit 2 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRIVER="$SCRIPT_DIR/convert_pdf_marker.sh"
PICKER="$SCRIPT_DIR/pick_gpu_type.py"

for cmd in sacctmgr sinfo squeue sbatch; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: '$cmd' not found -- run this on a Hazel login node." >&2; exit 1; }
done

# Pull a default list out of the driver: SHORT_GPU_TYPES="${MARKER_SHORT_GPU_TYPES:-a,b,c}"
driver_default() {
    [ -f "$DRIVER" ] && sed -n 's/^'"$1"'="${[A-Z_]*:-\(.*\)}"$/\1/p' "$DRIVER" | head -n 1
}
SHORT_DEFAULT="$(driver_default SHORT_GPU_TYPES)"
GENERAL_DEFAULT="$(driver_default GENERAL_GPU_TYPES)"
if [ -z "$SHORT_DEFAULT" ] || [ -z "$GENERAL_DEFAULT" ]; then
    echo "WARNING: could not read the candidate lists from $DRIVER; using built-in copies." >&2
    SHORT_DEFAULT="${SHORT_DEFAULT:-a10,a100,h200,h100,l40s,a30}"
    GENERAL_DEFAULT="${GENERAL_DEFAULT:-h100,l40,a100,a30,l40s,h200}"
fi
SHORT_GPU_TYPES="${MARKER_SHORT_GPU_TYPES:-$SHORT_DEFAULT}"
GENERAL_GPU_TYPES="${MARKER_GENERAL_GPU_TYPES:-$GENERAL_DEFAULT}"
ACCOUNT="${MARKER_ACCOUNT:-${USER}_gpu}"

# lane label | partition | qos | candidate types  (same as the driver's lane block)
LANES=(
    "short|gpu_partners|short_gpu|$SHORT_GPU_TYPES"
    "general|gpu|gpu|$GENERAL_GPU_TYPES"
)

hr() { printf '\n=== %s %s\n' "$1" "$(printf '=%.0s' $(seq 1 $((70 - ${#1}))))"; }

echo "check_gpu_limits.sh  $(date '+%Y-%m-%d %H:%M:%S')  user=$USER  host=$(hostname -s)"

# --- 1. associations --------------------------------------------------------------
hr "1. Your associations (account -> allowed QOS)"
sacctmgr -n -P show assoc user="$USER" format=Account,Partition,QOS,DefaultQOS 2>&1 |
    awk -F'|' 'BEGIN { printf "%-20s %-14s %-40s %s\n", "ACCOUNT", "PARTITION", "QOS", "DEFAULT_QOS" }
               { printf "%-20s %-14s %-40s %s\n", $1, ($2 == "" ? "(any)" : $2), $3, $4 }'
echo "marker submits with --account=$ACCOUNT; that row must list short_gpu and gpu."

# --- 2. QOS limits ------------------------------------------------------------------
for lane in "${LANES[@]}"; do
    IFS='|' read -r label part qos types <<< "$lane"
    hr "2. QOS $qos  ($label lane, partition $part)"
    row="$(sacctmgr -n -P show qos "$qos" format=Flags,MaxWall,MaxJobsPU,MaxSubmitPU,MaxTRESPU,GrpTRES 2>&1)"
    if [ -z "$row" ]; then
        echo "  sacctmgr knows no QOS '$qos'."
        continue
    fi
    IFS='|' read -r flags maxwall maxjobs maxsubmit maxtrespu grptres <<< "$row"
    echo "  Flags:       ${flags:-(none)}"
    echo "  MaxWall:     ${maxwall:-(none)}    MaxJobsPU: ${maxjobs:-(none)}    MaxSubmitPU: ${maxsubmit:-(none)}"
    echo "  MaxTRESPU:   ${maxtrespu:-(none)}"
    echo "  GrpTRES:     ${grptres:-(none)}"
    echo
    # Per-type table: every type named in either limit, plus marker's candidates.
    # Unlisted = no type-specific limit (only the overall gres/gpu cap applies).
    awk -v pu="$maxtrespu" -v grp="$grptres" -v cand="$types" '
        function parse(s, arr,   n, i, kv, parts) {
            n = split(s, parts, ",")
            for (i = 1; i <= n; i++) {
                if (parts[i] ~ /^gres\/gpu(:[A-Za-z0-9_]+)?=/) {
                    split(parts[i], kv, "=")
                    t = kv[1]; sub(/^gres\/gpu:?/, "", t); if (t == "") t = "(any gpu)"
                    arr[t] = kv[2]; seen[t] = 1
                }
            }
        }
        BEGIN {
            parse(pu, PU); parse(grp, GRP)
            nc = split(cand, c, ","); for (i = 1; i <= nc; i++) { iscand[c[i]] = 1; seen[c[i]] = 1 }
            printf "  %-14s %-10s %-10s %-10s %s\n", "GPU TYPE", "PER USER", "ALL USERS", "MARKER?", "VERDICT"
            for (t in seen) {
                u = (t in PU) ? PU[t] : "-"; g = (t in GRP) ? GRP[t] : "-"
                v = (u == "0" || g == "0") ? "FORBIDDEN (limit 0)" : ((u == "-" && g == "-") ? "no type limit" : "allowed")
                printf "  %-14s %-10s %-10s %-10s %s\n", t, u, g, (t in iscand ? "candidate" : ""), v
            }
        }' | { IFS= read -r header; echo "$header"; sort; }
    # Live usage by ALL users. squeue cannot show it (Hazel's PrivateData=jobs hides
    # other users' jobs); scontrol's assoc_mgr dump can, as limit(in use). This is
    # where a QOSGrpGRES wait comes from, and pick_gpu_type.py reads the same line.
    used="$(scontrol show assoc_mgr flags=qos qos="$qos" 2>/dev/null |
        grep -m1 -E '^[[:space:]]*GrpTRES=' |
        grep -oE 'gres/gpu(:[A-Za-z0-9_]+)?=[0-9N]+\([0-9]+\)' | tr '\n' ' ')"
    echo
    echo "  In use now, all users -- limit(in use), from scontrol assoc_mgr:"
    echo "    ${used:-(unavailable)}"
done

# --- 3. what the driver would pick --------------------------------------------------
PY="$(command -v python3 || command -v python || true)"
for lane in "${LANES[@]}"; do
    IFS='|' read -r label part qos types <<< "$lane"
    hr "3. Free GPUs now + the driver's pick ($label lane)"
    if [ -z "$PY" ] || [ ! -f "$PICKER" ]; then
        echo "  skipped: needs python3 and $PICKER"
        continue
    fi
    # Exactly the driver's call (pick_gpu_type.py is stdlib-only, so any python3 works).
    # Its stdout is the choice; its stderr is the free-GPU table, shown indented.
    errf="$(mktemp)"
    pick="$(MARKER_GPU_PARTITIONS="$part" MARKER_GPU_TYPES="$types" MARKER_GPU_QOS="$qos" \
        "$PY" "$PICKER" 2>"$errf")"
    sed 's/^/  /' "$errf"; rm -f "$errf"
    echo "  => driver would request --gres=gpu:${pick:-?}:1 on --partition=$part --qos=$qos"
done

# --- 4. your GPU jobs ----------------------------------------------------------------
hr "4. Your jobs in the GPU QOSes (count against the per-user limits; squeue shows only yours)"
squeue -u "$USER" -h -o '%.10i %.13P %.10q %.9T %.25b %.10M %r' 2>&1 |
    awk 'BEGIN { printf "%10s %13s %10s %9s %25s %10s %s\n", "JOBID", "PARTITION", "QOS", "STATE", "GRES", "TIME", "REASON" }
         $3 ~ /gpu/ { print; n++ }
         END { if (!n) print "  (none -- so a QOSMaxGRESPerUser rejection means the type itself is at 0)" }'

# --- 5. optional test-only submits --------------------------------------------------
if [ "$TEST" = "1" ]; then
    for lane in "${LANES[@]}"; do
        IFS='|' read -r label part qos types <<< "$lane"
        hr "5. sbatch --test-only per candidate type ($label lane)"
        IFS=',' read -ra tlist <<< "$types"
        for t in "${tlist[@]}"; do
            # Test the REAL job: run_marker.sh itself, so its #SBATCH sizes (4 CPUs,
            # 16G, 1 node) are part of the request, as the driver submits a short PDF.
            # A 1-CPU/1G --wrap probe is not the same request and can pass where the
            # real one fails.
            out="$(sbatch --test-only --partition="$part" --qos="$qos" --account="$ACCOUNT" \
                --gres="gpu:$t:1" --time=00:10:00 "$SCRIPT_DIR/run_marker.sh" 2>&1 || true)"
            # Only "Job N to start at ..." is acceptance. A refusal may say "error:"
            # or "allocation failure:" (the 2026-11-02 a100 case), so match success.
            if printf '%s' "$out" | grep -q 'to start at'; then
                printf '  %-12s ok        %s\n' "$t" "$(printf '%s' "$out" | head -n 1)"
            else
                printf '  %-12s REJECTED  %s\n' "$t" "$(printf '%s' "$out" | head -n 1)"
            fi
        done
    done
else
    echo
    echo "(add --test to also ask sbatch --test-only about every candidate type)"
fi

#!/bin/bash
###############################################################################
# convert_pdf_marker.sh  --  submit marker conversions of one or more pdfs on Hazel (Slurm)
#
# Usage (run on a LOGIN node):
#     bash convert_pdf_marker.sh [--dry-run] [--gpu TYPE]
#                                [--no-force-ocr] [--paginate | --page-comments]
#                                [--no-seff] [--marker-args "<flags>"]
#                                [--output STEM] [--pages N-M] PDF [PDF ...]
#
#   --paginate        keep marker's native page separator ({N} + 48 dashes; N is the
#                     0-based page id of the converted range).
#   --page-comments   rewrite it to <!-- page NN -->, NN = the page number PRINTED on
#                     the page (PDF /PageLabels, else numbers found in the page's
#                     header/footer text), falling back to the original PDF page
#                     number. Implies --paginate. See pdf_page_labels.py.
#   --no-seff         skip the follow-up accounting job. By default a tiny second job
#                     (--dependency=afterany:<jobid>) runs `sacct` (+ `seff`, where
#                     installed) once the marker job ENDS -- success, failure, or
#                     timeout -- and writes it to <stem>_marker_artifacts/<jobid>.seff
#                     (peak memory = MaxRSS, CPU, wall).
#
#   Each PDF argument may be a path, a name WITHOUT the .pdf extension (paper ->
#   paper.pdf, after checking it exists), or a glob ('*.pdf', 'smith*' -- quote it
#   or let the shell expand it). One independent job is submitted per matching PDF,
#   1 second apart; one failure does not stop the rest, and a summary is printed.
#   With several matches --output STEM becomes a PREFIX (STEM_<pdfstem>_marker.md);
#   with one match it is the exact stem. --pages/--gpu/--marker-args apply to every
#   PDF. MARKER_MAX_BATCH (default 25) caps how many jobs one call may submit.
#
#   --force_ocr is ON BY DEFAULT (best inline-math LaTeX + cleanest prose in our
#   tests on economics papers). Use --no-force-ocr for text-layer extraction (e.g.
#   papers whose value is in code listings, which force_ocr can drop).
#
#   This is an EXAMPLE to adapt, not a supported tool. "Lesson N" in the comments
#   refers to the Lessons section of README_marker_hpc.md, which also lists what to
#   change before you use it.
#
# What it does, in order:
#   1. validates the argument (one .pdf that exists) and resolves it to an
#      ABSOLUTE path (the job runs from $SLURM_SUBMIT_DIR, so a relative path
#      would not resolve on the compute node);
#   2. counts the PDF's pages with pypdfium2 (guaranteed present in env_marker312)
#      on the login node;
#   3. turns the page count into a GENEROUS wall-time estimate and memory request
#      (both measured; see the constants below) and picks the lane: the 2-hour
#      short lane if the estimate is <= 120 min, the general one otherwise;
#   4. asks pick_gpu_type.py which acceptable GPU type has the most GPUs we could
#      start on right now -- free on the nodes AND unused under the lane QOS's
#      per-type caps (Slurm demands ONE named type in --gres and cannot OR them);
#   5. exports PDF_FILE (+ the optional contract vars) and submits, passing the
#      computed sizing on the COMMAND LINE, which overrides the in-script
#      #SBATCH fallback directives.
#
# Outputs land NEXT TO THE PDF (not in a fixed mds/ folder):
#   <stem>_marker.md            final (marker has no cleanup step, so = a copy of raw)
#   <stem>_marker_artifacts/    raw md, extracted figures (links rewritten to point
#                               here), and the Slurm .out/.err logs
#
# --dry-run prints the page count / minutes / lane / GPU type / submit line and
# exits WITHOUT submitting, so the heuristic can be checked without burning GPU time.
###############################################################################

set -euo pipefail

# ----------------------------------------------------------------------------
# Wall-time heuristic. minutes = ceil(OVERHEAD_MIN + RATE_MIN_PER_PAGE * pages).
#
# MEASURED on 229 completed jobs (2026-12-08; README, "How the requests were sized"):
# every job used at most 1/3.14 of this request; the tightest was a 27-page a10 job
# (7 min of 22). The criterion is >= 3x on the slowest GPU (a10), and of the
# candidates checked only (15, 0.20) also meets it, saving ~2 min on a typical job.
# The wait data show no sign that a shorter --time starts sooner, so this stays.
# OVERHEAD covers model load (20 s on h200 to 140 s on some l40s nodes) + IO.
# Re-measure for your own documents from the .seff files this driver leaves behind.
# ----------------------------------------------------------------------------
OVERHEAD_MIN=15
RATE_MIN_PER_PAGE=0.25

# Host-RAM request, whole GB:
#     mem = max(MEM_FLOOR_GB, ceil(MEM_SAFETY * (MEM_BASE_GB + MEM_GB_PER_PAGE * pages)))
# -> 16G up to 44 pages, 21G at 100, 30G at 200, 47G at 384, 102G at 1000.
# MEASURED (same 229 jobs): peak RSS ~ 4.7 GB + 0.032 GB/page, at most 18.2 GB (384
# pages); the base and slope here sit above every observed job, and the 2x on top
# leaves >= 2.25x headroom on all of them. Slurm OOM-KILLS at --mem (Lesson 4),
# hence the margin. Memory never limits which GPU we get (no QOS or partition
# caps it; every GPU node has >= 503 GB), but it IS billed: both GPU partitions'
# TRESBillingWeights charge Mem=0.25 per GB and CPU=1.0 per core toward fairshare,
# next to the GPU itself (a10=18, l40s=40, h200=120). Right-sizing is therefore a
# fairshare saving, not a scheduling one.
MEM_FLOOR_GB=16
MEM_BASE_GB=6
MEM_GB_PER_PAGE=0.045
MEM_SAFETY=2

# Cores. marker is one process that used at most 1.41 cores (median ~1.0) across
# all 229 jobs, including --force_ocr; 8 cores billed 8 units for ~7 idle ones.
CPUS_PER_TASK=4

# <= this -> the 2-hour short lane (gpu_partners/short_gpu); above it -> the general
# lane (gpu/gpu). Set it to 0 to disable the short lane entirely -- e.g. if
# gpu_partners ever turns out to be preemptable (as of
# 2026-08-27 it is NOT: `sqos -v` shows flags DenyOnLimit,OverPartQOS and no preempt
# or requeue flag). Env-overridable so the general lane can be exercised in a dry run
# without editing this file: MARKER_SHORT_CUTOFF_MIN=0 bash convert_pdf_marker.sh ...
SHORT_QUEUE_CUTOFF_MIN="${MARKER_SHORT_CUTOFF_MIN:-120}"

# Hard ceiling of the Slurm `gpu` QOS: MaxWall is 3 days (read with `sqos -v`).
# Refuse above it ourselves, with a message that says what to do, rather than letting
# sbatch reject it opaquely.
MAX_MINUTES=4320

# CANDIDATE --gres GPU types, per lane, in preference order (first = fallback). Each
# QOS allows DIFFERENT hardware, and NCSU changes which: on 2026-08-27 short_gpu
# allowed l40s and forbade a100/h100/h200; on 2026-11-02 it was the reverse
# (MaxTRESPU l40s=0, a100=h100=h200=2, a10=4), so every l40s submit failed with
# QOSMaxGRESPerUser. So these lists are deliberately WIDER than any one policy:
# pick_gpu_type.py reads the lane's QOS limits live (sacctmgr) and drops whatever is
# set to 0 before choosing (Lesson 1). The type is still picked only AFTER the
# lane. Deliberately excluded: old p100/gtx_1080/rtx_2080 cards, and rtx_6000_pro
# (Blackwell, sm_120 -- env_marker312's torch 2.7.1+cu118 has no kernels for it).
# marker has run on a10, a30, h100, h200 and l40s; a100 and l40 are supported by the
# same torch build but not yet tried. Override either list from the environment.
SHORT_GPU_TYPES="${MARKER_SHORT_GPU_TYPES:-a10,a100,h200,h100,l40s,a30}"
GENERAL_GPU_TYPES="${MARKER_GENERAL_GPU_TYPES:-h100,l40,a100,a30,l40s,h200}"

# The gpu / short_gpu QOSes are reachable ONLY through the GPU account (`sqos -v`
# associations: account=<user>_gpu). A user whose DEFAULT account is the CPU one
# would otherwise get "Invalid qos specification", so name it explicitly.
SLURM_ACCOUNT_NAME="${MARKER_ACCOUNT:-${USER}_gpu}"

ENV_NAME="env_marker312"

# ----------------------------------------------------------------------------
# Arg parsing: optional flags, then exactly one pdf.
#   --gpu TYPE               pin the --gres GPU type (l40s|h100|h200|a100|...)
#                            instead of probing sinfo.
#   --marker-args "<flags>"  forward extra flags VERBATIM to marker_single in the
#                            job (e.g. --marker-args "--redo_inline_math"). Quote the
#                            whole string; multiple space-separated flags are fine.
# ----------------------------------------------------------------------------
DRYRUN="${DRYRUN:-0}"
GPU_TYPE_OVERRIDE=""
# force_ocr is the DEFAULT extraction mode (a net win for inline math + clean prose
# in our tests on economics papers). Turn it off per-run
# with --no-force-ocr (or FORCE_OCR=0 in the env) for papers whose value is in code
# listings, which force_ocr can drop. Any --marker-args flags are ADDED on top.
FORCE_OCR="${FORCE_OCR:-1}"
USER_MARKER_ARGS=""
OUTPUT_STEM=""
PAGE_RANGE=""
# Page markers, both OFF by default. --paginate keeps marker's native separator
# (--paginate_output: "\n\n{PAGE_NUMBER}" + 48 dashes). --page-comments additionally
# rewrites it to <!-- page NN --> in marker_postprocess.py (NN = printed page number,
# else PDF page order); it implies --paginate, so giving both means --page-comments.
PAGINATE=0
PAGE_COMMENTS=0
# Follow-up `seff` accounting job, ON by default; --no-seff (or MARKER_SEFF=0) skips it.
SEFF="${MARKER_SEFF:-1}"
USAGE='usage: bash convert_pdf_marker.sh [--dry-run] [--gpu TYPE] [--no-force-ocr] [--paginate | --page-comments] [--no-seff] [--marker-args "<flags>"] [--output STEM] [--pages N-M] PDF [PDF ...]   (PDF = path, name without .pdf, or glob)'
while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run) DRYRUN=1; shift ;;
        --gpu)
            if [ "$#" -lt 2 ]; then
                echo "ERROR: --gpu needs a type, e.g. --gpu h100." >&2
                exit 2
            fi
            GPU_TYPE_OVERRIDE="$2"; shift 2 ;;
        --gpu=*) GPU_TYPE_OVERRIDE="${1#--gpu=}"; shift ;;
        --force-ocr) FORCE_OCR=1; shift ;;
        --no-force-ocr) FORCE_OCR=0; shift ;;
        --paginate) PAGINATE=1; shift ;;
        --page-comments) PAGINATE=1; PAGE_COMMENTS=1; shift ;;
        --no-seff) SEFF=0; shift ;;
        --marker-args)
            if [ "$#" -lt 2 ]; then
                echo "ERROR: --marker-args needs a quoted value, e.g. --marker-args \"--redo_inline_math\"." >&2
                exit 2
            fi
            USER_MARKER_ARGS="$2"; shift 2 ;;
        --marker-args=*) USER_MARKER_ARGS="${1#--marker-args=}"; shift ;;
        --output)   OUTPUT_STEM="$2"; shift 2 ;;
        --output=*) OUTPUT_STEM="${1#--output=}"; shift ;;
        --pages)    PAGE_RANGE="$2"; shift 2 ;;
        --pages=*)  PAGE_RANGE="${1#--pages=}"; shift ;;
        --) shift; break ;;
        -*) echo "ERROR: unknown option '$1'." >&2; echo "$USAGE" >&2; exit 2 ;;
        *) break ;;
    esac
done
if [ "$#" -lt 1 ]; then
    echo "$USAGE" >&2
    exit 2
fi

# Compose the flags actually sent to marker_single: --force_ocr (default on) first,
# then any user --marker-args. This is what gets exported as MARKER_EXTRA_ARGS.
if [ "$FORCE_OCR" = "1" ]; then
    MARKER_EXTRA_ARGS="--force_ocr${USER_MARKER_ARGS:+ $USER_MARKER_ARGS}"
else
    MARKER_EXTRA_ARGS="$USER_MARKER_ARGS"
fi
# --paginate / --page-comments -> marker's --paginate_output (unless already passed
# through --marker-args).
if [ "$PAGINATE" = "1" ]; then
    case " $MARKER_EXTRA_ARGS " in
        *" --paginate_output "*) ;;
        *) MARKER_EXTRA_ARGS="${MARKER_EXTRA_ARGS:+$MARKER_EXTRA_ARGS }--paginate_output" ;;
    esac
fi

# ----------------------------------------------------------------------------
# Resolve the PDF arguments into a list of absolute paths.
#   * a name without .pdf gets .pdf (or .PDF) appended, and the file must exist
#     (tried BEFORE the bare name, which may be a directory or unrelated file);
#   * a glob is expanded here (compgen -G), keeping only .pdf/.PDF matches, so
#     'paper*' finds paper.pdf but not paper_marker.md or paper_marker_artifacts/;
#   * results are made absolute, de-duplicated, and sorted for a stable order.
# An argument that matches nothing is reported and counted as a failure, but does
# not stop the other arguments.
# ----------------------------------------------------------------------------
resolve_arg() {
    local a="$1" base f p
    base="${a%.pdf}"; base="${base%.PDF}"
    for p in "$base.pdf" "$base.PDF"; do
        case "$p" in
            *[\*\?\[]*)
                while IFS= read -r f; do
                    [ -f "$f" ] && echo "$f"
                done < <(compgen -G "$p" || true) ;;
            *) [ -f "$p" ] && echo "$p" ;;
        esac
    done
    return 0
}

PDF_LIST=()
MISSING=()
# A batch child receives ONE already-resolved absolute path and must NOT re-resolve it:
# 'a.PDF' would re-expand to both a.pdf and a.PDF (case-insensitive trial) and recurse.
if [ "${MARKER_BATCH_CHILD:-0}" = "1" ]; then
    PDF_LIST=("$1")
    set --
fi
for arg in "$@"; do
    found=0
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        PDF_LIST+=("$(readlink -f "$f")")
        found=1
    done < <(resolve_arg "$arg")
    if [ "$found" = "0" ]; then
        echo "ERROR: '$arg' matched no PDF (tried '${arg%.pdf}.pdf' / '.PDF' and as a glob)." >&2
        MISSING+=("$arg")
    fi
done
if [ "${#PDF_LIST[@]}" -eq 0 ]; then
    exit 1
fi
mapfile -t PDF_LIST < <(printf '%s\n' "${PDF_LIST[@]}" | LC_ALL=C sort -u)

# ----------------------------------------------------------------------------
# Batch mode: more than one PDF (or any unmatched argument). Re-invoke THIS script
# once per PDF, so every job gets a fresh set -e, exports, and cd, and the
# single-PDF body below stays the single source of truth. Flags are forwarded
# via an array so quoted values (--marker-args "a b") survive.
# ----------------------------------------------------------------------------
if [ "${#PDF_LIST[@]}" -gt 1 ] || [ "${#MISSING[@]}" -gt 0 ]; then
    NPDF="${#PDF_LIST[@]}"
    MAX_BATCH="${MARKER_MAX_BATCH:-25}"
    if [ "$NPDF" -gt "$MAX_BATCH" ]; then
        echo "ERROR: $NPDF PDFs matched, above the MARKER_MAX_BATCH cap of $MAX_BATCH; nothing submitted." >&2
        echo "       Narrow the pattern, or raise it: MARKER_MAX_BATCH=$NPDF bash $0 ..." >&2
        exit 1
    fi
    CHILD_FLAGS=()
    [ "$DRYRUN" = "1" ] && CHILD_FLAGS+=(--dry-run)
    [ -n "$GPU_TYPE_OVERRIDE" ] && CHILD_FLAGS+=(--gpu "$GPU_TYPE_OVERRIDE")
    if [ "$FORCE_OCR" = "1" ]; then CHILD_FLAGS+=(--force-ocr); else CHILD_FLAGS+=(--no-force-ocr); fi
    [ -n "$USER_MARKER_ARGS" ] && CHILD_FLAGS+=(--marker-args "$USER_MARKER_ARGS")
    if [ "$PAGE_COMMENTS" = "1" ]; then CHILD_FLAGS+=(--page-comments)
    elif [ "$PAGINATE" = "1" ]; then CHILD_FLAGS+=(--paginate); fi
    [ "$SEFF" = "1" ] || CHILD_FLAGS+=(--no-seff)
    [ -n "$PAGE_RANGE" ] && CHILD_FLAGS+=(--pages "$PAGE_RANGE")
    SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

    echo "Matched $NPDF PDF(s):"
    printf '  %s\n' "${PDF_LIST[@]}"
    SUMMARY=()
    NFAIL="${#MISSING[@]}"
    for m in ${MISSING[@]+"${MISSING[@]}"}; do SUMMARY+=("NOT FOUND   -          $m"); done
    TMPLOG="$(mktemp)"
    i=0
    for pdf in "${PDF_LIST[@]}"; do
        i=$((i + 1))
        OUT_FLAG=()
        if [ -n "$OUTPUT_STEM" ]; then
            if [ "$NPDF" -eq 1 ]; then
                OUT_FLAG=(--output "$OUTPUT_STEM")
            else
                OUT_FLAG=(--output "${OUTPUT_STEM}_$(basename "$pdf" .pdf)")
            fi
        fi
        echo
        echo "=== [$i/$NPDF] $pdf"
        rc=0
        MARKER_BATCH_CHILD=1 bash "$SELF" "${CHILD_FLAGS[@]}" ${OUT_FLAG[@]+"${OUT_FLAG[@]}"} "$pdf" 2>&1 | tee "$TMPLOG" || rc=$?
        jid="$(sed -n 's/^Submitted job //p' "$TMPLOG" | tail -1)"
        if [ "$rc" -eq 0 ]; then
            SUMMARY+=("$(printf '%-11s %-10s %s' ok "${jid:--}" "$pdf")")
        else
            NFAIL=$((NFAIL + 1))
            SUMMARY+=("$(printf '%-11s %-10s %s' "FAILED($rc)" - "$pdf")")
        fi
        # 1 s between submissions to avoid job conflicts (nothing submitted in a dry run).
        if [ "$i" -lt "$NPDF" ] && [ "$DRYRUN" != "1" ]; then
            sleep 1
        fi
    done
    rm -f "$TMPLOG"
    echo
    echo "=== summary: $((NPDF + ${#MISSING[@]} - NFAIL)) ok, $NFAIL failed"
    printf '  %s\n' "STATUS      JOB        PDF" "${SUMMARY[@]}"
    [ "$NFAIL" -eq 0 ]
    exit $?
fi

PDF_ARG="${PDF_LIST[0]}"
if [ ! -f "$PDF_ARG" ]; then
    echo "ERROR: '$PDF_ARG' is not a file." >&2
    exit 1
fi
case "$PDF_ARG" in
    *.pdf|*.PDF) ;;
    *) echo "ERROR: '$PDF_ARG' does not look like a .pdf." >&2; exit 1 ;;
esac

PDF_FILE="$(readlink -f "$PDF_ARG")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ -n "$OUTPUT_STEM" ]; then
    case "$OUTPUT_STEM" in
        */*) echo "ERROR: --output stem must not contain '/' (no path separators)." >&2; exit 2 ;;
    esac
fi

# Artifacts folder (next to the PDF): the job writes the raw md + figures here, and
# we point the Slurm .out/.err logs here too (via --output/--error on the sbatch
# line). These names are derived to MATCH what the job script computes, so the log
# path we pass is exactly the one the job uses.
# NOTE this derivation lives in TWO places -- here and run_marker.sh. Change the
# convention in one and you must change the other.
OUT_DIR="$(dirname "$PDF_FILE")"
PDF_STEM="$(basename "$PDF_FILE" .pdf)"
STEM="${OUTPUT_STEM:-$PDF_STEM}"
ART="$OUT_DIR/${STEM}_marker_artifacts"

# ----------------------------------------------------------------------------
# Count pages with the tool's env python -- called by ABSOLUTE PATH, NOT via
# `conda activate`. Activation is fragile when this driver is launched from inside
# an already-active conda env: HPC shells (and sbatch's --export=ALL) forward
# CONDA_PREFIX, so `conda activate <same prefix>` is a NO-OP that leaves `module load
# conda`'s BASE python first on PATH -- and base lacks pypdfium2, so every page count
# died with `ModuleNotFoundError: No module named 'pypdfium2'`. The env's interpreter
# needs no activation to import pypdfium2, so calling it directly is immune to
# whatever env happens to be active when the driver runs.
# ----------------------------------------------------------------------------
USRAPPS="/usr/local/usrapps/${GROUP}/${USER}"
ENV_PREFIX="${USRAPPS}/${ENV_NAME}"
ENV_PY="${ENV_PREFIX}/bin/python"
if [ ! -x "$ENV_PY" ]; then
    echo "ERROR: $ENV_PY not found -- run 'bash setup_marker.sh' on a login node first." >&2
    exit 1
fi

PAGES="$("$ENV_PY" -c 'import sys, pypdfium2 as p; print(len(p.PdfDocument(sys.argv[1])))' "$PDF_FILE")" || {
    echo "ERROR: could not count pages in $PDF_FILE (is it a valid PDF?)." >&2
    exit 1
}
if ! [ "$PAGES" -ge 1 ] 2>/dev/null; then
    echo "ERROR: page count came back as '$PAGES' -- aborting." >&2
    exit 1
fi

# ----------------------------------------------------------------------------
# --pages: validate range, extract subset PDF, scale page count for wall time.
# ----------------------------------------------------------------------------
SUBSET_PDF=""
PAGE_START=""
PAGE_END=""
if [ -n "$PAGE_RANGE" ]; then
    if echo "$PAGE_RANGE" | grep -qE '^[0-9]+-[0-9]+$'; then
        PAGE_START="${PAGE_RANGE%%-*}"
        PAGE_END="${PAGE_RANGE##*-}"
    elif echo "$PAGE_RANGE" | grep -qE '^[0-9]+$'; then
        PAGE_START="$PAGE_RANGE"
        PAGE_END="$PAGE_RANGE"
    else
        echo "ERROR: --pages '$PAGE_RANGE' is not valid (use N or N-M, e.g. 3 or 3-7)." >&2
        exit 2
    fi
    if ! [ "$PAGE_START" -ge 1 ] 2>/dev/null || ! [ "$PAGE_END" -ge "$PAGE_START" ] 2>/dev/null; then
        echo "ERROR: --pages '$PAGE_RANGE': values must be positive integers with start <= end." >&2
        exit 2
    fi
    if [ "$PAGE_END" -gt "$PAGES" ]; then
        echo "ERROR: --pages $PAGE_RANGE end ($PAGE_END) exceeds PDF page count ($PAGES)." >&2
        exit 1
    fi
    SUBSET_COUNT=$((PAGE_END - PAGE_START + 1))
    SUBSET_PDF="$ART/${STEM}_p${PAGE_START}_${PAGE_END}.pdf"
    echo "Extracting pages $PAGE_START-$PAGE_END ($SUBSET_COUNT of $PAGES) -> $(basename "$SUBSET_PDF") ..."
    mkdir -p "$ART"
    "$ENV_PY" -c "
import sys, pypdfium2 as p
src = p.PdfDocument(sys.argv[1])
dst = p.PdfDocument.new()
dst.import_pages(src, list(range(int(sys.argv[2])-1, int(sys.argv[3]))))
dst.save(sys.argv[4])
" "$PDF_FILE" "$PAGE_START" "$PAGE_END" "$SUBSET_PDF" || {
        echo "ERROR: failed to extract page subset from $PDF_FILE." >&2
        exit 1
    }
    PAGES="$SUBSET_COUNT"
fi

# ----------------------------------------------------------------------------
# Page count -> generous wall time (integer minutes, rounded UP) -> lane.
# ----------------------------------------------------------------------------
MINUTES="$(awk -v p="$PAGES" -v o="$OVERHEAD_MIN" -v r="$RATE_MIN_PER_PAGE" \
    'BEGIN{ m = o + r*p; mi = int(m); if (m > mi) mi++; print mi }')"
MEM_GB="$(awk -v p="$PAGES" -v f="$MEM_FLOOR_GB" -v b="$MEM_BASE_GB" \
    -v r="$MEM_GB_PER_PAGE" -v s="$MEM_SAFETY" \
    'BEGIN{ m = s*(b + r*p); mi = int(m); if (m > mi) mi++; if (mi < f) mi = f; print mi }')"
MEM="${MEM_GB}G"

if [ "$MINUTES" -gt "$MAX_MINUTES" ]; then
    echo "ERROR: estimated wall time ${MINUTES} min exceeds the ${MAX_MINUTES}-min (3-day) QOS ceiling." >&2
    echo "       Split the PDF with --pages N-M and convert it in chunks." >&2
    exit 1
fi

# The short lane is QOS short_gpu (2-hour cap) on the gpu_partners partition -- idle
# partner-owned GPUs, open to all users. The general lane is partition gpu + QOS gpu
# (3-day cap, verified). Partition and QOS must BOTH be named -- naming only one is a
# submit-time rejection, not a fallback.
if [ "$MINUTES" -le "$SHORT_QUEUE_CUTOFF_MIN" ]; then
    PARTITION="gpu_partners"
    QOS="short_gpu"
    GPU_TYPES="$SHORT_GPU_TYPES"
else
    PARTITION="gpu"
    QOS="gpu"
    GPU_TYPES="$GENERAL_GPU_TYPES"
fi
# Slurm wants HH:MM:SS; the seconds field is MANDATORY (Slurm reads "0:59" as MM:SS,
# i.e. 59 SECONDS -- Lesson 11). HH may exceed 24 -- that is valid.
WALL="$(printf '%02d:%02d:00' $((MINUTES / 60)) $((MINUTES % 60)))"
LANE="--partition=$PARTITION --qos=$QOS"

# ----------------------------------------------------------------------------
# Resolve the --gres GPU type.
#
# Slurm REQUIRES a type (an untyped `--gres=gpu:1` is rejected at NCSU) and CANNOT
# OR types, and GPU model names are not valid --constraint features either. marker
# needs only ~5 GB of VRAM and does not care which modern GPU it gets, so the widest
# eligible pool is best: pick_gpu_type.py approximates "any of these types" by naming
# whichever acceptable type has the most GPUs we could start on right now (free on
# the nodes and unused under the QOS caps). It is contractually
# incapable of blocking a submission: on any failure it warns on stderr and prints
# the first acceptable type, exit 0.
# ----------------------------------------------------------------------------
GPU_CHECK=""     # set below when sbatch --test-only has vetted the pick
GPU_REFUSED=""   # types sbatch --test-only refused, comma-separated
if [ -n "$GPU_TYPE_OVERRIDE" ]; then
    GPU_TYPE="$GPU_TYPE_OVERRIDE"
    # The two QOSes allow different hardware (see SHORT_GPU_TYPES above), so a
    # pinned type can be legal in one lane and rejected in the other. Warn rather
    # than refuse -- the QOS limits change without notice (check `sqos -v`).
    case ",$GPU_TYPES," in
        *",$GPU_TYPE,"*) ;;
        *) echo "WARNING: --gpu $GPU_TYPE is not in this lane's candidate types ($GPU_TYPES)." >&2
           echo "         Lane is --partition=$PARTITION --qos=$QOS; sbatch may reject it." >&2 ;;
    esac
else
    PICKER="$SCRIPT_DIR/pick_gpu_type.py"
    if [ ! -f "$PICKER" ]; then
        echo "ERROR: $PICKER not found -- it must sit next to convert_pdf_marker.sh." >&2
        echo "       Pass --gpu TYPE to submit without it." >&2
        exit 1
    fi
    # Scope the probe to THIS lane: a type that is free on the other
    # partition is useless here, and asking for it would be rejected. The QOS lets
    # the picker drop the types this lane's QOS currently sets to 0. RANKED=1 returns
    # every remaining type, most startable first, for the scheduler check below.
    RANKED="$(MARKER_GPU_PARTITIONS="$PARTITION" MARKER_GPU_TYPES="$GPU_TYPES" \
        MARKER_GPU_QOS="$QOS" MARKER_GPU_RANKED=1 "$ENV_PY" "$PICKER" || true)"
    GPU_TYPE="$(printf '%s\n' "$RANKED" | head -n 1)"
    if [ -z "$GPU_TYPE" ]; then
        echo "ERROR: pick_gpu_type.py returned nothing -- pass --gpu TYPE explicitly." >&2
        exit 1
    fi

    # Ask the SCHEDULER, not just sinfo and the QOS: `sbatch --test-only` with this
    # job's real request (the computed memory, cores, lane, wall time and type, on
    # run_marker.sh), and take the first type it accepts. On 2026-11-02 short_gpu allowed
    # a100 and gpu26 sat idle with 4 a100s, yet every a100 request on gpu_partners
    # was refused ("Requested node configuration is not available"), even at 1 CPU /
    # 4G -- nothing visible to us explained it (Lesson 3). Never
    # blocks: if no type is accepted, or sbatch is missing, the top-ranked type is
    # submitted anyway and sbatch's own error says why. A test-only is ~1 s and
    # queues nothing, so it also runs under --dry-run. MARKER_GPU_TEST=0 skips it.
    if [ "${MARKER_GPU_TEST:-1}" = "1" ] && command -v sbatch >/dev/null 2>&1; then
        for t in $RANKED; do
            out="$(sbatch --test-only --time="$WALL" --partition="$PARTITION" \
                --qos="$QOS" --account="$SLURM_ACCOUNT_NAME" --gres="gpu:${t}:1" \
                --mem="$MEM" --cpus-per-task="$CPUS_PER_TASK" \
                "$SCRIPT_DIR/run_marker.sh" 2>&1 || true)"   # a refusal exits 1; set -e
            # Accepted = "sbatch: Job N to start at <time> using ..."; anything else
            # ("allocation failure: ...", "error: ...") is a refusal.
            if printf '%s' "$out" | grep -q 'to start at'; then
                GPU_TYPE="$t"
                GPU_CHECK="accepted by sbatch --test-only, est. start $(printf '%s' "$out" | sed -n 's/.*to start at \([^ ]*\).*/\1/p' | head -n 1)"
                break
            fi
            echo "gpucheck: $t refused by sbatch --test-only: $(printf '%s' "$out" | head -n 1)" >&2
            GPU_REFUSED="${GPU_REFUSED:+$GPU_REFUSED,}$t"
        done
        if [ -z "$GPU_CHECK" ]; then
            GPU_TYPE="$(printf '%s\n' "$RANKED" | head -n 1)"
            GPU_CHECK="NO candidate accepted by sbatch --test-only -- submitting anyway"
            echo "WARNING: the scheduler refused every candidate type ($(echo $RANKED | tr ' ' ',')); run check_gpu_limits.sh." >&2
        fi
    fi
fi

echo "PDF:      $PDF_FILE"
if [ -n "$PAGE_RANGE" ]; then
    echo "pages:    $PAGES (pages $PAGE_START-$PAGE_END of full PDF)"
else
    echo "pages:    $PAGES"
fi
echo "output:   $OUT_DIR/${STEM}_marker.md"
echo "wall:     --time=$WALL  ($MINUTES min = ${OVERHEAD_MIN} + ${RATE_MIN_PER_PAGE}/page, rounded up)"
echo "mem/cpu:  --mem=$MEM --cpus-per-task=$CPUS_PER_TASK  (max(${MEM_FLOOR_GB}, ${MEM_SAFETY}*(${MEM_BASE_GB} + ${MEM_GB_PER_PAGE}/page)) GB, rounded up)"
echo "lane:     $LANE --account=$SLURM_ACCOUNT_NAME  (short lane cutoff ${SHORT_QUEUE_CUTOFF_MIN} min)"
if [ -n "$GPU_TYPE_OVERRIDE" ]; then
    echo "gpu:      --gres=gpu:${GPU_TYPE}:1  (pinned by --gpu)"
else
    # "most startable" is true only if the scheduler took the picker's first choice; after
    # a fall-through it took the first type it would ACCEPT (a less-free one).
    if [ -n "$GPU_REFUSED" ] && [ "${GPU_CHECK#accepted}" != "$GPU_CHECK" ]; then
        GPU_WHY="most startable type the scheduler accepts; refused: $GPU_REFUSED"
    else
        GPU_WHY="most startable now: free on the nodes and under the QOS caps"
    fi
    echo "gpu:      --gres=gpu:${GPU_TYPE}:1  ($GPU_WHY, per pick_gpu_type.py; candidates $GPU_TYPES, minus any QOS $QOS sets to 0)"
    if [ -n "$GPU_CHECK" ]; then echo "          ${GPU_CHECK}"; fi
fi
echo "marker:   marker_single ... --output_format markdown ${MARKER_EXTRA_ARGS:-(no extra args)}"
if [ "$PAGE_COMMENTS" = "1" ]; then
    echo "pagemark: <!-- page NN --> comments (printed page number, else PDF page order)"
elif [ "$PAGINATE" = "1" ]; then
    echo "pagemark: marker's native page separator (--paginate_output)"
fi
if [ "$SEFF" = "1" ]; then
    echo "logs:     $ART/<jobid>.{out,err,seff}  (.seff from a follow-up afterany job; --no-seff skips it)"
else
    echo "logs:     $ART/<jobid>.{out,err}  (--no-seff: no follow-up accounting job)"
fi
echo "submit:   sbatch --parsable --export=ALL --output $ART/%j.out --error $ART/%j.err --time $WALL $LANE --account $SLURM_ACCOUNT_NAME --gres gpu:${GPU_TYPE}:1 --mem $MEM --cpus-per-task $CPUS_PER_TASK $SCRIPT_DIR/run_marker.sh   [PDF_FILE=$PDF_FILE, MARKER_EXTRA_ARGS=$MARKER_EXTRA_ARGS]"

# force_ocr is the default. It fits the wall-time budget above (all 229 measured jobs
# used it). Its trade-off is content, not time: it can drop code listings and garble
# footnote markers.
if [ "$FORCE_OCR" = "1" ]; then
    echo "NOTE:     --force_ocr is ON (default): inline math -> LaTeX + no page-anchor clutter,"
    echo "          but it can DROP code listings -- pass --no-force-ocr for code-heavy papers."
else
    echo "NOTE:     --force_ocr is OFF (--no-force-ocr): text-layer extraction; inline math"
    echo "          stays italic Unicode and page-anchor/citation links will be present."
fi

if ! command -v sbatch >/dev/null 2>&1; then
    if [ "$DRYRUN" = "1" ]; then
        echo "WARNING:  sbatch is not on PATH here -- a real submit would fail. Are you on a Slurm login node?" >&2
    else
        echo "ERROR: sbatch is not on PATH -- this does not look like a Slurm submit host." >&2
        exit 1
    fi
fi

if [ "$DRYRUN" = "1" ]; then
    echo "(dry-run: not submitting)"
    exit 0
fi

# ----------------------------------------------------------------------------
# Submit. cd into the script dir so $SLURM_SUBMIT_DIR resolves to where run_marker.sh
# and marker_postprocess.py live (the job reads them from there). The PDF is passed
# by absolute path; --output/--error send the Slurm logs into the artifacts folder
# ($ART), which we create first -- sbatch does not create that directory itself.
#
# Submission is ASYNCHRONOUS (Lesson 10): sbatch returns as soon as the job is
# QUEUED, which is why the raw->final cleanup is the JOB's last step and not
# something this driver can do.
# ----------------------------------------------------------------------------
export PDF_FILE MARKER_EXTRA_ARGS
[ -n "$OUTPUT_STEM" ] && export OUTPUT_STEM
[ -n "$SUBSET_PDF" ]  && export SUBSET_PDF
cd "$SCRIPT_DIR"
mkdir -p "$ART"

# --page-comments: build the page-label sidecar from the ORIGINAL pdf (marker's page
# ids restart at 0 under --pages, so the job cannot recover printed numbers itself).
# Keyed by position in the converted range; marker_postprocess.py reads it. Placed
# after the dry-run exit so a dry run writes nothing.
PAGE_LABELS_JSON=""
if [ "$PAGE_COMMENTS" = "1" ]; then
    PAGE_LABELS_JSON="$ART/${STEM}_page_labels.json"
    if ! "$ENV_PY" "$SCRIPT_DIR/pdf_page_labels.py" "$PDF_FILE" \
            "${PAGE_START:-1}" "${PAGE_END:-$PAGES}" "$PAGE_LABELS_JSON"; then
        echo "ERROR: pdf_page_labels.py failed -- nothing submitted." >&2
        exit 1
    fi
    export PAGE_COMMENTS PAGE_LABELS_JSON
fi

# USRAPPS/ENV_PREFIX are exported so the job does not have to re-derive them from
# $GROUP, which Hazel's shell profile sets but which is not guaranteed to reach a
# non-interactive batch shell.
export USRAPPS ENV_PREFIX
# --export=ALL is sbatch's default, but it is passed EXPLICITLY because the whole
# PDF_FILE / MARKER_EXTRA_ARGS / OUTPUT_STEM / SUBSET_PDF contract depends on it;
# a site default flipped to --export=NONE would otherwise fail confusingly.
# NOTE `sbatch script.sh` takes the script as an ARGUMENT -- no `<` redirect, unlike
# LSF's `bsub <` (Lesson 11).
# --parsable prints the bare job id (a bare "12345", or "12345;cluster" on a
# federation) so we can echo the EXACT log paths instead of a %j placeholder.
JOBID="$(sbatch --parsable --export=ALL \
    --output="$ART/%j.out" --error="$ART/%j.err" \
    --time="$WALL" --partition="$PARTITION" --qos="$QOS" \
    --account="$SLURM_ACCOUNT_NAME" \
    --gres="gpu:${GPU_TYPE}:1" \
    --mem="$MEM" --cpus-per-task="$CPUS_PER_TASK" \
    run_marker.sh)"
JOBID="${JOBID%%;*}"
echo "Submitted job $JOBID"
echo "  logs:   $ART/${JOBID}.out  /  $ART/${JOBID}.err"
echo "  watch:  squeue -j $JOBID -l"

# ----------------------------------------------------------------------------
# Follow-up accounting job. seff cannot run HERE (sbatch is asynchronous, so the
# marker job has not even started -- Lesson 10) and not at the end of
# run_marker.sh either (a still-RUNNING job's accounting is incomplete). So a tiny
# CPU-only job waits for the marker job to END (afterany: also after a failure,
# OOM kill, or timeout -- exactly when the numbers matter most), sleeps briefly so
# the accounting record settles, and writes the accounting to $ART/<jobid>.seff. It
# uses the user's DEFAULT account/partition (no GPU QOS needed). Best-effort by
# contract: a rejected submit only warns -- the conversion job is already queued.
#
# seff is NOT installed on Hazel's compute nodes ("seff: command not found"; it is a
# login-node contrib script). So the job runs seff
# only if it is there, and ALWAYS runs `sacct`, which is core Slurm: per-step MaxRSS
# (the peak-memory number Hazel's end-of-job summary in the .out lacks), TotalCPU,
# Elapsed, State, ExitCode.
# ----------------------------------------------------------------------------
if [ "$SEFF" = "1" ]; then
    SEFF_FILE="$ART/${JOBID}.seff"
    SEFF_CMD="sleep 60
if command -v seff >/dev/null 2>&1; then seff $JOBID; echo; else echo '(seff is not installed on this node; sacct below has the same accounting)'; fi
sacct -j $JOBID --units=G --format=JobID%-16,JobName%-12,State%-11,ExitCode,Elapsed,TotalCPU,AllocCPUS,ReqMem,MaxRSS,AveRSS"
    if SEFF_JOBID="$(sbatch --parsable --dependency="afterany:$JOBID" \
            --job-name="seff_$JOBID" --time=00:05:00 --mem=100M \
            --ntasks=1 --cpus-per-task=1 \
            --output="$SEFF_FILE" --error="$SEFF_FILE" \
            --wrap="$SEFF_CMD")"; then
        echo "  seff:   $SEFF_FILE  (follow-up job ${SEFF_JOBID%%;*}, runs after $JOBID ends)"
    else
        echo "WARNING: follow-up seff job was not submitted (sbatch's error is above)." >&2
        echo "         Run 'seff $JOBID' on a login node once the job finishes." >&2
    fi
else
    echo "  after:  seff $JOBID        # right-size --mem / --cpus-per-task from this"
fi

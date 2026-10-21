#!/bin/bash
###############################################################################
# run_marker.sh  --  SLURM GPU job to run a marker-pdf extraction on Hazel
#
# marker's only job script. (Its LSF/tcsh predecessor, run_marker.csh, was retired
# 2026-10-08 and is archived in notes/lsf-legacy/scripts/.)
#
# DO NOT submit this directly. Submit via the driver, which counts pages and
# computes --time / --partition / --qos / --gres for you:
#     bash convert_pdf_marker.sh path/to/paper.pdf
#
# The driver exports PDF_FILE (absolute path of the ONE pdf to convert) and runs
#     sbatch --time <HH:MM:SS> --partition <p> --qos <q> --gres gpu:<type>:1 run_marker.sh
# so the #SBATCH values below are only FALLBACK defaults (sbatch command-line
# flags win).
#
# NOTE `sbatch run_marker.sh` takes the script as an ARGUMENT -- NO `<` input
# redirect (README TRAP T21).
#
# Prerequisite: run setup_marker.sh once on a login node to build env_marker312
# and prefetch the models into MODEL_CACHE_DIR (usrapps/marker_models). Setup is
# scheduler-agnostic and did not change in the Slurm port.
#
# Activates that env, points marker at the prefetched offline model cache, and
# converts the one PDF to Markdown on a GPU -- fully offline (GPU nodes have no
# net). Outputs land NEXT TO THE PDF; see Section 6 for the naming convention.
###############################################################################

# ----------------------------------------------------------------------------
# Section 1 -- Slurm resource directives
# ----------------------------------------------------------------------------
#SBATCH --job-name=marker
## --output/--error are FALLBACK only -- convert_pdf_marker.sh passes them on the
## sbatch command line pointing INTO the artifacts folder (<stem>_marker_artifacts/),
## which overrides these. The bare names below land in the submit dir and only catch
## a direct `sbatch run_marker.sh` (which aborts at once, since PDF_FILE is unset).
## NOTE %j is LOWERCASE; an uppercase %J is taken literally (README TRAP T21).
#SBATCH --output=%j.out
#SBATCH --error=%j.err

## marker is ONE multithreaded process, so it asks for --ntasks=1 +
## --cpus-per-task=N, NOT --ntasks=N (README TRAP T20). 8 cores because --force_ocr
## (our default) rasterizes and OCRs every page, which is CPU-side work feeding the
## GPU. Hazel GPU nodes are 64-core with 4 GPUs, so 8 sits comfortably inside one
## GPU's share.
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=8

## Host RAM. The models want several GB beyond GPU memory. Slurm HARD-ENFORCES --mem
## via cgroups and oom-kills an over-budget job (state OUT_OF_MEMORY; README TRAP
## T17), so this is deliberately generous: the 101-page acceptance run (job 659014)
## peaked at 8.38 GB under --force_ocr. GPU nodes have ~503 GB across 4 GPUs (~125 GB
## per GPU share), so 32G costs nothing in scheduling delay. Re-check from
## `seff <jobid>` if a much longer paper is ever converted.
#SBATCH --mem=32G

## Wall time HH:MM:SS -- FALLBACK only; convert_pdf_marker.sh passes a computed
## --time on the sbatch command line, which overrides this. The seconds field is
## MANDATORY (`0:59` would mean 59 SECONDS; README TRAP T21).
#SBATCH --time=00:59:00

## GPU partition + QOS -- FALLBACK only; the driver passes the pair that matches the
## computed wall time:
##     <= 120 min -> --partition=gpu_partners --qos=short_gpu   (2-hour cap, idle partner GPUs)
##     >  120 min -> --partition=gpu          --qos=gpu         (3-day cap)
#SBATCH --partition=gpu
#SBATCH --qos=gpu

## GPU request -- FALLBACK only; the driver passes --gres with a type chosen live by
## pick_gpu_type.py. Slurm REQUIRES a type (an untyped `--gres=gpu:1` is rejected at
## NCSU) and CANNOT OR types -- see pick_gpu_type.py for how the driver keeps the
## eligible pool wide anyway (README TRAP T18).
##
## --gres=gpu:TYPE:1 allocates one WHOLE physical GPU with cgroup device isolation:
## NCSU configures no `shard`/`mps` GRES types, and job 658992's nvidia-smi dump
## (2026-08-27) showed an uncontended card. NCSU does not document this, and it
## matters -- a co-tenant on a shared GPU OOM-killed marker job 507791 in the LSF era
## (README TRAP T16) -- so Section 4 keeps logging nvidia-smi on every run as standing
## evidence. If a co-tenant process ever shows up there, add --exclusive (whole node)
## and accept the longer wait.
#SBATCH --gres=gpu:h100:1

## Optional: email on completion.
##SBATCH --mail-type=END,FAIL
##SBATCH --mail-user=rpguiter@ncsu.edu

## Fail fast and loudly: with -e, bash aborts on a failed command. The explicit
## checks below are KEPT anyway: README TRAP T6 is about verifying that real OUTPUT
## FILES exist, not about trusting an exit code.
set -euo pipefail

# ----------------------------------------------------------------------------
# Section 2 -- paths + offline model caches (MUST match setup_marker.sh)
# ----------------------------------------------------------------------------
## The driver exports USRAPPS/ENV_PREFIX. The fallback derivation is for a manual
## run: $GROUP is set by Hazel's shell profile and is NOT guaranteed to survive into
## a non-interactive batch shell, so a missing one must fail loudly rather than
## silently build a wrong path.
if [ -z "${USRAPPS:-}" ]; then
    if [ -z "${GROUP:-}" ]; then
        echo "ERROR: neither USRAPPS nor GROUP is set -- cannot locate /usr/local/usrapps/<group>/<user>."
        echo "       Submit via 'bash convert_pdf_marker.sh file.pdf', which exports both."
        exit 1
    fi
    USRAPPS="/usr/local/usrapps/$GROUP/$USER"
fi
ENV_PREFIX="${ENV_PREFIX:-$USRAPPS/env_marker312}"

## marker (via the datalab downloader) and surya cache weights under HOME by
## default. We point all caches at usrapps -- the SAME paths setup_marker.sh
## prefetched into -- so the offline GPU node finds them. These are `export`ed so
## marker's process sees them; a plain assignment would not be inherited by the
## child (README TRAP T10).
export MODEL_CACHE_DIR="$USRAPPS/marker_models"   ## marker/datalab weights
export HF_HOME="$USRAPPS/hf_cache"                ## any HF-Hub pulls
export XDG_CACHE_HOME="$USRAPPS/xdg_cache"        ## catches ~/.cache/{datalab,surya}

## Force HF offline as a fail-fast guard (covers the HF download paths; datalab
## S3 pulls are guaranteed offline by setup_marker.sh having populated the cache).
export HF_HUB_OFFLINE=1
export TRANSFORMERS_OFFLINE=1

## Force the GPU. marker auto-detects, but setting it means a misconfigured node
## fails loudly instead of silently running on CPU.
export TORCH_DEVICE=cuda

## Anti-fragmentation insurance: let PyTorch grow CUDA allocations in expandable
## segments so reserved-but-unallocated VRAM does not strand small allocs (the OOM
## hint in job 507791's traceback). Cheap; no downside.
export PYTORCH_CUDA_ALLOC_CONF=expandable_segments:True

## Deliberately NOT set: CUDA_VISIBLE_DEVICES. Slurm sets it to the GPUs it
## allocated, and NCSU's GPU docs warn explicitly against overriding it.

# ----------------------------------------------------------------------------
# Section 3 -- CPU thread count
# ----------------------------------------------------------------------------
## $SLURM_CPUS_PER_TASK, NOT $SLURM_NTASKS -- NTASKS is 1 here (one process), so
## using it would silently single-thread the job (README TRAP T20).
export OMP_NUM_THREADS="${SLURM_CPUS_PER_TASK:-1}"

# ----------------------------------------------------------------------------
# Section 4 -- activate the conda env
# ----------------------------------------------------------------------------
## `module` is a shell function exported into the job environment by sbatch
## --export=ALL. If it did not survive (a manual run, a changed site default),
## re-initialise it from the module system's own init script.
if ! command -v module >/dev/null 2>&1; then
    for _init in /usr/share/lmod/lmod/init/bash /etc/profile.d/modules.sh /etc/profile.d/lmod.sh; do
        if [ -r "$_init" ]; then
            set +u; . "$_init"; set -u
            break
        fi
    done
fi

## conda's shell function dereferences unset variables ($PS1 and friends) and some
## `module` implementations return non-zero on success, so BOTH -e and -u are off
## across this block. They come straight back on, and the hard check right after
## proves the activation actually took.
set +eu
module load conda
. "$(conda info --base)/etc/profile.d/conda.sh"
## Go through `base` BEFORE activating env_marker312. sbatch --export=ALL forwards the
## submission environment, so if you submit from inside an active env_marker312 shell,
## CONDA_PREFIX arrives already == "$ENV_PREFIX" and `conda activate "$ENV_PREFIX"` is
## then a NO-OP that leaves `module load conda`'s BASE python first on PATH (base has
## no torch, so the CUDA check below would wrongly fail). Activating base first makes
## the next activate a REAL switch (base != prefix), so $ENV_PREFIX/bin lands on PATH.
## This is the job-side twin of the same trap the bash driver hit on its page count.
conda activate base
conda activate "$ENV_PREFIX"
set -eu

## HARD activation check: prove $ENV_PREFIX/bin actually reached the front of PATH,
## so the no-op trap above fails HERE with a clear message rather than surfacing
## later as a confusing "CUDA not visible" or "marker_single: command not found".
ACTIVE_PY="$(command -v python || true)"
if [ "$ACTIVE_PY" != "$ENV_PREFIX/bin/python" ]; then
    echo "ERROR: active python is '${ACTIVE_PY:-<none>}', expected '$ENV_PREFIX/bin/python'."
    echo "       conda activation did not take -- see the base-first note above."
    exit 1
fi

## HARD GPU check: abort rather than silently run marker on CPU (~10-50x slower).
python -c "import torch, sys; ok = torch.cuda.is_available(); print('CUDA available:', ok); sys.exit(0 if ok else 'ERROR: CUDA not visible -- check GPU node + cu118 torch. Refusing to run on CPU.')"

## Evidence for the exclusivity question in Section 1: if Slurm really hands us a
## whole GPU, this listing shows OUR process only (or none yet). A co-tenant process
## here means --gres is NOT giving exclusive access and the job is exposed to the
## TRAP T16 OOM again. Purely diagnostic -- never fail the job on it.
echo "--- nvidia-smi (co-tenancy check; expect no foreign processes) ---"
nvidia-smi || echo "(nvidia-smi unavailable)"
echo "-----------------------------------------------------------------"

# ----------------------------------------------------------------------------
# Section 5 -- resolve the single input PDF + derive output names
# ----------------------------------------------------------------------------
## PDF_FILE is exported by convert_pdf_marker.sh (absolute path). sbatch --export=ALL
## forwards the submission environment, so it is already in our environment here.
if [ -z "${PDF_FILE:-}" ]; then
    echo "ERROR: PDF_FILE is not set -- submit via 'bash convert_pdf_marker.sh file.pdf', not 'sbatch run_marker.sh'."
    exit 1
fi
if [ ! -e "$PDF_FILE" ]; then
    echo "ERROR: PDF_FILE=$PDF_FILE does not exist on the compute node."
    exit 1
fi

OUT_DIR="$(dirname "$PDF_FILE")"
## STEM: OUTPUT_STEM (set by --output on the driver) overrides the PDF's own stem.
if [ -n "${OUTPUT_STEM:-}" ]; then
    STEM="$OUTPUT_STEM"
else
    STEM="$(basename "$PDF_FILE" .pdf)"
fi
## ACTUAL_PDF: SUBSET_PDF (set by --pages on the driver) is the page-subset input;
## fall back to the original PDF_FILE. marker_single uses the input filename to name
## its output subdirectory, so INPUT_STEM must match the ACTUAL_PDF's basename --
## NOT STEM. This is the one place the two legitimately differ.
if [ -n "${SUBSET_PDF:-}" ]; then
    ACTUAL_PDF="$SUBSET_PDF"
    if [ ! -e "$ACTUAL_PDF" ]; then
        echo "ERROR: SUBSET_PDF=$ACTUAL_PDF does not exist on the compute node."
        exit 1
    fi
else
    ACTUAL_PDF="$PDF_FILE"
fi
INPUT_STEM="$(basename "$ACTUAL_PDF" .pdf)"
## RAW md is tucked INSIDE the artifacts folder (ART must be set first since RAW
## references it); the final stays beside the PDF.
## NOTE this <stem>_marker_artifacts/ derivation is DUPLICATED in two places: here
## and in convert_pdf_marker.sh (which needs it to route the Slurm logs). Change the
## convention in one and you must change the other, or the logs silently land
## somewhere other than the outputs.
ART="$OUT_DIR/${STEM}_marker_artifacts"
RAW="$ART/${STEM}_marker_raw.md"
FINAL="$OUT_DIR/${STEM}_marker.md"

## A private per-job work dir for marker_single's native output layout
## (<work>/<input_stem>/<input_stem>.md + figures). We relocate out of it, then delete
## it. Slurm starts the job in the submit directory, but $SLURM_SUBMIT_DIR is used
## explicitly so the path does not depend on the job's working directory.
WORK="${SLURM_SUBMIT_DIR:-$PWD}/marker_work_${SLURM_JOB_ID:-manual}"
## One EXIT trap removes $WORK on every exit path, success or failure. `|| true` so a
## cleanup hiccup cannot mask the real status.
trap 'rm -rf "$WORK" 2>/dev/null || true' EXIT

## $ART already exists (convert_pdf_marker.sh created it before submitting, so Slurm
## could write the .out/.err logs into it -- Slurm does NOT create the --output
## directory itself); marker_postprocess.py also writes figures + the raw md
## into it. mkdir is belt-and-suspenders and costs nothing if it exists.
mkdir -p "$WORK" "$ART"

echo "Converting $ACTUAL_PDF -> $FINAL"

# ----------------------------------------------------------------------------
# Section 6 -- run the extraction (marker single-file CLI)
# ----------------------------------------------------------------------------
## marker_single converts ONE file (vs `marker <folder>` for a batch). It writes
## $WORK/<stem>/<stem>.md plus the extracted figures alongside.
##
## EXTRA FLAGS: convert_pdf_marker.sh composes MARKER_EXTRA_ARGS and forwards it here
## (sbatch --export=ALL forwards the submission env). We word-split it into a bash
## ARRAY so several flags pass as separate args. By DEFAULT the driver puts
## --force_ocr in here:
##   --force_ocr     discard the PDF text layer and OCR every page, so INLINE math
##                   comes out as $...$ instead of italic Unicode (*x*/<sup>/bar) and
##                   marker's page-anchor/citation links are dropped. This is the
##                   default after the A/B in resources/docling_vs_marker_comparison.md
##                   (net win on born-digital econ PDFs). Trade-off is content, not
##                   speed: it can drop code listings + garble footnote markers. The
##                   driver's --no-force-ocr omits it (text-layer extraction).
##   --redo_inline_math  only takes effect WITH --use_llm (no-op on its own).
## --use_llm is NOT set: that pass needs a model endpoint the offline node lacks.
## (--format_lines does NOT exist in marker 1.10.2.)
EXTRA_ARGS=()
if [ -n "${MARKER_EXTRA_ARGS:-}" ]; then
    read -r -a EXTRA_ARGS <<< "$MARKER_EXTRA_ARGS"
fi
echo "marker extra args: ${MARKER_EXTRA_ARGS:-(none)}"
if ! marker_single "$ACTUAL_PDF" \
        --output_dir "$WORK" \
        --output_format markdown "${EXTRA_ARGS[@]}"; then
    echo "ERROR: marker_single exited non-zero -- conversion FAILED. See $ART/${SLURM_JOB_ID:-<jobid>}.err"
    exit 1
fi

# ----------------------------------------------------------------------------
# Section 7 -- relocate into the repo naming convention (raw md + artifacts)
# ----------------------------------------------------------------------------
## marker_postprocess.py moves figures into $ART, rewrites the md's image links to
## point there, and writes $RAW. It is a committed .py (not shell/sed) because the
## link rewrite is fragile string handling (README TRAP T3). It reads only env vars,
## so it is scheduler-agnostic.
PYPOST="${SLURM_SUBMIT_DIR:-$PWD}/marker_postprocess.py"
if [ ! -e "$PYPOST" ]; then
    echo "ERROR: $PYPOST not found -- marker_postprocess.py must sit next to run_marker.sh."
    exit 1
fi
export MARKER_SRC_DIR="$WORK/$INPUT_STEM"
export RAW_MD="$RAW"
export ART_DIR="$ART"
if ! python "$PYPOST"; then
    echo "ERROR: marker_postprocess.py failed -- see $ART/${SLURM_JOB_ID:-<jobid>}.err"
    exit 1
fi

## Belt-and-suspenders: confirm the raw .md was actually produced. README TRAP T6 is
## about checking for real OUTPUT FILES, not just a clean exit code -- that still
## holds under bash + `set -e`.
if [ ! -e "$RAW" ]; then
    echo "ERROR: expected $RAW was not produced -- treating as failure."
    exit 1
fi

# ----------------------------------------------------------------------------
# Section 8 -- cleanup step -> final <stem>_marker.md  (runs INSIDE the job)
# ----------------------------------------------------------------------------
## marker has NO cleanup script (its LaTeX/tables are already clean), so the final
## is just a copy of the raw. The raw is kept alongside. (docling/nougat run their
## fix_*.py here instead; this is the spot a marker cleanup would slot into.)
## This runs INSIDE the job because sbatch returns as soon as the job is QUEUED
## (README TRAP T15) -- the driver is long gone by now.
cp "$RAW" "$FINAL"
echo "Done: $RAW  +  $ART/  ->  $FINAL"

## Remove the temporary page-subset PDF created by the driver (if --pages was used).
if [ -n "${SUBSET_PDF:-}" ]; then
    rm -f "$SUBSET_PDF"
fi

# ----------------------------------------------------------------------------
# Section 9 -- after the job: inspect and right-size
# ----------------------------------------------------------------------------
##   seff <jobid>     # CPU + memory efficiency in one line -- the way to
##                    # right-size --mem / --cpus-per-task.
##   sacct -j <jobid> --format=JobID,State,ExitCode,Elapsed,MaxRSS,ReqMem
##   squeue -j <jobid> -l      # while it is still queued or running
## Hazel also appends its own resource-usage summary to the tail of the .out file,
## so often you need no command at all.
##
## State TIMEOUT      -> the page-count heuristic in convert_pdf_marker.sh under-
##                       estimated; bump OVERHEAD_MIN / RATE_MIN_PER_PAGE there.
## State OUT_OF_MEMORY-> raise --mem above. Slurm ENFORCES it (README TRAP T17).
## State FAILED       -> your program, not the scheduler: read the .err.
## A missing-model error means re-run setup_marker.sh on a login node.

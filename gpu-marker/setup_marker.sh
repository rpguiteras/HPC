#!/bin/bash
###############################################################################
# setup_marker.sh  --  one-time build of a marker-pdf env on Hazel (login node)
#
# Run ONCE on a LOGIN node (it only installs + downloads -- no compute):
#     bash setup_marker.sh
#
# Builds a SEPARATE conda env (env_marker312) from the docling env. marker and
# docling both pin torch / transformers / pydantic and do NOT agree on versions,
# so sharing one env risks an unsolvable pip resolve -- or worse, pip silently
# downgrading torch to a CUDA build that no longer matches the A100 driver. One
# env per tool keeps each torch pin stable. usrapps has 100 GB, so disk is no
# reason to merge them.
#
# Companion: run_marker.sh (the Slurm GPU job). Mirrors the docling script pattern.
###############################################################################

set -euo pipefail   # fail fast: stop on first error / unset var / failed pipe

# ----------------------------------------------------------------------------
# Section 1 -- paths (all envs + caches in usrapps; NEVER home's 15 GB)
# ----------------------------------------------------------------------------
USRAPPS="/usr/local/usrapps/${GROUP}/${USER}"
ENV_PREFIX="${USRAPPS}/env_marker312"

# marker model cache. THIS is the key marker-specific path. marker downloads its
# weights via the datalab downloader; MODEL_CACHE_DIR controls where they land,
# and (verified on the cluster) that is sufficient on its own -- the weights go
# to ${MARKER_MODELS} in the flat layout marker expects (layout/, text_detection/,
# table_recognition/, etc.), and an offline load reads them from there. The job
# (run_marker.sh) sets the SAME MODEL_CACHE_DIR so it reads the prefetched cache.
#
# CACHE GOTCHA (learned the hard way): the datalab downloader does NOT respect
# XDG_CACHE_HOME, and if MODEL_CACHE_DIR is not exported in the SAME shell as the
# prefetch, it falls back to ~/.cache/datalab and dumps 3+ GB into HOME (15 GB
# quota). So: (a) MODEL_CACHE_DIR is the lever that matters, (b) it must be set
# before the prefetch runs, (c) do NOT rely on XDG_CACHE_HOME for datalab/surya.
MARKER_MODELS="${USRAPPS}/marker_models"     # MODEL_CACHE_DIR -- the weights
HF_CACHE="${USRAPPS}/hf_cache"               # any HF-Hub pulls (small for marker)

# Redirect every cache to usrapps BEFORE installing or downloading anything, so
# nothing lands in home. (Same rule as the docling setup.) MODEL_CACHE_DIR is the
# critical one for marker; the others are belt-and-suspenders.
export PIP_CACHE_DIR="${USRAPPS}/pip_cache"
export CONDA_PKGS_DIRS="${USRAPPS}/conda_pkgs"
export HF_HOME="${HF_CACHE}"
export MODEL_CACHE_DIR="${MARKER_MODELS}"    # marker reads this for its weights
# XDG_CACHE_HOME is kept only for genuinely XDG-respecting tools; it does NOT
# catch the datalab downloader (which is why MODEL_CACHE_DIR must be correct).
export XDG_CACHE_HOME="${USRAPPS}/xdg_cache"

mkdir -p "${MARKER_MODELS}" "${HF_CACHE}" \
         "${PIP_CACHE_DIR}" "${CONDA_PKGS_DIRS}" "${XDG_CACHE_HOME}"

# CUDA wheel tag. marker 1.10.x / surya 0.17.x require torch>=2.7.0, and torch
# 2.7.x has NO cu121 wheel (cu121 stops at 2.5.1) -- the lowest CUDA build for
# 2.7.x is cu118. So this env uses cu118, NOT cu121 like docling. cu118 = CUDA
# 11.8 runtime, supported by every Hazel GPU driver (535 on A100, 525 on older
# nodes), so it is actually MORE portable than the docling cu121 env.
#
# GLIBC NOTE (verified on the cluster): torch 2.7.x wheels are built for
# manylinux_2_28, i.e. they need glibc >= 2.28. Hazel's nodes run glibc 2.34
# (login + compute both checked), so this is satisfied. If a future torch bump
# ever fails to import with "GLIBC_... not found", that is the cause -- and there
# is no cu118 escape, since marker's floor is torch 2.7.0 regardless of CUDA tag.
CUDA_TAG="cu118"

echo "=== marker setup ==="
echo "env:          ${ENV_PREFIX}"
echo "model cache:  ${MARKER_MODELS}  (MODEL_CACHE_DIR)"
echo "CUDA tag:     ${CUDA_TAG}"

# ----------------------------------------------------------------------------
# Section 2 -- create the env: conda for the interpreter, pip for packages
# ----------------------------------------------------------------------------
module load conda
conda config --set channel_priority strict          # avoid channel mixing
# Python 3.12: mainstream, all wheels exist. marker supports 3.10-3.13; avoid
# 3.14 / free-threaded (no wheels for the heavy stack -> source builds).
conda create -y -p "${ENV_PREFIX}" python=3.12
source "$(conda info --base)/etc/profile.d/conda.sh" # REQUIRED before activate
conda activate "${ENV_PREFIX}"

# ----------------------------------------------------------------------------
# Section 3 -- install the CUDA torch FIRST, with --index-url (not --extra-)
# ----------------------------------------------------------------------------
# Pin torch BEFORE marker so marker's install can't pull a different (newer-CUDA)
# torch from PyPI. --index-url REPLACES the index, so torch can ONLY come from
# the cu118 repo. (The --extra-index-url mistake is what put a too-new CUDA wheel
# on a 535 driver in the docling work.)
#
# marker 1.10.2 / surya 0.17.1 require torch>=2.7.0,<3.0.0 (an earlier surya had
# a 2.3.0 floor; surya 0.17.x raised it to 2.7.0). The highest torch with a
# cu118 wheel is what we pin: 2.7.1 / torchvision 0.22.1. (Do NOT use 2.5.1 --
# it is below marker's floor and the install will conflict. Do NOT let pip pick
# the newest torch -- it grabs a +cu126/+cu128 build too new for the 535 driver.)
set -x  # echo the install so the .out shows exactly which wheel landed
pip install torch==2.7.1 torchvision==0.22.1 \
    --index-url "https://download.pytorch.org/whl/${CUDA_TAG}"
set +x

# Build a pip CONSTRAINTS file so the marker install in Section 4 CANNOT upgrade
# torch out from under us. Installing torch first is not enough on its own --
# `pip install marker-pdf` is otherwise free to pull a newer torch to satisfy
# its range, which is exactly what happened on an earlier attempt (it pulled a
# +cu126 build). A constraints file pins the version for the resolver.
#
# marker-pdf and surya-ocr are pinned here too (README TRAP T24). An unpinned
# `pip install marker-pdf` now resolves to marker 2.0.0 (2026-07-20): surya 0.22,
# transformers 5.x, and a GPU path that launches its OCR model as a vLLM server
# via DOCKER, which Hazel's compute nodes do not offer. 1.10.2 / 0.17.1 is the
# combination the Slurm acceptance runs (jobs 658992, 659014) were made with, and
# surya's version also fixes WHICH model weights the prefetch downloads -- so
# pinning surya pins the weights. Change these only together with a re-validation
# on the tests/ papers (classify the diff, TRAP T23).
MARKER_VERSION="1.10.2"
SURYA_VERSION="0.17.1"
CONSTRAINTS="${USRAPPS}/marker_constraints.txt"
cat > "${CONSTRAINTS}" <<EOF
torch==2.7.1
torchvision==0.22.1
marker-pdf==${MARKER_VERSION}
surya-ocr==${SURYA_VERSION}
EOF

# ----------------------------------------------------------------------------
# Section 4 -- install marker
# ----------------------------------------------------------------------------
# Dry-run first to scan for source builds (.tar.gz). On a clean 3.12 env with
# torch already in place you want wheels across the board. The -c constraints
# file keeps torch pinned to the cu118 wheel during resolution.
echo "=== dry-run (scan for source builds; torch constrained to cu118) ==="
pip install --dry-run -c "${CONSTRAINTS}" "marker-pdf[full]==${MARKER_VERSION}" || true

# [full] adds DOCX/PPTX/XLSX/HTML/EPUB support. Drop [full] for PDF-only.
# -c "${CONSTRAINTS}" forbids pip from upgrading torch/torchvision past the
# cu118 wheel, or marker/surya past their pins, while it resolves marker's
# dependency tree. (The ==VERSION on the requirement repeats the pin so the
# install line alone shows which marker is being built.)
pip install -c "${CONSTRAINTS}" "marker-pdf[full]==${MARKER_VERSION}"

# pip check: confirm the dependency tree is internally consistent. The torch
# re-pinning churn (2.4.1 -> 2.5.1 -> 2.7.1) can leave the env half-resolved, and
# a missing sub-dep does NOT fail the install -- it only bites at runtime. (Job
# 474502 crashed on a missing `psutil` that pip had not pulled; the GPU job still
# reported "success" with no output.) Run pip check here so a broken tree is
# visible at SETUP time on the login node, not 20+ minutes into the GPU queue.
# We capture rather than hard-abort (pip check exits 1 on any conflict, and
# set -e would kill the script before the prefetch) -- but we print a loud
# warning so it is not missed.
echo "=== pip check (dependency tree consistency) ==="
if ! pip check; then
    echo "WARNING: pip check reported conflicts above. Resolve them (often a"
    echo "         missing or mismatched dep) before running the GPU job, or the"
    echo "         job may crash at runtime like job 474502 did on psutil."
fi

# Sanity: confirm torch is still the cu118 build (marker didn't swap it) and that
# imports work -- INCLUDING the marker CLI entry point and psutil, the exact
# things that failed at runtime on job 474502. Importing `marker` alone is NOT
# enough; the `marker` console script imports marker.scripts.convert, which pulls
# psutil -- so we import that path explicitly to catch a missing CLI dep here.
MARKER_VERSION="${MARKER_VERSION}" SURYA_VERSION="${SURYA_VERSION}" python - <<'PY'
import os
from importlib.metadata import version
# The marker/surya pins held (README TRAP T24) -- a 2.x marker here means the
# constraints file was bypassed, and the GPU job would need Docker to run.
for pkg, want in (("marker-pdf", os.environ["MARKER_VERSION"]),
                  ("surya-ocr", os.environ["SURYA_VERSION"])):
    got = version(pkg)
    print(f"{pkg}: {got}")
    assert got == want, f"{pkg} is {got}, expected {want} -- the constraints " \
        "file did not hold; check the pip install used -c marker_constraints.txt"
import torch
print("torch:", torch.__version__)          # expect 2.7.1+cu118
assert torch.__version__.startswith("2.7.1"), \
    f"torch is {torch.__version__}, expected 2.7.1 -- the constraints file did " \
    "not hold; check the pip install used -c marker_constraints.txt"
assert torch.version.cuda == "11.8", \
    f"torch CUDA is {torch.version.cuda}, expected 11.8 (cu118 wheel)"
import psutil                                 # CLI dep that was missing on 474502
import marker, surya
from marker.scripts.convert import convert_cli  # the `marker` console-script path
from marker.models import create_model_dict
print("marker + surya + CLI entry point import OK")
PY

# ----------------------------------------------------------------------------
# Section 5 -- prefetch the models on the login node (compute nodes are offline)
# ----------------------------------------------------------------------------
# marker downloads its weights at first run via create_model_dict(). The GPU node
# has no network, so we trigger that download HERE, on the login node, with
# MODEL_CACHE_DIR pointed at usrapps. MODEL_CACHE_DIR is exported in Section 1,
# but we re-assert it right before the download as a guard: if it is NOT set in
# the prefetch's shell, the datalab downloader silently dumps 3+ GB into
# ~/.cache/datalab and blows the home quota. Belt-and-suspenders.
echo "=== prefetching marker models into ${MARKER_MODELS} ==="
echo "MODEL_CACHE_DIR is: ${MODEL_CACHE_DIR}"   # eyeball this -- must be usrapps
python - <<'PY'
import os
# Hard guard: refuse to prefetch if the cache is not pointed at usrapps, so we
# never leak weights into home.
mc = os.environ.get("MODEL_CACHE_DIR", "")
assert "/usr/local/usrapps/" in mc, \
    f"MODEL_CACHE_DIR={mc!r} is not under usrapps -- aborting to avoid filling home"
from marker.models import create_model_dict
# Instantiating the model dict once is what downloads + caches the weights into
# MODEL_CACHE_DIR (layout/, text_detection/, table_recognition/, etc.).
d = create_model_dict()
print("prefetched model keys:", sorted(d.keys()))
PY

# Prefetch the FONT too -- a SEPARATE asset from the model weights, and the thing
# that broke job 474738. marker downloads GoNotoCurrent-Regular.ttf from
# models.datalab.to at conversion time (the first time a converter is built),
# into settings.FONT_PATH inside the installed package. The offline GPU node
# cannot reach that host, so every PDF timed out for ~5 min then failed. We
# trigger the download HERE on the login node by calling download_font() once;
# it then sits at FONT_PATH for the offline job. (This is the "watch for SECONDARY
# caches" lesson -- a sub-asset fetched separately from the main model cache.)
echo "=== prefetching marker font (GoNotoCurrent-Regular.ttf) ==="
python - <<'PY'
import os
from marker.settings import settings
from marker.util import download_font
# download_font() is a no-op if the file already exists at FONT_PATH, so this is
# safe to re-run. It writes to settings.FONT_PATH (inside the env, on usrapps).
download_font()
fp = settings.FONT_PATH
assert os.path.exists(fp) and os.path.getsize(fp) > 0, \
    f"font prefetch failed -- {fp} missing or empty"
print(f"font prefetched OK: {fp} ({os.path.getsize(fp)//1024} KB)")
PY

# Verify the offline path works -- this is the exact condition the GPU node runs
# under (no network). We FORCE network off (not just HF offline) so that if any
# asset is still missing, this fails HERE on the login node instead of timing out
# for minutes per PDF on the compute node like job 474738 did. Building a
# PdfConverter is what triggers download_font() at runtime, so this exercises the
# font path too -- a model-only check would NOT have caught the 474738 failure.
echo "=== verifying FULL offline path (models + font) ==="
# A bogus proxy makes any stray outbound request fail instantly rather than
# hang on a connect timeout -- so a missing asset surfaces in seconds, not the
# ~5 min/PDF the unguarded run wasted.
env HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 \
    HTTPS_PROXY="http://127.0.0.1:9" HTTP_PROXY="http://127.0.0.1:9" \
    python - <<'PY'
from marker.models import create_model_dict
from marker.converters.pdf import PdfConverter
models = create_model_dict()
# Building the converter calls download_font(); if the font (or any model) is not
# already local, this raises immediately instead of reaching the network.
conv = PdfConverter(artifact_dict=models)
print("offline OK -- models + font resolve locally with no network")
PY

# Sanity-check that nothing leaked into home despite the redirects.
HOME_CACHE_KB=$(du -sk "${HOME}/.cache/datalab" 2>/dev/null | cut -f1 || echo 0)
if [ "${HOME_CACHE_KB:-0}" -gt 102400 ]; then   # > 100 MB in ~/.cache/datalab
    echo "WARNING: ~/.cache/datalab holds >100 MB -- weights may have leaked to"
    echo "         home despite MODEL_CACHE_DIR. Check 'du -sh ~/.cache/datalab'."
fi

echo ""
echo "=== marker setup complete ==="
echo "env:         ${ENV_PREFIX}"
echo "models in:   ${MARKER_MODELS}  (+ small ${HF_CACHE})"
echo "Next: bash convert_pdf_marker.sh path/to/paper.pdf   (the driver sizes and submits the job)"

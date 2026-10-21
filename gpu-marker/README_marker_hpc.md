# Running marker on the NCSU Hazel HPC cluster

A self-contained workflow for extracting PDFs to Markdown with marker-pdf on
Hazel, using a GPU job under **Slurm**. Companion to the docling setup; marker is a
SECOND extractor, not a replacement (see "marker vs docling" below).

marker moved to Slurm on 2026-08-27, and its LSF fallback was removed on 2026-10-08
(archived in `notes/lsf-legacy/`). docling and nougat are still LSF-only and must be
ported before LSF retires on 2026-12-16/17.

The scripts that do the work:

- `convert_pdf_marker.sh` -- the DRIVER and the entry point. Run on a login node
  with ONE PDF; it sizes and submits the job.
- `setup_marker.sh`  -- run ONCE on a login node. Builds the conda env, installs
  a GPU-enabled PyTorch, installs marker, prefetches + offline-verifies models.
  Login-node only, so the scheduler migration did not touch it.
- `run_marker.sh`    -- the **Slurm** job script (bash + `#SBATCH`). Runs the
  extraction on a GPU node, fully offline.
- `pick_gpu_type.py` -- probes `sinfo` for the acceptable GPU type with the most
  free GPUs, because Slurm's `--gres` needs ONE named type (see below).
- `marker_postprocess.py` -- relocates figures and rewrites image links. It reads
  only env vars, so it is scheduler-agnostic (the Slurm port did not change it).

---

## One-time setup

Run on a login node (it only installs/downloads -- no compute):

```bash
bash setup_marker.sh
```

This creates the environment at:

```
/usr/local/usrapps/rpguiter/rpguiter/env_marker312
```

and prefetches the marker models into:

```
/usr/local/usrapps/rpguiter/rpguiter/marker_models
```

usrapps is the right home for both: 100 GB quota and backed up, unlike home
(15 GB) or scratch (/share, purged after 30 days of disuse).

---

## Running an extraction

Run the driver on a login node with ONE PDF (it counts pages, sizes the wall time
and the lane, and submits the job for you -- do NOT `sbatch run_marker.sh`
directly; the job aborts without `PDF_FILE`):

```bash
bash convert_pdf_marker.sh path/to/paper.pdf              # submit
bash convert_pdf_marker.sh --dry-run path/to/paper.pdf    # decide + print, do not submit
bash convert_pdf_marker.sh --gpu h100 path/to/paper.pdf   # pin the --gres type
bash convert_pdf_marker.sh 'papers/*.pdf'                 # wildcards/multiple PDFs: one job each; --output becomes a prefix
```

The driver counts pages with `pypdfium2`, computes a generous wall time
`ceil(15 + 0.25*pages)` min, picks the lane, resolves a GPU type, exports
`PDF_FILE`, and submits:

```
sbatch --parsable --export=ALL --output <art>/%j.out --error <art>/%j.err \
       --time <HH:MM:SS> --partition <p> --qos <q> --account <user>_gpu \
       --gres gpu:<type>:1 run_marker.sh
```

| estimated minutes | Slurm lane |
| - | - |
| `<= 120` | `--partition=gpu_partners --qos=short_gpu` (2 h cap) |
| `> 120`  | `--partition=gpu --qos=gpu` (**3 d** cap) |

`short_gpu` is no longer a queue but a QOS on the partner partition -- idle
partner-owned GPUs, open to all users. Both figures come from `sqos -v` on 2026-08-27;
the general lane is 3 days, NOT the 4 assumed while porting, and the driver's
`MAX_MINUTES` is 4320 to match. Neither QOS is preemptable (flags are
`DenyOnLimit,OverPartQOS` only), so the short lane is safe to prefer.

The 120-minute cutoff itself is `SHORT_QUEUE_CUTOFF_MIN` in the driver, overridable
per-run as `MARKER_SHORT_CUTOFF_MIN`. Setting it to `0` forces every job into the
general lane -- the way to exercise that lane in a `--dry-run` without owning a
500-page PDF, and the escape hatch if `gpu_partners` ever does become preemptable.

The lane also decides the **account** and the **legal GPU types**. Both GPU QOSes hang
off the `<user>_gpu` account, so the driver passes `--account` explicitly
(`MARKER_ACCOUNT` overrides) -- without it, a user whose default account is the CPU one
is told only "Invalid qos specification". And each QOS permits different hardware, via
its `GrpTRES`, where **0 means forbidden**:

| Lane | Usable types (driver constant) | Forbidden |
| - | - | - |
| `gpu_partners` / `short_gpu` | `l40s,a10` (`SHORT_GPU_TYPES`) | `a100`, `h100`, `h200` |
| `gpu` / `gpu` | `h100,l40,a100,a30` (`GENERAL_GPU_TYPES`) | `l40s`, `h200` |

`l40s` is the most plentiful type on the cluster and is forbidden in the general lane
-- which is why the GPU type must be resolved AFTER the lane, never before (README
TRAP T22). Old p100/gtx_1080/rtx_2080 cards are excluded deliberately. The
command-line flags override the in-script `#SBATCH` defaults, which exist only as
fallbacks. Tune the `OVERHEAD_MIN` / `RATE_MIN_PER_PAGE` constants at the top of the
driver from `seff`.

**The rate constant was cut from 0.8 to 0.25 min/page in the Slurm port.** Measured
marker throughput is ~0.09 min/page, so 0.8 was ~9x padding -- and that padding had
become harmful, pushing a ~135-page paper past 120 minutes and out of the 2-hour lane
for no reason. 0.25 still leaves ~2.8x headroom, and there is no timeout evidence
against it: the one marker failure on record (LSF job 507791) was a co-tenant GPU OOM.

The final `<stem>_marker.md` lands NEXT TO THE PDF; the figures AND the raw md go
in a sibling `<stem>_marker_artifacts/` folder (raw at
`<stem>_marker_artifacts/<stem>_marker_raw.md`). The job runs `marker_single`, then
`marker_postprocess.py` relocates the figures, rewrites the md's image links into
`<stem>_marker_artifacts/`, and writes the raw there. marker has no cleanup step, so
the final is a copy of the raw. (The raw's image links are relative to the PDF's dir,
so they resolve from there, not from inside the artifacts folder -- raw is archival.)

---

## Why these specific choices

### A SEPARATE env from docling (do not merge them)
marker and docling both depend on torch / transformers / pydantic and do NOT
agree on versions -- in particular marker needs a much newer torch (see below).
Sharing one env risks an unsolvable pip resolve, or pip silently swapping torch
to a CUDA build that no longer matches the node driver. One env per tool keeps
each torch pin stable. usrapps has 100 GB, so disk is no reason to merge them.

### CUDA tag = cu118 (DIFFERENT from docling's cu121)
This is the key number, and it is forced by marker's torch floor:

| Constraint | Value |
| - | - |
| marker 1.10.2 / surya 0.17.1 require | torch >= 2.7.0, < 3.0.0 |
| highest torch with a cu121 wheel | 2.5.1 (too old for marker) |
| lowest CUDA build for torch 2.7.x | cu118 |
| therefore pin | torch 2.7.1 / torchvision 0.22.1, cu118 |

cu118 = CUDA 11.8 runtime, which the A100's 535 driver supports easily (and the
older 525-driver nodes too) -- so the marker env is actually MORE portable across
Hazel's GPU fleet than the docling cu121 env. NOTE: docling stays on cu121 /
torch 2.4.1; the two envs are separate, so the different pins never interact.

History worth remembering (it took three tries to land here): an early guess of
torch 2.4.1 (copied from docling) and then 2.5.1 both FAILED -- 2.5.1 is below
marker's 2.7.0 floor, and an unconstrained `pip install marker-pdf` pulled torch
2.12.0 (a cu126+ build) over the pin. The fix was (a) bump to 2.7.1, (b) use
cu118 since 2.7.x has no cu121 wheel, (c) pass a pip constraints file so the
marker install cannot move torch.

### glibc 2.34 is sufficient
torch 2.7.x wheels are built for manylinux_2_28 (need glibc >= 2.28). Hazel's
nodes run glibc 2.34 (verified on login AND a compute node), so this is fine. If
a future torch bump ever fails to import with a "GLIBC_... not found" error, that
is the cause -- and there is no cu118 escape, since marker's floor is torch 2.7.0
regardless of CUDA tag (you would have to use an older marker release instead).

### torch via pip + PyTorch's wheel index, pinned with a constraints file
conda supplies only the Python 3.12 interpreter; torch and marker come from pip.
torch is installed FIRST with `--index-url` (not `--extra-index-url`), then a pip
constraints file (`marker_constraints.txt`) pins torch/torchvision so the marker
install cannot upgrade them. Installing torch first is NOT enough on its own --
that is exactly how the 2.12.0 swap happened.

### Offline models via MODEL_CACHE_DIR (NOT XDG_CACHE_HOME)
GPU/compute nodes have no outbound network. The setup script prefetches the
models on the login node into `marker_models/`, and the job reads them from the
same path via `MODEL_CACHE_DIR`. Two marker-specific gotchas:

- The datalab downloader (marker's weight fetcher) does NOT respect
  `XDG_CACHE_HOME` or `HF_HOME` for its own weights -- only `MODEL_CACHE_DIR`. If
  `MODEL_CACHE_DIR` is not set in the prefetch's shell, it silently dumps 3+ GB
  into `~/.cache/datalab` and blows the 15 GB home quota. (This happened; see the
  session log.) The setup script now hard-aborts the prefetch if MODEL_CACHE_DIR
  is not under usrapps.
- `HF_HUB_OFFLINE=1` does NOT fully guard marker the way it does docling, because
  marker pulls weights from Datalab S3, not only the HF Hub. The real guarantee
  is that the weights are prefetched into MODEL_CACHE_DIR. The setup script
  verifies this by doing an offline `create_model_dict()` load at the end; if
  that passes on the login node, the offline GPU job will find the models too.

### Slurm resource directives (`run_marker.sh`)
```
#SBATCH --nodes=1 --ntasks=1 --cpus-per-task=8
#SBATCH --mem=32G
#SBATCH --time=00:59:00                  ## fallback; driver passes the computed one
#SBATCH --partition=gpu --qos=gpu        ## fallback; driver passes the lane
#SBATCH --gres=gpu:h100:1                ## fallback; driver passes the chosen type
                                         ## (h100, not l40s: it must be legal with
                                         ##  the --partition=gpu fallback above)
```

Every directive that the driver computes is a FALLBACK here -- `sbatch` command-line
flags win. Four of them need explaining (the LSF directive each one replaced is in
parentheses; the full mapping is in `notes/lsf-legacy/lsf-to-slurm-porting.md`):

- **`--ntasks=1 --cpus-per-task=8`** (was `-n 2`). Slurm separates processes
  (`--ntasks`) from threads per process (`--cpus-per-task`). marker is ONE
  multithreaded process, so the cores belong in `--cpus-per-task`; `--ntasks=8` would
  try to launch eight marker processes. 8 because `--force_ocr` (our default)
  rasterizes and OCRs every page, which is CPU-side work feeding the GPU; GPU nodes
  are 64-core with 4 GPUs, so 8 fits inside one GPU's share. `OMP_NUM_THREADS` is set
  from `$SLURM_CPUS_PER_TASK`, **never** `$SLURM_NTASKS` (which is 1; TRAP T20).
- **`--mem=32G`** (was `rusage[mem=12GB]`, which LSF treated only as a hint). Slurm
  ENFORCES this in a cgroup and oom-kills an over-budget job (state `OUT_OF_MEMORY`;
  TRAP T17). The measured peak is 8.38 GB (101 pages, job 659014), so 32G is generous
  on purpose; GPU nodes are ~503 GB / 4 GPUs (~125 GB per GPU share), so it costs
  nothing in scheduling. "Measured throughput" below explains why it stays.
- **`--time=HH:MM:SS`** (was `-W HH:MM`). The seconds field is mandatory: a bare
  `0:59` means 59 SECONDS (TRAP T21).
- **`--gres=gpu:<type>:1`** (was `select[l40s || h100 || h200 || a100]` plus
  `-gpu "num=1:mode=exclusive_process:mps=no"`) is the one directive that cannot say
  what we mean. marker needs ~5 GB VRAM and does not care which GPU it gets, so the
  ideal request is "any acceptable type". But Slurm REQUIRES a GPU type (untyped
  `--gres=gpu:1` is rejected at NCSU), CANNOT OR types, and does not accept GPU model
  names as `--constraint` features (TRAP T18). `pick_gpu_type.py` recovers the intent
  at submit time by asking `sinfo` which acceptable type has the most free GPUs --
  scoped to the lane's own partition and its legal type list; `--gpu TYPE` overrides
  it (with a warning if that type is illegal in the current lane). It can never block
  a submission: on any failure it warns and prints the first type of the list it was
  handed, which keeps the fallback lane-correct.

  Its parsing was validated against real `sinfo -N -O` output from login04 on
  2026-08-27 -- free counts for all nine GPU types matched the `si --gpus` Avail column
  exactly. It skips any node whose state carries a trailing non-letter flag, which
  covers the documented ones (`*`, `~`, `#`, `$`, `@`) and the undocumented `mixed-`
  seen on this cluster.

`--gres` also gives the job a whole GPU to itself (TRAP T16). NCSU configures no
`shard`/`mps` GRES types, so one whole physical GPU with cgroup device isolation
should be what we get. That was inference from an absence rather than anything NCSU
documents -- so `run_marker.sh` logs `nvidia-smi` right after its CUDA assertion, and
**job 658992 (2026-08-27) confirmed it**: an L40S at `0MiB / 46068MiB`, 0%
utilization, `No running processes found`. A whole, uncontended card, so no
GPU-sharing setting is needed and `--exclusive` (whole node) is not required. The
dump stays in the script as standing evidence; if a co-tenant ever appears in it, add
`--exclusive` and accept the longer wait. The 101-page acceptance run (job 659014)
showed the same clean card a second time. (Why this matters: under LSF a shared GPU
let a co-tenant OOM marker job 507791; see `notes/lsf-legacy/lsf-traps.md`.)

### Measured throughput and resource use

Two Slurm runs of the same paper give a clean linear fit for marker under
`--force_ocr`: **~0.021 min/page marginal, ~0.6 min fixed** (marker's own timer, 37.7 s
for 3 pages and 163.2 s for 101). Job-level overhead -- conda activation, the CUDA
assertion, `marker_postprocess.py` -- adds roughly 20 s on top.

| Metric | Measured on 101 pages | Requested | Utilization |
| - | - | - | - |
| Wall | 3:01 | `--time=00:41:00` | 7% |
| Peak RSS | 8.38 GB | `--mem=32G` | 26% |
| CPU | ~1.2 of 8 cores busy | `--cpus-per-task=8` | 15% |

**All three requests are deliberately left as they are.** At `RATE_MIN_PER_PAGE=0.25`
the 120-minute short-lane cutoff is not reached until ~420 pages, so the padding costs
no lane placement; a GPU share on these nodes is ~125 GB and ~16 cores, so neither the
memory nor the CPU request delays scheduling; and the failure modes are asymmetric --
a `TIMEOUT` or Slurm's hard OOM-kill (TRAP T17) loses the whole run, while an
over-request is free. Trim only if queue waits grow (they were 3 s and 21 s on
2026-08-27).

Note also that marker's output is **not reproducible run to run** -- see README TRAP
T23. If you need two runs to be comparable, pin the hardware with `--gpu TYPE`.

---

## marker vs docling: when to use which

Both convert PDFs to Markdown on the A100. They are kept as separate tools because
they have different strengths, NOT because one replaces the other:

- For BORN-DIGITAL academic PDFs (clean embedded text layer), docling already
  produced near-perfect tables. marker's edge there is modest.
- marker's real differentiators are inline-math -> LaTeX and often cleaner
  reading order on multi-column layouts. Reach for marker when those matter, or
  to cross-check a hard table/figure page against docling's output.
- marker's headline accuracy feature, `--use_llm` (a Gemini/Ollama pass that
  merges cross-page tables and cleans math), needs network + an API key and is
  therefore NOT usable on the offline compute node. Without it, the marker-vs-
  docling table-quality gap is narrower than marker's benchmarks suggest.

OCR: `--force_ocr` is ON BY DEFAULT in `convert_pdf_marker.sh`. It discards the
PDF text layer and OCRs every page with Surya's recognizer, which turns INLINE math
into compilable `$...$` LaTeX and eliminates page-anchor / `<sup>`/`<sub>` clutter.
The regression is that force_ocr can DROP code listings and garble footnote markers.
Pass `--no-force-ocr` for papers whose value is in code listings, or scanned pages
where OCR character-substitution risk is a concern. (See the force_ocr section of
`docling_vs_marker_comparison.md` for the full evidence and trade-off.)

---

## After the job: check and right-size

```bash
squeue -j <jobid> -l    # while pending or running
seff <jobid>            # CPU + memory efficiency in one line -- right-size from this
sacct -j <jobid> --format=JobID,State,ExitCode,Elapsed,MaxRSS,ReqMem
```

Hazel appends its own resource-usage summary to the tail of the `.out` file, so often
no command is needed at all.

- State `TIMEOUT` -> you hit the wall-time limit; raise `OVERHEAD_MIN` /
  `RATE_MIN_PER_PAGE` in the driver.
- State `OUT_OF_MEMORY` -> raise `--mem` in `run_marker.sh`. Slurm enforces it
  (TRAP T17).
- State `FAILED` / non-zero exit -> a program error; read the `.err` file in the artifacts folder
  (`<stem>_marker_artifacts/<jobid>.err`, next to the source PDF).
- The job prints `CUDA available: True` once it is on the A100 node. `True` only
  means torch sees the GPU; marker uses it via `TORCH_DEVICE=cuda` (set in the
  script). If it prints `False`, the job hard-aborts rather than running on CPU.
- A "missing model" error on the (offline) GPU node means a weight was not
  prefetched -- re-run `setup_marker.sh` on a login node, then resubmit.

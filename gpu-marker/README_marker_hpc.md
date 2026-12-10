---
header-includes:
  - \usepackage{amsmath}
---

# Example: running a GPU tool (marker) on NCSU's Hazel cluster

These scripts convert academic PDFs to Markdown with
[marker](https://github.com/datalab-to/marker) on a Hazel GPU node, under Slurm. They
work for us, but they are **examples to adapt or learn from, not a supported tool**.
Most of what they show applies to any GPU program on Hazel: building the environment,
working without a network, choosing a GPU type, sizing the request and checking that
the job really worked.

We built this with a focus on "born-digital" PDFs (files created on a computer, such as a
journal article or a working paper) and on getting the text and math right. It might not
be the right tool for true scans of paper documents, or if your priority is extracting
data from tables.

For general guidance on GPU jobs on the HPC, see
[Running GPU jobs](https://github.com/rpguiteras/HPC/wiki/Running-GPU-jobs) on the Wiki.

Limits, prices and measurements below carry the date they were read. NCSU changes the
GPU limits without notice, so check the current ones with `check_gpu_limits.sh`.

**Contents:** [Files](#files) | [What to change first](#what-to-change-first) |
[Using the scripts](#using-the-scripts) | [How the driver decides](#how-the-driver-decides) |
[Lessons](#lessons) | [Submit errors](#submit-errors-and-pending-reasons) |
[How the requests were sized](#how-the-requests-were-sized) |
[Software versions](#software-versions) | [After the job](#after-the-job)

---

## Files

| File | What it does | What it illustrates |
| - | - | - |
| `setup_marker.sh` | Run once on a login node. Builds the conda environment, installs PyTorch and marker, downloads the models. | A pinned environment outside home; downloading everything an offline job needs, then testing it with the network blocked |
| `convert_pdf_marker.sh` | The driver, and the script you run. Counts pages, sizes the request, chooses a partition and GPU type, submits one job per PDF. | Computing `sbatch` options from the input; testing a request before submitting it |
| `run_marker.sh` | The Slurm job script. The driver submits it; do not submit it yourself. | Checks before and after the real work, so that a failed run cannot look like a success |
| `pick_gpu_type.py` | Ranks GPU types by how many you could start on now. | Reading Slurm's limits and usage from a script. Not specific to marker |
| `check_gpu_limits.sh` | Prints your accounts, the GPU limits, current usage and your GPU jobs. Submits nothing. | The first thing to run when a GPU submit fails |
| `marker_postprocess.py` | Moves the figures and fixes the image links in the Markdown. | Keeping text processing in Python, out of the job script |
| `pdf_page_labels.py` | Finds each page's printed number, for `--page-comments`. | -- |
| `classify_output_diff.py` | Sorts the differences between two conversions of one PDF. | Comparing output that is never identical twice |

---

## What to change first

- **Paths.** The scripts put the environment and models in
  `/usr/local/usrapps/$GROUP/$USER`. Your group needs a usrapps directory. The path is
  set on the `USRAPPS=` line of `setup_marker.sh`, `run_marker.sh` and
  `convert_pdf_marker.sh`. Change all three together.
- **Account.** GPU jobs are charged to `<your_unity_id>_gpu`. Run
  `bash check_gpu_limits.sh` to see whether you have that account. If yours has another
  name, set `MARKER_ACCOUNT`.
- **Environment name.** `env_marker312` appears in the same three scripts.
- **GPU types.** `SHORT_GPU_TYPES` and `GENERAL_GPU_TYPES` in the driver list the types
  that *marker* runs on. Another program may need more GPU memory or a newer PyTorch
  build, so make your own lists.
- **Time, memory and cores.** The constants at the top of the driver come from
  measuring marker on economics papers. For another program, measure again (see
  [How the requests were sized](#how-the-requests-were-sized)).

To reuse only the GPU selection, take `pick_gpu_type.py` and set `MARKER_GPU_TYPES`,
`MARKER_GPU_PARTITIONS` and `MARKER_GPU_QOS`.

---

## Using the scripts

Set up once, on a login node (it only installs and downloads):

```bash
bash setup_marker.sh
```

Then, also on a login node:

```bash
bash convert_pdf_marker.sh path/to/paper.pdf              # submit one job
bash convert_pdf_marker.sh --dry-run path/to/paper.pdf    # show the decision, do not submit
bash convert_pdf_marker.sh 'papers/*.pdf'                 # one job per PDF
bash convert_pdf_marker.sh --gpu h100 path/to/paper.pdf   # insist on one GPU type
bash convert_pdf_marker.sh --pages 10-25 path/to/paper.pdf
```

The header of `convert_pdf_marker.sh` documents every option. Results appear next to the
PDF:

```
paper.pdf
paper_marker.md                  the converted paper
paper_marker_artifacts/          figures, raw Markdown, job logs
    <jobid>.out, <jobid>.err     what the job printed
    <jobid>.seff                 time, CPU and peak memory, written after the job ends
```

`--force_ocr` is on by default: marker reads every page as an image instead of using the
PDF's text layer. In our tests on economics papers this gave the best inline math and the
cleanest prose, but it can drop code listings and garble footnote markers. Use
`--no-force-ocr` for papers with a lot of code.

---

## How the driver decides

1. **Pages.** It counts the PDF's pages on the login node.
2. **Time, memory and cores** for $p$ pages:
   $\lceil 15 + 0.25\,p \rceil$ minutes,
   $\max(16, \lceil 2\,(6 + 0.045\,p) \rceil)$ GB, and 4 cores. For example, 100 pages
   gets 40 minutes and 21 GB.
3. **Lane**, meaning a partition and QOS pair (a QOS is a named set of limits):

   | Estimated time | Request | Time limit |
   | - | - | - |
   | up to 120 min (about 420 pages) | `--partition=gpu_partners --qos=short_gpu` | 2 hours |
   | longer | `--partition=gpu --qos=gpu` | 3 days |

   `gpu_partners` is made up of idle GPUs that belong to partner groups and are open to
   everyone.
4. **GPU type.** `pick_gpu_type.py` drops the types the QOS forbids and ranks the rest by
   how many GPUs you could start on: free on the nodes, within the limits for all users
   and for you, minus your own jobs already waiting for that type.
5. **Test.** It asks the scheduler about each type in that order with
   `sbatch --test-only` and takes the first one accepted. This takes about a second and
   queues nothing.
6. **Submit**, followed by a tiny second job that waits for the first to end and records
   its peak memory.

The options the driver passes on the `sbatch` command line override the `#SBATCH` lines
in `run_marker.sh`, which are only fallbacks.

*Not yet tested at scale:* counting your own waiting jobs (step 4) is meant to spread a
large batch across GPU types. We wrote it after our last large batch, so no real batch has
exercised it yet.

---

## Lessons

The comments in the scripts refer to these by number.

**1. A GPU limit of 0 means forbidden, not unlimited, and the limits change.** Each QOS
sets a limit per GPU type. A type that is not listed has no limit of its own. In August
2026 `short_gpu` allowed 20 l40s and no h100 or h200; by 2 November it was the reverse,
and every l40s request failed while `sinfo` showed 15 of them idle. Read the limits when
you submit; do not write them into a script. Choose the lane first, then the GPU type,
because each lane allows different types.

**2. You must name exactly one GPU type.** `--gres=gpu:1` is rejected on Hazel, types
cannot be combined ("l40s or h100"), and GPU models are not valid `--constraint` values.
If your program runs on several types, choose one at submit time, as `pick_gpu_type.py`
does. `--gres=gpu:TYPE:1` gives you a whole GPU, so you do not need `--exclusive`.

**3. An idle GPU is not always one you can use.** The QOS also limits how many GPUs *all*
users together may hold. On 8 December 2026 `short_gpu` allowed 8 l40s in total, out of
about 88 on the nodes. `squeue` will not show you this, because on Hazel it lists only
your own jobs. Use:

```bash
scontrol show assoc_mgr flags=qos qos=short_gpu
```

In the `GrpTRES` line, `gres/gpu:l40s=8(6)` means a limit of 8 with 6 in use. Sometimes
the scheduler refuses a type for no visible reason, so `sbatch --test-only` is the final
check.

**4. Cores and memory work differently from LSF.** For one multithreaded process, ask for
`--ntasks=1 --cpus-per-task=N`; `--ntasks=N` means N separate processes. Set thread counts
from `$SLURM_CPUS_PER_TASK`, not `$SLURM_NTASKS`. Slurm enforces `--mem`: a job that goes
over is killed (state `OUT_OF_MEMORY`).

**5. GPU nodes have no internet, so download everything first.** That includes the small
extras, not just the main model. marker also fetches a font, and our early jobs spent
minutes trying to download it. Check on the login node with the network blocked; setting
`HTTPS_PROXY=http://127.0.0.1:9` is an easy way. A successful `import` proves little; load
the model.

**6. Keep environments, models and caches out of home.** Home has a 15 GB quota. Use
`/usr/local/usrapps` and `conda create -p <path>`. Check that your tool obeys the cache
setting you use: marker's downloader ignores `XDG_CACHE_HOME` and `HF_HOME`, and obeys only
`MODEL_CACHE_DIR`. Without it, 3 GB went into home.

**7. Pin the versions.** A plain `pip install marker-pdf` now gets version 2, which runs its
GPU model through Docker, and Hazel does not offer Docker. Installing PyTorch first is not
enough either, because a later `pip install` can replace it. Use a pip constraints file, and
check the versions after installing. Install PyTorch with `--index-url`, not
`--extra-index-url`, which lets pip take a different build from PyPI.

**8. `conda activate` can silently do nothing.** If you submit from a shell where the
environment is already active, the job inherits that setting, and activation can leave the
base Python first on the path. In the job, activate `base` first, then your environment,
then check `command -v python`. With `set -eu`, wrap `module load` and `conda activate` in
`set +eu` ... `set -eu`, because they can trip on it. On the login node, the driver avoids
the problem by calling the environment's Python by its full path.

**9. Check the output, not the job state.** One of our early jobs crashed on a missing
package and still reported success. The job script checks that PyTorch sees the GPU before
starting, checks marker's exit code, and checks that the output file exists.

**10. The driver, the job and the Python program are separate processes.** `sbatch` returns
as soon as the job is queued, so anything that needs the results must be the job's last
step, or a second job with `--dependency`. Only variables that you `export` reach the
Python program.

**11. Small syntax traps.**

- `sbatch script.sh` takes the script as an argument. Do not use `<`, as `bsub` did.
- In log names the job number is `%j`, in lower case.
- Write times as `HH:MM:SS`. Slurm reads `0:59` as 59 seconds.
- Slurm does not create the log folder. If it does not exist, the job fails and leaves no
  log.
- Scripts need Unix (LF) line endings. A script saved on Windows with CRLF fails with
  `bad interpreter`.

**12. The output differs from run to run.** marker uses neural networks, and close calls can
go either way, especially on different GPU types. After changing something, do not expect an
empty `diff`. Run `classify_output_diff.py` and look for missing blocks or errors that all
go in one direction.

---

## Submit errors and pending reasons

Start with `bash check_gpu_limits.sh`. Add `--test` to ask the scheduler about every
candidate type.

| Message | Meaning | What to do |
| - | - | - |
| `QOSMaxGRESPerUser` at submit, with no GPU jobs running | The QOS sets that GPU type to 0 | Use an allowed type |
| `QOSMaxGRESPerUser` at submit, with jobs running | This job would put you over your own limit | Wait, or use another type |
| `Requested node configuration is not available` | The scheduler cannot place that request there, even if `sinfo` shows idle GPUs | Try another type |
| `Invalid qos specification` | Usually the wrong account | Add `--account=<your_unity_id>_gpu` |
| Rejected with `--gres=gpu:1` | No GPU type given | Name one: `--gres=gpu:a10:1` |
| Pending: `QOSGrpGRES` | All users together have reached the limit for that type | Wait, or cancel and resubmit with another type |
| Pending: `QOSMaxGRESPerUser` | Your own running jobs fill your limit | Wait |
| Pending: `ReqNodeNotAvail, May be reserved for other job` | The node is being held for a higher-priority job | Wait; it usually clears in minutes |

---

## How the requests were sized

We measured 229 completed jobs (3 to 384 pages, on l40s, h200 and a10 GPUs, all with
`--force_ocr`), then set each request well above the worst case:

| Resource | Measured, for $p$ pages | Request | Smallest margin |
| - | - | - | - |
| Time | about $97 + 3.8\,p$ seconds on an a10, the slowest type | $\lceil 15 + 0.25\,p \rceil$ min | 3.1x |
| Memory | about $4.7 + 0.032\,p$ GB; at most 18.2 GB | $\max(16, \lceil 2\,(6 + 0.045\,p) \rceil)$ GB | 2.25x |
| Cores | typically about 1 busy; at most 1.41 | 4 | 2.8x |

The reasoning carries over to other programs:

- **Start generous, measure, then trim.** `seff <jobid>` (login nodes only) and `sacct` give
  the numbers. The driver's follow-up job saves them for every run.
- **Leave a wide margin on time.** A job that reaches its time limit loses all its work. We
  saw no sign that asking for less time made jobs start sooner. What did matter was staying
  under the 2-hour limit of the short lane.
- **Short jobs need a fixed allowance.** Loading the models took 20 to 140 seconds
  depending on the node, so our tightest job was a short one, not the longest.
- **Unused memory and cores are not free.** They did not delay our jobs, but Hazel counts
  them against your fairshare priority: 1 unit per core and 0.25 per GB, next to 18 for an
  a10, 40 for an l40s or 120 for an h200 (`gpu_partners`, December 2026). Moving from 8
  cores and 32 GB to 4 and 16 cut the charge by 24% on an a10 and 14% on an l40s.
- **The GPU type is the largest part of the charge.** If your program runs well on a small
  GPU, use one.

---

## Software versions

| Package | Version | Why |
| - | - | - |
| Python | 3.12 | |
| marker-pdf, surya-ocr | 1.10.2, 0.17.1 | The last versions we tested that need no Docker (Lesson 7) |
| torch, torchvision | 2.7.1, 0.22.1 | marker needs torch 2.7.0 or later |
| CUDA build | cu118 | The lowest CUDA build of torch 2.7, so it runs on the widest range of drivers (450 or later) |

The cu118 build has no support for the newest cards (`rtx_6000_pro`), so the GPU lists leave
them out, along with the old p100, gtx_1080 and rtx_2080 cards. marker needs only about 5 GB
of GPU memory. We have run it on a10, a30, l40s, h100 and h200, but not yet on l40 or a100.

Give each tool its own environment. Programs like this pin PyTorch and related packages to
versions that rarely agree.

marker's `--use_llm` option needs a network connection, so it does not work on the GPU
nodes.

---

## After the job

```bash
squeue -j <jobid> -l      # while it waits or runs
seff <jobid>              # afterwards, on a login node
sacct -j <jobid> --units=G --format=JobID,State,ExitCode,Elapsed,MaxRSS,ReqMem
```

- `TIMEOUT`: raise `OVERHEAD_MIN` or `RATE_MIN_PER_PAGE` in the driver.
- `OUT_OF_MEMORY`: raise the `MEM_*` constants in the driver.
- `FAILED`: read `<jobid>.err` in the artifacts folder.
- A missing-model error: run `setup_marker.sh` again on a login node.
- `CUDA available: False`: the job stops instead of running on the CPU. Try another GPU type
  or node.

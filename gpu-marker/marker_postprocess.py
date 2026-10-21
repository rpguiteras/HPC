#!/usr/bin/env python3
###############################################################################
# marker_postprocess.py -- relocate marker_single's output into the repo's
# naming convention, as a STANDALONE script called by run_marker.sh.
#
# marker_single writes its output to  <workdir>/<stem>/<stem>.md  with the
# extracted figures (and a *_meta.json) as sibling files in that same folder.
# We want the repo convention instead. The figures, AND the raw markdown, go into
# the artifacts folder; only the final <stem>_marker.md sits next to the PDF:
#
#     <stem>_marker_artifacts/<stem>_marker_raw.md   the markdown (this script writes it; RAW_MD)
#     <stem>_marker_artifacts/                       the figures (this script moves them here; ART_DIR)
#
# The image links are rewritten to the `<stem>_marker_artifacts/<figure>` form,
# which resolves correctly from the final md beside the PDF (the deliverable). The
# raw copy lives one level down inside the folder, so those same links do not
# resolve when viewed FROM there -- raw is an archival/diff copy, not the deliverable.
#
# Because the figures move into a subfolder, the markdown's relative image links
# (e.g. `![](_page_0_Figure_1.jpeg)`) must be rewritten to point into it. Doing
# that rewrite in shell/sed is exactly the fragile-string-handling the repo warns
# about (README TRAP T3), so it lives here in committed Python instead. We only
# rewrite a link when its target was actually one of the moved files, so prose
# and external (http) links are never touched.
#
# Reads from the environment (exported by run_marker.sh):
#   MARKER_SRC_DIR  -- the <workdir>/<stem> folder marker wrote (required)
#   RAW_MD          -- absolute path of the <stem>_marker_raw.md to write (required)
#   ART_DIR         -- absolute path of the <stem>_marker_artifacts/ folder (required)
#   PAGE_COMMENTS   -- "1" to rewrite page separators to <!-- page NN --> (optional)
#   PAGE_LABELS_JSON -- sidecar list of labels, required when PAGE_COMMENTS=1
###############################################################################

import os
import json
import re
import sys
import shutil
import pathlib

SRC_DIR = pathlib.Path(os.environ["MARKER_SRC_DIR"])
RAW_MD = pathlib.Path(os.environ["RAW_MD"])
ART_DIR = pathlib.Path(os.environ["ART_DIR"])

if not SRC_DIR.is_dir():
    sys.exit(f"ERROR: MARKER_SRC_DIR={SRC_DIR} is not a directory -- marker_single "
             "did not produce its expected <stem>/ output folder.")

# Locate the markdown marker wrote (exactly one .md in the folder).
mds = sorted(SRC_DIR.glob("*.md"))
if not mds:
    sys.exit(f"ERROR: no .md found in {SRC_DIR} -- marker produced no markdown.")
src_md = mds[0]

# Move every non-markdown file (figures + the *_meta.json) into the artifacts
# folder, remembering the figure filenames so we can rewrite their links.
ART_DIR.mkdir(parents=True, exist_ok=True)
moved = set()
for item in SRC_DIR.iterdir():
    if item.is_file() and item.suffix.lower() != ".md":
        shutil.move(str(item), str(ART_DIR / item.name))
        moved.add(item.name)

art_base = ART_DIR.name  # relative prefix; md and artifacts are siblings next to the PDF

# Rewrite `](target)` links whose target is a bare filename we just moved.
_LINK = re.compile(r"\]\(([^)]+)\)")


def _reprefix(m: "re.Match[str]") -> str:
    target = m.group(1).strip()
    if "/" not in target and "://" not in target and target in moved:
        return f"]({art_base}/{target})"
    return m.group(0)


text = src_md.read_text(encoding="utf-8")
text = _LINK.sub(_reprefix, text)

# --page-comments: rewrite marker's native --paginate_output separator
# ("{N}" + 48 dashes, N = 0-based page id) to <!-- page LABEL -->, LABEL looked up in
# the sidecar the driver wrote (pdf_page_labels.py). Done before RAW_MD is written, so
# raw and final (a copy of raw) both get it. A WARN, not a failure, on a count mismatch
# (marker can drop a blank page); an id with no label falls back to id + 1.
if os.environ.get("PAGE_COMMENTS") == "1":
    labels = json.loads(pathlib.Path(os.environ["PAGE_LABELS_JSON"]).read_text(encoding="utf-8"))
    _SEP = re.compile(r"^[ \t]*\{?(\d+)\}?[ \t]*\n?-{48}[ \t]*$", re.MULTILINE)

    def _page_comment(m: "re.Match[str]") -> str:
        i = int(m.group(1))
        return f"<!-- page {labels[i] if i < len(labels) else i + 1} -->"

    text, n_sep = _SEP.subn(_page_comment, text)
    print(f"[marker_postprocess] page comments: {n_sep} separator(s) rewritten "
          f"({len(labels)} page(s) expected)", flush=True)
    if n_sep != len(labels):
        print("WARNING: page separator count != page count -- check the output.",
              file=sys.stderr, flush=True)

RAW_MD.parent.mkdir(parents=True, exist_ok=True)
RAW_MD.write_text(text, encoding="utf-8")
print(f"[marker_postprocess] {src_md.name} -> {RAW_MD.name} "
      f"({len(moved)} file(s) -> {art_base}/)", flush=True)

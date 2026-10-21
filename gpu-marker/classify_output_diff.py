#!/usr/bin/env python3
"""Classify the diff between two marker (or docling / nougat) markdown outputs.

WHY THIS EXISTS
---------------
The obvious acceptance test for a scheduler port is `diff new old` expecting an
empty result, since the conversion flags did not change.  That test is WRONG for
these tools, and the marker Slurm port is where we found out: job 659014's output
differed from the LSF-era output of the same PDF in 109 hunks / 190 changed
line-pairs, none of it caused by the port.  These are neural models, and near-tie
decisions -- heading level, a `g` vs `q` subscript, whether a figure panel is a
figure or a caption -- fall differently between runs, especially on different GPU
models.  See README TRAP T23.

So the acceptance question is not "is the diff empty" but "is anything in the diff
shaped like a scheduler problem" -- truncation at a page boundary, a missing tail,
whole blocks gone, every error leaning the same direction.  This script sorts the
changed lines into buckets so that question can actually be answered.

USAGE
-----
    python marker/classify_output_diff.py NEW.md OLD.md

Read the output top down:

  * Any `add` / `delete` hunks at all, or differing line counts, mean whole blocks
    appeared or vanished -- that IS scheduler-shaped, investigate.
  * The named buckets are cosmetic: same content, different rendering.
  * The OTHER bucket is what needs human eyes.  Check whether its errors go in BOTH
    directions (nondeterminism, benign) or all one way (systematic, investigate).

Image links are normalized before comparison because the artifacts directory is
named after the `--output` stem, so it MUST differ between two runs with different
stems.  That is not a difference in the conversion.
"""

import difflib
import io
import re
import sys

BS = chr(92)  # backslash, kept out of literals so quoting can never mangle it


def strip_heading(s):
    return re.sub(r"^#{1,6}\s*", "", s).strip()


def norm_link(s):
    """Blank out the artifacts-dir name: it tracks --output, not the conversion."""
    return re.sub(r"!\[\]\([^)/]*_(?:marker|docling|nougat)_artifacts/", "![](ART/", s)


def norm_math(s):
    """Collapse LaTeX spellings that render identically."""
    s = s.replace(BS + "left", "").replace(BS + "right", "")
    s = re.sub(r"\{([A-Za-z0-9])\}", r"\1", s)      # _{g} -> _g
    s = s.replace(BS + "upsilon", "v")              # upsilon vs v
    s = s.replace(BS + ",", " ").replace(BS + ";", " ")
    return re.sub(r"\s+", "", s)


def classify(x, y):
    if x == y:
        return "image link: artifacts-dir name only (expected, not a difference)"
    if strip_heading(x) == strip_heading(y):
        return "heading level only"
    if norm_math(x) == norm_math(y):
        return "math spelling / spacing only"
    if "<sup>" in x or "<sup>" in y:
        return "footnote-marker garbling (known --force_ocr issue)"
    if re.sub(r"\s+", "", x) == re.sub(r"\s+", "", y):
        return "whitespace only"
    if x.replace("*", "") == y.replace("*", ""):
        return "italics markers only"
    if "|" in x and "|" in y:
        return "table cell rendering"
    return "OTHER"


def main(new_path, old_path):
    a = io.open(new_path, encoding="utf-8").read().split("\n")
    b = io.open(old_path, encoding="utf-8").read().split("\n")

    print("NEW: %s  (%d lines)" % (new_path, len(a)))
    print("OLD: %s  (%d lines)" % (old_path, len(b)))
    if len(a) != len(b):
        print("\n!! LINE COUNTS DIFFER -- whole blocks were added or lost.")
        print("   That is scheduler-shaped. Investigate before accepting.")

    sm = difflib.SequenceMatcher(None, a, b, autojunk=False)
    structural = {"insert": 0, "delete": 0}
    pairs = []
    for tag, i1, i2, j1, j2 in sm.get_opcodes():
        if tag in structural:
            structural[tag] += max(i2 - i1, j2 - j1)
        elif tag == "replace":
            for k in range(max(i2 - i1, j2 - j1)):
                pairs.append((
                    i1 + k + 1,
                    norm_link(a[i1 + k]) if i1 + k < i2 else "",
                    norm_link(b[j1 + k]) if j1 + k < j2 else "",
                ))

    print("\nstructural: %d line(s) added, %d line(s) deleted"
          % (structural["insert"], structural["delete"]))
    if structural["insert"] or structural["delete"]:
        print("  !! non-zero -- see the warning above.")
    print("changed line-pairs: %d\n" % len(pairs))

    cats, examples = {}, {}
    for n, x, y in pairs:
        c = classify(x, y)
        cats[c] = cats.get(c, 0) + 1
        examples.setdefault(c, []).append((n, x, y))

    for c in sorted(cats, key=lambda k: -cats[k]):
        print("%5d  %s" % (cats[c], c))

    other = examples.get("OTHER", [])
    print("\n===== OTHER bucket (%d) -- these need human eyes =====" % len(other))
    print("Ask: do the errors go BOTH ways (nondeterminism, benign) or all one way")
    print("(systematic, investigate)?  And is any of it real content loss?\n")
    for n, x, y in other:
        print("--- line %d  (new %+d chars) ---" % (n, len(x) - len(y)))
        print("  NEW: %s" % x[:240])
        print("  OLD: %s" % y[:240])
        print("")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2])

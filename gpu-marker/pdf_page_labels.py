#!/usr/bin/env python3
###############################################################################
# pdf_page_labels.py -- work out the page number to print for each page of a PDF,
# for convert_pdf_marker.sh --page-comments. Writes a JSON list of strings, element
# i = label of the i-th page of the CONVERTED range (marker's page id i, which
# restarts at 0 under --pages N-M).
#
# usage: pdf_page_labels.py PDF START END OUT.json     (START/END 1-based, inclusive)
#
# Run on the ORIGINAL pdf (not the --pages subset) so the printed numbers and the
# fallback both refer to the real document. Label source, per page:
#   1. the PDF's own /PageLabels, if it defines any non-trivial ones;
#   2. a number printed in the top/bottom band of the page text layer, accepted only
#      when it agrees with the dominant (printed - pdf_page) offset across the range
#      (rejects stray years/volume numbers in headers);
#   3. fallback: the 1-based page number in the ORIGINAL pdf.
# Scanned PDFs have no text layer and so always end up on 3. Roman numerals are only
# found via source 1.
###############################################################################

import json
import re
import sys
from collections import Counter

import pypdfium2 as pdfium

BAND = 0.12  # fraction of page height searched at the top and at the bottom
_NUM = re.compile(r"^\d{1,4}$")


def pdf_labels(pdf, idxs):
    """PDF /PageLabels for the 0-based indices, or None if absent or trivial."""
    out = []
    for i in idxs:
        try:
            if hasattr(pdf, "get_page_label"):
                lab = pdf.get_page_label(i)
            else:
                lab = pdf[i].get_label()
        except Exception:
            return None
        out.append((lab or "").strip())
    if all(l == "" or l == str(i + 1) for l, i in zip(out, idxs)):
        return None
    return out


def band_candidates(page):
    """Integers printed in the top/bottom band of the page, as a set of ints."""
    w, h = page.get_size()
    tp = page.get_textpage()
    found = set()
    for bottom, top in ((h * (1 - BAND), h), (0, h * BAND)):
        text = tp.get_text_bounded(0, bottom, w, top) or ""
        for line in text.splitlines():
            toks = line.split()
            if not toks or len(line) > 80:
                continue
            for tok in (toks[0], toks[-1]):
                if _NUM.match(tok):
                    found.add(int(tok))
    return found


def main():
    pdf_path, start, end, out_path = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
    pdf = pdfium.PdfDocument(pdf_path)
    idxs = list(range(start - 1, end))
    fallback = [str(i + 1) for i in idxs]

    labels = pdf_labels(pdf, idxs)
    source = "PDF /PageLabels"
    if labels is not None:
        labels = [l or f for l, f in zip(labels, fallback)]
    else:
        cands = [band_candidates(pdf[i]) for i in idxs]
        votes = Counter((n - (i + 1)) for i, c in zip(idxs, cands) for n in c)
        labels, source = list(fallback), "fallback (PDF page order)"
        if votes:
            offset, support = votes.most_common(1)[0]
            if support >= min(2, len(idxs)):
                labels = [str(i + 1 + offset) if (i + 1 + offset) in c else f
                          for i, c, f in zip(idxs, cands, fallback)]
                source = f"printed numbers (offset {offset:+d}, {support} page(s) agree)"

    with open(out_path, "w", encoding="utf-8") as fh:
        json.dump(labels, fh)
    print(f"[pdf_page_labels] {len(labels)} page(s) from {source}: "
          f"{labels[0]}..{labels[-1]} -> {out_path}", flush=True)


if __name__ == "__main__":
    main()

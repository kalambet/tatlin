"""Score lexical edits and matched-word attribution using frozen reference IDs."""

import argparse
import itertools
import json
import statistics
import unicodedata
from collections import Counter
from pathlib import Path


def norm(text):
    word = unicodedata.normalize("NFC", text).lower()
    return "".join(
        c
        for i, c in enumerate(word)
        if c.isalnum()
        or (
            c in "-'"
            and 0 < i < len(word) - 1
            and word[i - 1].isalnum()
            and word[i + 1].isalnum()
        )
    )


def lexical(rows):
    return [
        dict(row, unit=clean)
        for row in rows
        for part in row["text"].split()
        if (clean := norm(part))
    ]


def align(ref, hyp):
    # Deterministic minimum edit path. Prefer a diagonal in ties.
    n, m = len(ref), len(hyp)
    cost = [list(range(m + 1))]
    for i, word in enumerate(ref, 1):
        row = [i]
        for j, guess in enumerate(hyp, 1):
            row.append(
                min(
                    cost[-1][j - 1] + (word["unit"] != guess["unit"]),
                    row[-1] + 1,
                    cost[-1][j] + 1,
                )
            )
        cost.append(row)
    i, j = n, m
    matched, edits = {}, Counter(S=0, D=0, I=0)
    while i or j:
        if (
            i
            and j
            and cost[i][j]
            == cost[i - 1][j - 1] + (ref[i - 1]["unit"] != hyp[j - 1]["unit"])
        ):
            if ref[i - 1]["unit"] == hyp[j - 1]["unit"]:
                matched[i - 1] = hyp[j - 1]
            else:
                edits["S"] += 1
            i, j = i - 1, j - 1
        elif i and cost[i][j] == cost[i - 1][j] + 1:
            edits["D"] += 1
            i -= 1
        else:
            edits["I"] += 1
            j -= 1
    return dict(edits, reference=n, matches=len(matched)), matched


def turn_map(ref, turns):
    # Freeze a single assignment from reference word intervals and VBx turns.
    # This is an automatic mapping until a human confirms it.
    labels = sorted({t["speaker"] for t in turns})
    speakers = sorted({w["speaker"] for w in ref})
    overlap = Counter()
    for w in ref:
        for t in turns:
            overlap[t["speaker"], w["speaker"]] += max(
                0, min(w["end"], t["end"]) - max(w["start"], t["start"])
            )
    candidates = speakers + [None] * max(0, len(labels) - len(speakers))
    if len(candidates) > 8:
        raise ValueError(
            "Provide a reviewed label mapping for more than eight speakers"
        )
    best = max(
        itertools.permutations(candidates, len(labels)),
        key=lambda a: sum(overlap[label, s] for label, s in zip(labels, a)),
    )
    return {label: s for label, s in zip(labels, best) if overlap[label, s] > 0}


def score(path, inputs, mappings, anchors=None):
    def load(file):
        return json.loads(file.read_text())

    ref = lexical(load(inputs / (path.name + ".ref.json")))
    core = load(path / "coreml/decode.json")
    mlx = load(path / "mlx/transcript.json")
    a1 = lexical([{"text": s["text"]} for s in mlx["segments"]])
    a2 = lexical([{"text": core["text"]}])
    result = {
        "mlx": align(ref, a1)[0],
        "coreml": align(ref, a2)[0],
        "timingIssues": core["issues"],
        "coremlWords": len(core["words"]),
    }
    if core["issues"] or not (path / "replay/a3.json").exists():
        return result
    variants = [lexical(load(path / f"replay/a{k}.json")) for k in (1, 2, 3)]
    assert [w["unit"] for w in variants[1]] == [w["unit"] for w in variants[2]]
    result["timedLexicalCoverage"] = [len(variants[1]), len(a2)]
    if not ref or "speaker" not in ref[0]:
        return result
    turns = load(path / "turns/turns.json")["turns"]
    reviewed = path.name in mappings
    mapping = mappings[path.name] if reviewed else turn_map(ref, turns)
    result.update(mapping=mapping, mappingReviewed=reviewed)
    matched = [align(ref, h)[1] for h in variants]
    common = set.intersection(*(set(m) for m in matched))

    def scores(ids, arms):
        return {
            "n": len(ids),
            "wrong": [
                sum(
                    mapping.get(matched[k][i]["speaker"]) != ref[i]["speaker"]
                    for i in ids
                )
                for k in arms
            ],
        }

    overlap = {
        i
        for i, w in enumerate(ref)
        if any(
            v["speaker"] != w["speaker"]
            and v["start"] < w["end"]
            and w["start"] < v["end"]
            for v in ref
        )
    }
    switches = {
        i for i in range(1, len(ref)) if ref[i - 1]["speaker"] != ref[i]["speaker"]
    }
    result["common"] = scores(common, [0, 1, 2])
    ids = set(matched[1])
    result["timingControl"] = {
        tag: scores(group, [1, 2])
        for tag, group in [
            ("all", ids),
            ("overlap", ids & overlap),
            ("turnChange", ids & switches),
        ]
    }
    result["boundaryMAE_median_seconds"] = {
        key: statistics.median(abs(w[key] - ref[i][key]) for i, w in matched[1].items())
        if ids
        else None
        for key in ("start", "end")
    }
    if anchors is not None:
        selected = anchors.get(path.name, {})
        pairs = [
            (word, selected[ref[i]["id"]])
            for i, word in matched[1].items()
            if ref[i].get("id") in selected
        ]
        result["handTimed"] = {
            "annotated": len(selected),
            "matched": len(pairs),
            "medianAbsoluteErrorSeconds": {
                key: statistics.median(abs(w[key] - anchor[key]) for w, anchor in pairs)
                if pairs
                else None
                for key in ("start", "end")
            },
        }
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    parser.add_argument("inputs", type=Path)
    parser.add_argument(
        "--mappings", type=Path, help="Reviewed per-clip VBx to reference speaker map"
    )
    parser.add_argument(
        "--anchors",
        type=Path,
        help="Reviewed clip-relative word times by clip and reference word ID",
    )
    a = parser.parse_args()
    mappings = json.loads(a.mappings.read_text()) if a.mappings else {}
    anchors = json.loads(a.anchors.read_text()) if a.anchors else None
    report = {
        p.name: score(p, a.inputs, mappings, anchors)
        for p in sorted(a.run.iterdir())
        if p.is_dir()
        and (p / "coreml/decode.json").exists()
        and (p / "mlx/transcript.json").exists()
    }
    print(json.dumps(report, indent=2))

"""Shuffle completed notes and export model-free review copies and a private key."""

import argparse
import hashlib
import json
import secrets
from pathlib import Path


def make_packet(a, b, out, reference):
    fixtures = [
        json.loads((run / "manifest.json").read_text())["fixtures"] for run in (a, b)
    ]
    if fixtures[0] != fixtures[1]:
        raise ValueError("Transcript or reference differs between runs")
    if hashlib.sha256(reference.read_bytes()).hexdigest() != fixtures[0].get(
        reference.name
    ):
        raise ValueError("Review reference differs from the frozen one")
    out.mkdir(mode=0o700, parents=False, exist_ok=False)
    reviews = out / "review"
    reviews.mkdir()
    entries = []
    signature = None
    for run in (a, b):
        for file in sorted(run.glob("rep-*/notes.json")):
            data = json.loads(file.read_text())
            task = json.dumps(data["attempts"][0]["messages"], sort_keys=True).encode()
            identity = hashlib.sha256(task).hexdigest()
            if signature is not None and identity != signature:
                raise ValueError("Initial task messages differ")
            signature = identity
            attempt = data["attempts"][data["selected"]]
            entries.append((file, attempt))
    if (
        len(list(a.glob("rep-*/notes.json"))) != 3
        or len(list(b.glob("rep-*/notes.json"))) != 3
    ):
        raise ValueError("Three successful repetitions per checkpoint required")
    secrets.SystemRandom().shuffle(entries)
    key = {}
    for i, (path, attempt) in enumerate(entries, 1):
        label = f"sample-{i}"
        (reviews / (label + ".md")).write_text(attempt["answer"])
        key[label] = str(path)
    (out / "key.json").write_text(
        json.dumps({"taskSHA256": signature, "paths": key}, indent=2)
    )
    transcript = json.loads((a / "frozen-input.json").read_text())["transcript"]
    (reviews / "transcript.txt").write_text(
        "\n".join(
            f"{i:03d}  {line}" for i, line in enumerate(transcript.splitlines(), 1)
        )
    )
    (reviews / "reference.json").write_bytes(reference.read_bytes())
    scorecard = [
        "# Meeting notes review",
        (
            "Read the [transcript](transcript.txt) and [human reference](reference.json). "
            "Score each sample independently. Count the sale price, international market and "
            "production cost cap wherever they occur. Count the three assigned actions with "
            "their correct owners. Record factual coverage separately from correct placement "
            "under Decisions or Actions. For any invented action, owner, identity or decision, "
            "cite the relevant transcript line or explain the missing evidence. Distinguish "
            "brainstorming from commitments and check the language and any negations."
        ),
        (
            "| Sample | Decisions /3 | Owned actions /3 | Missing or misplaced | "
            "Unsupported claims and line references |"
        ),
        "|---|---|---|---|---|",
    ]
    for label in key:
        scorecard.append(f"| [{label}]({label}.md) | | | | |")
    (reviews / "README.md").write_text(
        "\n\n".join(scorecard[:2]) + "\n\n" + "\n".join(scorecard[2:]) + "\n"
    )
    print(reviews)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("baseline", "candidate", "output"):
        p.add_argument(name, type=Path)
    p.add_argument("--reference", type=Path)
    a = p.parse_args()
    reference = a.reference or a.baseline.parent.parent / "inputs/notes-reference.json"
    make_packet(a.baseline, a.candidate, a.output, reference)

"""Exercise the actual replay executable on a known speaker boundary."""

import json
import subprocess
import sys
import tempfile
from pathlib import Path

from score import align, lexical


def check(binary):
    subprocess.run([binary, "check-assembly"], check=True)

    def put(path, data):
        path.write_text(json.dumps(data))

    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        for directory in ("mlx", "coreml"):
            (folder / directory).mkdir()
        words = [
            {"text": "Go", "start": 0, "end": 0.4},
            {"text": "now.", "start": 0.6, "end": 1},
        ]
        turns = {
            "turns": [
                {"start": 0, "end": 0.5, "speaker": "A"},
                {"start": 0.5, "end": 1, "speaker": "B"},
            ],
            "embeddings": {},
        }
        put(folder / "turns.json", turns)
        put(
            folder / "coreml/decode.json",
            {"text": "Go now.", "tokens": [], "words": words, "issues": []},
        )
        span = {"text": "Go now.", "start": 0, "end": 1}
        put(folder / "mlx/transcript.json", {"segments": [dict(**span, words=[span])]})
        subprocess.run(
            [binary, "replay", folder, folder / "turns.json", folder / "replay"],
            check=True,
        )
        a1, a2, a3 = [
            json.loads((folder / f"replay/a{i}.json").read_text()) for i in (1, 2, 3)
        ]
        assert [x["speaker"] for x in a2] == ["A", "B"]
        assert [x["speaker"] for x in a3] == [x["speaker"] for x in a1] == ["A", "A"]
        assert [x["text"] for x in a2] == [x["text"] for x in a3]
        ref = lexical([{"text": "Öl\nёж -"}])
        counts, _ = align(ref, lexical([{"text": "ol\tёж. да"}]))
        assert counts == {"S": 1, "D": 0, "I": 1, "reference": 2, "matches": 1}
        assert align([], ref)[0]["I"] == 2
        print("Passed two-speaker replay and lexical edit checks")


if __name__ == "__main__":
    check(sys.argv[1])

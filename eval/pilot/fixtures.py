"""Prepare the documented public development fixtures in a private directory."""

import argparse
import json
import re
import subprocess
import wave
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path
from urllib.parse import urlsplit


def store(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")


def ami(root):
    annotated = []
    segments = []
    key = "{http://nite.sourceforge.net/}id"
    with zipfile.ZipFile(root / "ami.zip") as archive:
        for speaker in "ABCD":
            prefix = f"ES2002a.{speaker}"
            words = list(ET.fromstring(archive.read(f"words/{prefix}.words.xml")))
            by_id = {w.get(key): i for i, w in enumerate(words)}
            for w in words:
                if w.tag == "w" and w.get("punc") != "true" and w.text:
                    annotated.append(
                        {
                            "text": w.text,
                            "speaker": speaker,
                            "id": w.get(key),
                            "start": float(w.get("starttime")),
                            "end": float(w.get("endtime")),
                        }
                    )
            for seg in ET.fromstring(archive.read(f"segments/{prefix}.segments.xml")):
                surface = []
                for child in seg:
                    ids = re.findall(r"id\(([^)]+)\)", child.get("href", ""))
                    if ids:
                        for w in words[by_id[ids[0]] : by_id[ids[-1]] + 1]:
                            if w.tag == "w" and w.text:
                                surface.append(w.text)
                if surface:
                    text = re.sub(r"\s+([,.!?])", r"\1", " ".join(surface))
                    segments.append(
                        (float(seg.get("transcriber_start")), f"{speaker}: {text}")
                    )
        summary = ET.fromstring(archive.read("abstractive/ES2002a.abssumm.xml"))
        store(
            root / "notes-reference.json",
            {
                group.tag: [{"id": s.get(key), "text": s.text} for s in group]
                for group in summary
            },
        )
    store(
        root / "notes-input.json",
        {
            "transcript": "\n".join(line for _, line in sorted(segments)),
            "roster": ["Laura", "David", "Andrew", "Craig"],
            "language": "English",
            "priorContext": None,
        },
    )
    for clip, start, end in [("introductions", 50, 105), ("discussion", 675, 735)]:
        with wave.open(str(root / "ES2002a.wav")) as audio:
            assert audio.getnchannels() == 1 and audio.getframerate() == 16000
            audio.setpos(start * 16000)
            with wave.open(str(root / f"{clip}.wav"), "wb") as target:
                target.setparams(audio.getparams())
                target.writeframes(audio.readframes((end - start) * 16000))
        ref = [
            dict(w, start=w["start"] - start, end=w["end"] - start)
            for w in sorted(annotated, key=lambda w: w["start"])
            if start <= w["start"] and w["end"] <= end
        ]
        store(root / f"{clip}.ref.json", ref)


def fleurs(root):
    # Four public validation sentences per mixed-language file. Every boundary is
    # a deliberate splice. The annotated text supports WER only.
    for clip, order in [
        ("de-ru", [("de_de", 0), ("de_de", 1), ("ru_ru", 0), ("ru_ru", 1)]),
        ("ru-de", [("ru_ru", 2), ("ru_ru", 3), ("de_de", 2), ("de_de", 3)]),
    ]:
        ref = []
        with wave.open(str(root / f"{clip}.wav"), "wb") as out:
            out.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
            for lang, index in order:
                row = json.loads((root / f"fleurs-{lang}.json").read_text())["rows"][
                    index
                ]["row"]
                url = row["audio"][0]["src"]
                asset = urlsplit(url)
                revision = "70bb2e84b976b7e960aa89f1c648e09c59f894dd"
                expected = f"/assets/google/fleurs/--/{revision}/--/{lang}/validation/{index}/audio/audio.wav"
                if (
                    asset.scheme != "https"
                    or asset.hostname != "datasets-server.huggingface.co"
                    or asset.path != expected
                ):
                    raise ValueError(
                        f"Unexpected audio asset for {lang} validation row {index}"
                    )
                raw = root / f"{lang}-{index}.wav"
                subprocess.run(
                    ["curl", "-fsSL", url, "-o", str(raw)],
                    check=True,
                )
                pcm = subprocess.check_output(
                    [
                        "ffmpeg",
                        "-v",
                        "error",
                        "-i",
                        str(raw),
                        "-ac",
                        "1",
                        "-ar",
                        "16000",
                        "-f",
                        "s16le",
                        "-",
                    ]
                )
                out.writeframes(pcm + bytes(16000))  # half-second silence
                ref.extend(
                    {"text": w, "source": f"{lang}/validation/{index}"}
                    for w in row["raw_transcription"].split()
                )
        store(root / f"{clip}.ref.json", ref)


def silence(root):
    with wave.open(str(root / "silence.wav"), "wb") as out:
        out.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
        out.writeframes(bytes(30 * 16000 * 2))
    store(root / "silence.ref.json", [])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    args = parser.parse_args()
    ami(args.root)
    fleurs(args.root)
    silence(args.root)

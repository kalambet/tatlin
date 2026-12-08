"""Run each workload in a fresh process and retain immutable input identities."""

import argparse
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import time
import uuid
from pathlib import Path

PILOT = Path(__file__).resolve().parent
REPO = PILOT.parents[1]
MODELS = {
    "mlx": "parakeet-tdt-0.6b-v3",
    "coreml": "fluid/parakeet-tdt-0.6b-v3",
    "turns": "fluid/speaker-diarization",
    "baseline": "Qwen3-30B-A3B-Instruct-2507-MLX-8bit",
    "candidate": "Qwen3.8-27B-8bit",
}


def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def write(path, data):
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n")


def invoke(binary, mode, source, model, output, manifest):
    began = time.monotonic()
    log = output.with_suffix(".log")
    with log.open("xb") as stream:
        result = subprocess.run(
            ["/usr/bin/time", "-l", binary, mode, source, model, output],
            check=False,
            stdout=stream,
            stderr=subprocess.STDOUT,
        )
    stats = log.read_text(errors="replace")
    peak = re.search(r"(\d+)\s+peak memory footprint", stats)
    manifest["attempts"].append(
        {
            "mode": mode,
            "output": str(output.relative_to(manifest["root"])),
            "code": result.returncode,
            "elapsedSeconds": time.monotonic() - began,
            "peakFootprintBytes": int(peak[1]) if peak else None,
            "files": {f.name: digest(f) for f in output.glob("*.json")},
        }
    )
    write(Path(manifest["root"]) / "manifest.json", manifest)
    return result.returncode == 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workload", choices=["speech", "baseline", "candidate"])
    parser.add_argument("scratch", type=Path)
    parser.add_argument(
        "--clips", nargs="+", default=["introductions", "discussion", "de-ru", "ru-de"]
    )
    parser.add_argument("--notes", default="notes-input.json")
    parser.add_argument("--repetitions", type=int, default=3)
    args = parser.parse_args()
    if args.repetitions < 1:
        parser.error("--repetitions must be positive")
    if any(Path(name).name != name or name in {"", ".", ".."} for name in args.clips):
        parser.error("Use a clip basename from the inputs directory")
    base = args.scratch.resolve()
    inp, models = base / "inputs", base / "models"
    binary = base / "derived/Build/Products/Release/TatlinPilot"
    os.umask(0o077)
    run = base / "runs" / (args.workload + "-" + uuid.uuid4().hex[:12])
    run.mkdir(parents=True)
    modes = ["mlx", "coreml", "turns"] if args.workload == "speech" else [args.workload]
    manifest = {
        "root": str(run),
        "host": platform.platform(),
        "machine": subprocess.check_output(
            ["sysctl", "-n", "machdep.cpu.brand_string", "hw.memsize"], text=True
        ).splitlines(),
        "xcode": subprocess.check_output(
            ["xcodebuild", "-version"], text=True
        ).splitlines(),
        "git": subprocess.check_output(
            ["git", "-C", REPO, "rev-parse", "HEAD"], text=True
        ).strip(),
        "binary": digest(binary),
        "lock": digest(PILOT / "Package.resolved"),
        "models": {},
        "fixtures": {},
        "attempts": [],
    }
    print(run, flush=True)
    write(run / "manifest.json", manifest)
    for mode in modes:
        manifest["models"][mode] = json.loads(
            (models / MODELS[mode] / "pilot-identity.json").read_text()
        )
    write(run / "manifest.json", manifest)
    if args.workload != "speech":
        source = inp / args.notes
        manifest["fixtures"][source.name] = digest(source)
        reference = inp / "notes-reference.json"
        if reference.exists():
            manifest["fixtures"][reference.name] = digest(reference)
        shutil.copyfile(source, run / "frozen-input.json")
        manifest["settings"] = {
            "temperature": 0.3,
            "topP": 0.9,
            "maxTokens": 3000,
            "enableThinking": False
            if args.workload == "candidate"
            else "instruct checkpoint",
            "stopReason": (
                "native completion"
                if args.workload == "candidate"
                else "unknown (ChatSession.respond)"
            ),
            "repairLimit": 1,
        }
        write(run / "manifest.json", manifest)
        for rep in range(args.repetitions):
            if not invoke(
                binary,
                args.workload,
                run / "frozen-input.json",
                models / MODELS[args.workload],
                run / f"rep-{rep + 1}",
                manifest,
            ):
                raise SystemExit("Worker failed; see private log and manifest")
        return
    manifest["settings"] = {
        "audio": "16 kHz mono in-person",
        "ownerIntervals": [],
        "coremlLanguageHint": None,
        "mlxLanguage": "adapter default (English)",
        "coremlEncoder": "v3 int8",
        "emissionDelayFrames": os.environ.get("TDT_EMISSION_DELAY_FRAMES", "1"),
    }
    for name in args.clips:
        source = inp / (name + ".wav")
        ref = inp / (name + ".ref.json")
        manifest["fixtures"][name] = {
            "audio": digest(source),
            "reference": digest(ref) if ref.exists() else None,
        }
        write(run / "manifest.json", manifest)
        clip = run / name
        clip.mkdir()
        ok = []
        for mode in modes:
            directory = models / "fluid" if mode == "turns" else models / MODELS[mode]
            ok.append(invoke(binary, mode, source, directory, clip / mode, manifest))
        if all(ok):
            invoke(
                binary,
                "replay",
                clip,
                clip / "turns/turns.json",
                clip / "replay",
                manifest,
            )
    if any(attempt["code"] != 0 for attempt in manifest["attempts"]):
        raise SystemExit("Speech worker failed; see private log and manifest")


if __name__ == "__main__":
    main()

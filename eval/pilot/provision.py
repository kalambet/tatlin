"""Fetch the pilot's public, revision-pinned assets. Verify bytes before installing."""

import argparse
import fnmatch
import hashlib
import json
import subprocess
from pathlib import Path
from urllib.parse import quote


def curl(url, *args):
    return subprocess.check_output(
        [
            "curl",
            "--fail",
            "--silent",
            "--show-error",
            "--location",
            "--retry",
            "3",
            *args,
            url,
        ]
    )


def verify(path, entry):
    if not path.is_file() or path.stat().st_size != entry["size"]:
        return None
    sha = hashlib.sha256()
    blob = hashlib.sha1(f"blob {entry['size']}\0".encode())
    with path.open("rb") as stream:
        while chunk := stream.read(8 * 1024 * 1024):
            sha.update(chunk)
            if "lfs" not in entry:
                blob.update(chunk)
    good = (
        sha.hexdigest() == entry["lfs"]["sha256"]
        if "lfs" in entry
        else blob.hexdigest() == entry["blobId"]
    )
    return sha.hexdigest() if good else None


def provision(root, repo, revision, patterns):
    meta = json.loads(
        curl(f"https://huggingface.co/api/models/{repo}/revision/{revision}?blobs=true")
    )
    if meta["sha"] != revision:
        raise ValueError(f"Unexpected revision for {repo}")
    name = repo.split("/")[1]
    folder = (
        root / "fluid" / name.removesuffix("-coreml")
        if repo.startswith("FluidInference/")
        else root / name
    )
    folder.mkdir(exist_ok=True, parents=True)
    hashes = {}
    for entry in meta["siblings"]:
        name = entry["rfilename"]
        if not any(fnmatch.fnmatchcase(name, pattern) for pattern in patterns):
            continue
        path = folder / name
        if not path.resolve().is_relative_to(folder.resolve()):
            raise ValueError(name)
        digest = verify(path, entry)
        if digest is None:
            path.parent.mkdir(exist_ok=True, parents=True)
            partial = path.with_suffix(path.suffix + ".partial")
            if partial.exists() and partial.stat().st_size >= entry["size"]:
                partial.unlink()
            curl(
                f"https://huggingface.co/{repo}/resolve/{revision}/{quote(name)}",
                "--continue-at",
                "-",
                "--output",
                str(partial),
            )
            digest = verify(partial, entry)
            if digest is None:
                raise ValueError(f"Integrity failure for {repo}/{name}")
            partial.replace(path)
        hashes[name] = digest
    if not hashes:
        raise ValueError(f"No matching files for {repo}")
    (folder / "pilot-identity.json").write_text(
        json.dumps({"repo": repo, "revision": revision, "sha256": hashes}, indent=2)
        + "\n"
    )
    print(f"Verified {repo} ({len(hashes)} files)", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("repos", nargs="*")
    args = parser.parse_args()
    lock = json.loads(Path(__file__).with_name("models.json").read_text())
    for repo in args.repos or lock:
        provision(args.root, repo, *lock[repo])

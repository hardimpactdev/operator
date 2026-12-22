#!/usr/bin/env python3
"""Fills in or checks whisper/Resources/models.json, the pinned model manifest.

The manifest lists every model Operator downloads: its Hugging Face repo and pinned revision, and per
file the size, SHA-256 and the Hugging Face cache blob name (the LFS SHA-256 for weights, the git
blob SHA-1 for small files). operator-stt (Download.swift) verifies every downloaded file against
it, whichever server sent it; scripts/publish-models.sh uploads exactly these files.

  python3 scripts/model-manifest.py                 # fill sizes and hashes from the Hub
  python3 scripts/model-manifest.py --check         # the committed manifest matches the Hub
  python3 scripts/model-manifest.py --cache <hub>   # also hash a local cache's copies (models/huggingface/hub)
  python3 scripts/model-manifest.py --manifest <file>   # another manifest in the same format

To pin a new model or revision: edit key, name, role, repo, revision (and mirror or url) and the file
paths, then run it without arguments. Small files are downloaded to hash them; weights use the Hub's LFS metadata.
A model with a "url" (not on the Hub, e.g. a conversion of Operator's own on cdn.nckrtl.com) is hashed by downloading
each file from <url>/<path>; its blob name is the SHA-256.
"""
import argparse, hashlib, json, sys, urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "whisper/Resources/models.json"
HUB = "https://huggingface.co"


def fetch(url):
    request = urllib.request.Request(url, headers={"User-Agent": "operator-model-manifest"})
    with urllib.request.urlopen(request, timeout=60) as response:
        return response.read()


def url_files(model):
    files = []
    for entry in model["files"]:
        request = urllib.request.Request(f"{model['url'].rstrip('/')}/{entry['path']}", headers={"User-Agent": "operator-model-manifest"})
        digest, size = hashlib.sha256(), 0
        with urllib.request.urlopen(request, timeout=60) as response:
            for chunk in iter(lambda: response.read(8 << 20), b""):
                digest.update(chunk)
                size += len(chunk)
        files.append({"path": entry["path"], "size": size, "sha256": digest.hexdigest(), "blob": digest.hexdigest()})
    return files


def hub_files(model):
    if model.get("url"):
        return url_files(model)
    tree = json.loads(fetch(f"{HUB}/api/models/{model['repo']}/tree/{model['revision']}?recursive=true"))
    by_path = {item["path"]: item for item in tree if item.get("type") == "file"}
    files = []
    for entry in model["files"]:
        path = entry["path"]
        item = by_path.get(path)
        if item is None:
            sys.exit(f"{path} is missing from {model['repo']} at {model['revision']}")
        if item.get("lfs"):
            files.append({"path": path, "size": item["lfs"]["size"], "sha256": item["lfs"]["oid"], "blob": item["lfs"]["oid"]})
            continue
        body = fetch(f"{HUB}/{model['repo']}/resolve/{model['revision']}/{path}")
        git = hashlib.sha1(b"blob %d\0" % len(body) + body).hexdigest()
        if git != item["oid"] or len(body) != item["size"]:
            sys.exit(f"{model['repo']}/{path}: the Hub's file does not match its tree entry")
        files.append({"path": path, "size": len(body), "sha256": hashlib.sha256(body).hexdigest(), "blob": item["oid"]})
    return files


def check_cache(model, hub):
    """Hashes the files a local Hugging Face cache holds for this revision."""
    snapshot = Path(hub) / ("models--" + model["repo"].replace("/", "--")) / "snapshots" / model["revision"]
    if not snapshot.is_dir():
        print(f"  {model['key']}: not in the local cache")
        return True
    ok = True
    for entry in model["files"]:
        path = snapshot / entry["path"]
        if not path.exists():
            print(f"  {model['key']}/{entry['path']}: not in the local cache")
            continue
        digest = hashlib.sha256()
        with open(path, "rb") as f:
            for chunk in iter(lambda: f.read(8 << 20), b""):
                digest.update(chunk)
        same = digest.hexdigest() == entry["sha256"] and path.stat().st_size == entry["size"]
        ok &= same
        print(f"  {model['key']}/{entry['path']}: local copy {'matches' if same else 'DIFFERS'}")
    return ok


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--check", action="store_true", help="compare with the Hub; change nothing")
    parser.add_argument("--cache", help="a Hugging Face hub cache folder to compare with as well")
    parser.add_argument("--manifest", type=Path, default=MANIFEST, help="the manifest file (default: models.json)")
    args = parser.parse_args()
    path = args.manifest.resolve()
    manifest = json.loads(path.read_text())
    problems = []
    for model in manifest["models"]:
        files = hub_files(model)
        if args.check:
            if files != model["files"]:
                problems.append(f"{model['key']}: the manifest differs from the Hub")
        else:
            model["files"] = files
        total = sum(f["size"] for f in files)
        print(f"{model['key']}: {model['repo']}@{model['revision'][:10]}, {len(files)} files, {total / 1e9:.2f} GB")
        if args.cache and not check_cache(model, args.cache):
            problems.append(f"{model['key']}: a local copy differs")
    if not args.check:
        path.write_text(json.dumps(manifest, indent=2) + "\n")
        print(f"wrote {path.relative_to(ROOT)}")
    if problems:
        sys.exit("\n".join(problems))


if __name__ == "__main__":
    main()

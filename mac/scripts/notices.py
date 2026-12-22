#!/usr/bin/env python3
"""Writes separate notices for the native app and the retained Tauri shell, with
license texts. Settings → About shows it.

  python3 scripts/notices.py          # regenerate (after `bun run native:build`, which fetches
                                      # the Swift packages, and with the Rust crates downloaded)
  python3 scripts/notices.py --check  # fail when the committed file is out of date

Sources: the models and data below (curated: they carry no package metadata), the Swift packages
(build/helper-native/checkouts, whisper/.deps), the native app's packages (DesignKit next to this
repository and its bundled Heroicons), `cargo metadata` (normal dependencies of
Operator on Apple silicon) and the frontend's production dependencies in node_modules.
"""
import argparse
import hashlib
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DESIGN_KIT = (ROOT / "app/DesignKit").resolve() if (ROOT / "app/DesignKit").exists() else ROOT.parent.parent / "design-kit/DesignKit"
NATIVE = ROOT / "app/Resources/third-party-notices.txt"
TAURI = ROOT / "public/third-party-notices.txt"
CARGO_REGISTRY = Path.home() / ".cargo/registry/src"
LICENSE_NAMES = ("LICENSE", "LICENCE", "COPYING", "NOTICE", "LICENSE-MIT", "LICENSE-APACHE", "UNLICENSE")


def mit(holder: str) -> str:
    return f"""MIT License

Copyright (c) {holder}

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
"""


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="replace").strip() + "\n"


def license_files(folder: Path) -> list[Path]:
    if not folder.is_dir():
        return []
    return sorted(p for p in folder.iterdir() if p.is_file() and p.name.upper().startswith(LICENSE_NAMES))


def curated() -> list[dict]:
    """Models, data and vendored code: what it is, where it comes from, its license text."""
    apache = read(ROOT / "whisper/.deps/mlx-swift/Source/Cmlx/metal-cpp/LICENSE.txt")
    mlx_swift = ROOT / "whisper/.deps/mlx-swift"
    acknowledgments = read(mlx_swift / "ACKNOWLEDGMENTS.md")
    acknowledgments = acknowledgments[acknowledgments.find("# Third-Party Software"):]
    return [
        {"name": "Whisper large-v3 Turbo (speech model, downloaded on first use)",
         "source": "OpenAI Whisper (https://github.com/openai/whisper); MLX weights mlx-community/whisper-large-v3-turbo-asr-fp16 (Hugging Face)",
         "license": "MIT", "text": mit("2022 OpenAI")},
        {"name": "MLX, MLX C and MLX Swift (machine learning on Apple silicon; mlx.metallib from the mlx-metal wheel)",
         "source": "https://github.com/ml-explore/mlx-swift (0.32.2), https://github.com/ml-explore/mlx",
         "license": "MIT", "text": read(mlx_swift / "LICENSE") + "\n" + read(mlx_swift / "Source/Cmlx/mlx/LICENSE") + "\n" + read(mlx_swift / "Source/Cmlx/mlx-c/LICENSE")},
        {"name": "Third-party software in MLX (as listed in MLX Swift's ACKNOWLEDGMENTS.md)",
         "source": "https://github.com/ml-explore/mlx-swift/blob/main/ACKNOWLEDGMENTS.md", "license": "various, quoted", "text": acknowledgments},
        {"name": "{fmt} (in MLX)", "source": "https://github.com/fmtlib/fmt", "license": "MIT", "text": read(mlx_swift / "Source/Cmlx/fmt/LICENSE")},
        {"name": "JSON for Modern C++ (in MLX)", "source": "https://github.com/nlohmann/json", "license": "MIT", "text": read(mlx_swift / "Source/Cmlx/json/LICENSE.MIT")},
        {"name": "metal-cpp (in MLX)", "source": "https://developer.apple.com/metal/cpp/", "license": "Apache-2.0", "text": apache},
        {"name": "Silero VAD (pause detection model; FluidAudio's Core ML conversion)",
         "source": "https://github.com/snakers4/silero-vad; https://huggingface.co/FluidInference/silero-vad-coreml",
         "license": "MIT", "text": read(ROOT / "native/Models/silero-vad/LICENSE")},
        {"name": "wordfreq common-word lists (English and Dutch, top 20,000; digits and symbols removed)",
         "source": "wordfreq 3.1.1 by Robyn Speer, https://github.com/rspeer/wordfreq (see its README for the data sources)",
         "license": "CC BY-SA 4.0",
         "text": "This product includes data from wordfreq 3.1.1 (https://github.com/rspeer/wordfreq) by Robyn Speer,\n"
                 "licensed under the Creative Commons Attribution-ShareAlike 4.0 International license\n"
                 "(https://creativecommons.org/licenses/by-sa/4.0/). Operator uses a filtered excerpt\n"
                 "(whisper/Resources/vendor/common_words/common-words.json); that excerpt is shared under the same license.\n"},
        {"name": "stopwords-iso (stop word lists)", "source": "https://github.com/stopwords-iso/stopwords-iso",
         "license": "MIT", "text": read(ROOT / "whisper/Resources/vendor/stopwords_iso/LICENSE")},
        {"name": "SpeakoFlow dictation cleanup (filler-word removal)", "source": (ROOT / "whisper/Resources/vendor/dictation_cleanup/UPSTREAM.md").read_text().splitlines()[0].strip("# ").strip() or "SpeakoFlow",
         "license": "MIT", "text": read(ROOT / "whisper/Resources/vendor/dictation_cleanup/LICENSE")},
        {"name": "Rectangle (window placement code)", "source": "https://github.com/rxhanson/Rectangle (revision 12a9bc79f99abeb86297da3d7436b4489f920fa2)",
         "license": "MIT", "text": read(ROOT / "native/Sources/OperatorNative/ThirdPartyNotices/Rectangle-LICENSE.txt")},
        # Post-processing (Settings → Post-processing) downloads this when chosen. Keep this list
        # in step with the cleanup models of whisper/Resources/models.json (Cleaner.choices).
        {"name": "Qwen3.5 4B (Dictionary decisions, downloaded on Macs with 16 GB or more)",
         "source": "Qwen team, Alibaba Cloud; MLX weights mlx-community/Qwen3.5-4B-MLX-4bit (Hugging Face)", "license": "Apache-2.0", "text": apache},
        # Keep in step with the speech models of whisper/Resources/models.json.
        {"name": "Cohere Transcribe (speech model, downloaded on first use)",
         "source": "Cohere Labs, CohereLabs/cohere-transcribe-2.0; MLX weights mlx-community/cohere-transcribe-2.0-8bit (Hugging Face)",
         "license": "Apache-2.0", "text": apache},
        {"name": "cohere-metal (Metal kernels and encoder structure of the opt-in Metal engine for Cohere Transcribe)",
         "source": "Bradley Farquharson, cohere-metal", "license": "MIT", "text": read(ROOT / "whisper/Sources/CohereMetal/LICENSE-cohere-metal")},
    ]


def swift_packages() -> list[dict]:
    """Swift packages besides those above (swift-numerics for MLX Swift)."""
    found = []
    resolved = json.loads((ROOT / "whisper/Package.resolved").read_text())
    for pin in resolved.get("pins", []):
        name = pin["identity"]
        folder = ROOT / "build/helper-whisper/checkouts" / name
        if not folder.is_dir():
            folder = next((p for p in (ROOT / "build/helper-whisper/checkouts").glob("*") if p.name.lower() == name), folder)
        found.append({"name": f"{name} {pin['state'].get('version', pin['state'].get('revision', ''))}", "source": pin["location"],
                      "license": "see text", "text": "".join(read(p) for p in license_files(folder)) or None})
    return found


def native_app_packages() -> list[dict]:
    """The native app (mac/app): DesignKit, the shared design library, and what it ships. OperatorKit
    (mac/app/Core) has no dependencies."""
    found = [{"name": "DesignKit (the window's controls and layout; Operator's own design library, not third-party)",
              "source": "https://github.com/nckrtl/design-kit (private)", "license": "own", "text": None},
             {"name": "Heroicons, mini solid (icons, in DesignKit)", "source": "https://github.com/tailwindlabs/heroicons",
              "license": "MIT", "text": read(DESIGN_KIT / "Sources/DesignKit/Resources/Heroicons-LICENSE")}]
    return found


def cargo_crates() -> list[dict]:
    metadata = json.loads(subprocess.run(
        ["cargo", "metadata", "--format-version", "1", "--filter-platform", "aarch64-apple-darwin", "--offline"],
        cwd=ROOT / "src-tauri", capture_output=True, text=True, check=True).stdout)
    packages = {p["id"]: p for p in metadata["packages"]}
    nodes = {n["id"]: n for n in metadata["resolve"]["nodes"]}
    root = metadata["resolve"]["root"]
    seen, stack = set(), [root]
    while stack:
        current = stack.pop()
        if current in seen:
            continue
        seen.add(current)
        stack += [d["pkg"] for d in nodes[current]["deps"] if any(k["kind"] is None for k in d["dep_kinds"])]
    seen.discard(root)
    crates = []
    for package in sorted((packages[i] for i in seen), key=lambda p: (p["name"], p["version"])):
        folder = Path(package["manifest_path"]).parent
        files = license_files(folder)
        crates.append({"name": f"{package['name']} {package['version']}", "source": package.get("repository") or f"https://crates.io/crates/{package['name']}",
                       "license": package.get("license") or "see text",
                       # MIT without a license file: the standard text with the crate's authors.
                       "text": "".join(read(p) for p in files) or (mit(", ".join(a.split(" <")[0] for a in package.get("authors", [])) or package["name"] + " authors") if package.get("license") == "MIT" else None)})
    return crates


def npm_packages() -> list[dict]:
    manifest = json.loads((ROOT / "package.json").read_text())
    seen, stack, found = set(), list(manifest["dependencies"]), []
    while stack:
        name = stack.pop()
        if name in seen:
            continue
        seen.add(name)
        folder = ROOT / "node_modules" / name
        meta = json.loads((folder / "package.json").read_text())
        stack += list(meta.get("dependencies", {}))
        found.append({"name": f"{name} {meta['version']}", "source": (meta.get("repository") or {}).get("url", "") if isinstance(meta.get("repository"), dict) else meta.get("repository", ""),
                      "license": meta.get("license", "see text"), "text": "".join(read(p) for p in license_files(folder)) or None})
    return sorted(found, key=lambda p: p["name"])


def render(native: bool) -> str:
    sections = [("Models, data and vendored code", curated()), ("Swift packages", swift_packages())]
    if native:
        sections.append(("Swift packages of the native app (mac/app)", native_app_packages()))
    else:
        sections.extend([("Rust crates (the app; generated from Cargo.lock)", cargo_crates()),
                         ("JavaScript packages (the window)", npm_packages())])
    texts: dict[str, int] = {}
    out = ["Third-party notices for Operator", "", "Operator contains, or downloads when you use them, the components below. Each entry",
           "names its license; the license texts follow, once each, numbered. Generated by",
           "scripts/notices.py; do not edit by hand.", ""]
    body = []
    # A crate without a license file gets the text of another crate with the same license.
    same: dict[str, str] = {}
    for _, items in sections:
        for item in items:
            if item["text"] and item["license"] not in ("see text", "own"):
                same.setdefault(item["license"].replace("/", " OR "), item["text"])
    for _, items in sections:
        for item in items:
            if not item["text"]:
                item["text"] = same.get(item["license"].replace("/", " OR "))
    for title, items in sections:
        out += [title, "-" * len(title)]
        for item in items:
            ref = ""
            if item["license"] == "own":
                out.append(f"- {item['name']}")
                out.append(f"  {item['source']}")
                continue
            if item["text"]:
                key = hashlib.sha256(item["text"].encode()).hexdigest()
                if key not in texts:
                    texts[key] = len(texts) + 1
                    body.append((key, item["text"]))
                ref = f" [text {texts[key]}]"
            else:
                ref = " [standard text of the named license, below]"
            out.append(f"- {item['name']}: {item['license']}{ref}")
            if item["source"]:
                out.append(f"  {item['source']}")
        out.append("")
    # Crates that ship no license file are covered by the standard texts of their SPDX licenses.
    standard = {"MIT": mit("the respective authors"), "Apache-2.0": read(ROOT / "whisper/.deps/mlx-swift/Source/Cmlx/metal-cpp/LICENSE.txt")}
    out += ["License texts", "-------------", ""]
    for number, (key, text) in enumerate(body, 1):
        out += [f"[text {number}]", "", text.rstrip(), "", ""]
    for name, text in ({} if native else standard).items():
        out += [f"[standard text: {name}]", "", text.rstrip(), "", ""]
    return "\n".join(line.rstrip() for line in "\n".join(out).splitlines()).rstrip() + "\n"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    for native, path in [(True, NATIVE), (False, TAURI)]:
        text = render(native)
        if args.check:
            if path.read_text() != text:
                sys.exit(f"{path.relative_to(ROOT)} is out of date: run python3 scripts/notices.py")
        else:
            path.write_text(text)
            print(f"Wrote {path.relative_to(ROOT)} ({len(text.encode())} bytes)")
    if args.check:
        print("Both third-party notices are up to date.")


if __name__ == "__main__":
    main()

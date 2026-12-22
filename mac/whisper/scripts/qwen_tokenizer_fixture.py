"""Writes whisper/Tests/Fixtures/qwen-tokenizer.json: Hugging Face tokenizers' ids for a fixed
set of strings with the Qwen3.5 tokenizer (Operator's cleanup model, Qwen3.5 4B; the family shares
one tokenizer.json), for the QwenTokenizer parity check in whisper-checks.

  python3 qwen_tokenizer_fixture.py <data folder>   (needs `pip install tokenizers`)
"""
import json, sys
from pathlib import Path
from tokenizers import Tokenizer, __version__

HUB = Path(sys.argv[1]) / "models/huggingface/hub"
MODELS = {
    "qwen35-4b": "models--mlx-community--Qwen3.5-4B-MLX-4bit/snapshots/32f3e8ecf65426fc3306969496342d504bfa13f3",
}
TEXTS = [
    "", " ", "  ", "\n", "\n\n", " \n ", "\t", "Hello", " Hello", "Hello world.", "hello  world", "Hello\nworld",
    "I'm sure it's fine, we've done it, they'll see, you'd know, I'D SAY", "DON'T", "'s 't 're",
    "So um I think we should merge to do or APR we could also wait.",
    "Can you check if my Mac is still running the old build?",
    "Ik denk dat we dat morgen moeten doen, want vandaag is het te druk.",
    "Kun je even kijken of de Operator-app nog draait op mijn Mac?",
    "café naïve façade coöperatie België", "café naïve", "Ångström", "ﬁle ﬂow",
    "devbox.local T3 Code (Alpha) Qwen3.5-2B-MLX-4bit mlx-community/whisper-large-v3-turbo",
    "camelCase snake_case kebab-case SCREAMING_CASE v0.0.44-rooms.20260930",
    "12345 3.14159 1,000,000 2026-10-01 10:30 50% €5 $10 #42 @sam",
    "😀 👍🏽 🇳🇱 ✅", "日本語のテキスト", "中文文本", "한국어", "Привет, мир", "Ελληνικά", "עברית", "العربية",
    "<|im_start|>user<|im_end|>", "<think>\n\n</think>", "Text: Reference: Before:",
    "a b", "x​y", "tab\tseparated\tvalues", "line\r\nbreak", "trailing space ", "  leading",
    "Wait... what?!", "“quoted” ‘single’ «guillemets»", "(parens) [brackets] {braces} <angle>",
    "https://github.com/example/operator/pull/12?x=1#y", "user@example.com", "~/Library/Application Support/com.example.operator",
    "if (x) { return y; } // comment", "print(\"hi\")", "a" * 50, "ab" * 40, "Supercalifragilisticexpialidocious",
    "Got it, thanks.", "Understood.", "breakfast limited", "OK, okay, Okay.", "e-mail email E-Mail",
]

out = {"tokenizers": __version__, "texts": TEXTS, "ids": {}}
for key, rel in MODELS.items():
    tok = Tokenizer.from_file(str(HUB / rel / "tokenizer.json"))
    out["ids"][key] = [tok.encode(t, add_special_tokens=False).ids for t in TEXTS]
dest = Path(__file__).resolve().parents[1] / "Tests/Fixtures/qwen-tokenizer.json"
dest.write_text(json.dumps(out, ensure_ascii=False) + "\n")
print(f"wrote {dest} ({len(TEXTS)} texts, tokenizers {__version__})")

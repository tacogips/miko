#!/usr/bin/env python3
"""No model name in production Odin code.

usage: check_names.py ROOT

Scans every production .odin file below ROOT (tests, replays, *_test.odin, vendored
and generated trees excluded). Exit 1 and one "NAME" or "MATCH" line per finding:

NAME   a comment or literal that contains a known model family name;
MATCH  a value whose name contains "model" compared with, searched for or switched
       over a nonempty literal, whatever the literal says.
"""

import re
import sys
from pathlib import Path

SKIP = {"vendor", "tests", "replay", "docs", "scripts"}
MIN_FILES = 55

# Family names. Vendor and executable names (claude, codex, gemini/, openrouter,
# opencode, muse, pi) are not model names and do not match.
NAME = re.compile(
    r"(?i)(?<![a-z0-9])(?:gpt-|chatgpt|o[134]-|composer-|claude-(?!code\b)|opus|sonnet|haiku|fable"
    r"|gemini-|gemma|grok|llama|qwen|mistral|mixtral|deepseek|kimi|glm-|sonar|jev|perplexity"
    r"|typesafe|nova-|titan-|command-r)")

# Reviewed literals that a model value may be compared with: (file, literal).
ALLOWED = {
    ("acp/options.odin", "opencode"),  # default sentinels of the ACP profiles
    ("acp/options.odin", "muse"),
    ("pi_rpc/options.odin", "pi"),  # default sentinel of the Pi driver
    ("cursor/options.odin", "-fast"),  # effort suffix syntax, not a model
    ("httpturn/requests.odin", "."),  # URL dot segments
    ("httpturn/requests.odin", ".."),
}

TOKEN = re.compile(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\\n])*"|`[^`]*`|\'(?:\\.|[^\'\\\n])+\'', re.S)
LIT = r'("(?:\\.|[^"\\\n])*"|`[^`]*`)'
VALUE = r"[\w.]*model\w*(?:\[[^\]\n]*\])?"
MATCH = [
    re.compile(VALUE + r"\s*[!=]=\s*" + LIT, re.I),
    re.compile(LIT + r"\s*[!=]=\s*" + VALUE, re.I),
    re.compile(r"\w*(?:prefix|suffix|contains|index|equal|compare|match|starts|ends)\w*\(\s*" + VALUE + r"\s*,\s*" + LIT, re.I),
]
SWITCH = re.compile(r"\bswitch\s+" + VALUE + r"\s*\{", re.I)


def production(root: Path):
    for path in sorted(root.rglob("*.odin")):
        parts = path.relative_to(root).parts
        if any(p in SKIP or p[0] in "._" for p in parts[:-1]) or path.name.endswith("_test.odin"):
            continue
        yield path


def scan(name: str, text: str):
    found = []
    line = lambda at: text.count("\n", 0, at) + 1
    for token in TOKEN.finditer(text):
        if token[0][0] != "'" and (hit := NAME.search(token[0])):
            found.append(("NAME", line(token.start()), hit[0]))
    # Comments are blanked, not removed, so offsets stay valid.
    code = TOKEN.sub(lambda t: re.sub(r"[^\n]", " ", t[0]) if t[0][:2] in ("//", "/*") else t[0], text)
    for pattern in MATCH:
        for hit in pattern.finditer(code):
            literal = hit[1][1:-1]
            if literal and (name, literal) not in ALLOWED:
                found.append(("MATCH", line(hit.start()), literal))
    for hit in SWITCH.finditer(code):
        found.append(("MATCH", line(hit.start()), "switch"))
    return found


def main() -> int:
    root = Path(sys.argv[1]).resolve()
    count = failures = 0
    for path in production(root):
        count += 1
        name = path.relative_to(root).as_posix()
        for kind, line, what in scan(name, path.read_text()):
            print(f"{kind} {name}:{line}: {what}")
            failures += 1
    if count < MIN_FILES:
        print(f"only {count} production files found below {root}")
        return 2
    print(f"{count} production files, {failures} findings")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())

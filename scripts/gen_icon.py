#!/usr/bin/env python3
"""Generate an image with Google's free-tier Gemini image model.

Usage:
  python3 gen_icon.py "prompt" out.png
Reads GEMINI_API_KEY from the environment or from /Users/wuwu/Documents/work/.env.
"""
import base64
import json
import os
import sys
import urllib.request

MODEL = os.environ.get("GEMINI_IMAGE_MODEL", "gemini-2.5-flash-image")
ENV_FILES = [
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".env"),
    os.path.expanduser("~/.env"),
]


def api_key() -> str:
    key = os.environ.get("GEMINI_API_KEY")
    if key:
        return key
    for env_file in ENV_FILES:
        if not os.path.exists(env_file):
            continue
        with open(env_file) as f:
            for line in f:
                if line.startswith("GEMINI_API_KEY="):
                    return line.split("=", 1)[1].strip().strip('"').strip("'")
    raise SystemExit("GEMINI_API_KEY not found")


def main() -> None:
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    prompt, out = sys.argv[1], sys.argv[2]
    body = {
        "contents": [{"parts": [{"text": prompt}]}],
        "generationConfig": {"responseModalities": ["TEXT", "IMAGE"]},
    }
    req = urllib.request.Request(
        f"https://generativelanguage.googleapis.com/v1beta/models/{MODEL}:generateContent?key={api_key()}",
        data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=180) as resp:
        data = json.load(resp)
    saved = 0
    for cand in data.get("candidates", []):
        for part in cand.get("content", {}).get("parts", []):
            inline = part.get("inlineData") or part.get("inline_data")
            if not inline:
                continue
            blob = base64.b64decode(inline["data"])
            target = out if saved == 0 else out.rsplit(".", 1)[0] + f"_{saved}.png"
            with open(target, "wb") as f:
                f.write(blob)
            saved += 1
            print(target)
    if not saved:
        print(json.dumps(data)[:800], file=sys.stderr)
        raise SystemExit("no image returned")


if __name__ == "__main__":
    main()

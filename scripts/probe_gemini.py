#!/usr/bin/env python3
"""
Gtalkie Gemini API Connectivity & Voice Probe (stdlib-only, zero dependencies).
Reads GEMINI_API_KEY from .env.local (or environment) and never logs the key.
"""

import argparse
import base64
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
import wave
from pathlib import Path

BASE_URL = "https://generativelanguage.googleapis.com/v1beta"
ROOT_DIR = Path(__file__).resolve().parent.parent
ENV_FILE = ROOT_DIR / ".env.local"
OUTPUT_DIR = ROOT_DIR / "probe_output"

SAMPLE_TTS_TEXT = (
    "很多人觉得古罗马的引水渠只是工程奇迹，其实它更像一套精密的古代城市政治系统。"
    "你看，罗马人并不是不懂虹吸原理，而是刻意用重力坡度把水从几十公里外的山泉平稳送进城里，"
    "优先供给公共浴场和喷泉，再分给贵族宅邸。用今天的话说，这就是把 infrastructure 做成了帝国的软实力。"
)

DEFAULT_STYLE = "warm, relaxed, knowledgeable Mandarin podcast host, natural conversational pacing"
DEFAULT_VOICES = ["Sulafat", "Sadaltager", "Aoede"]


def load_api_key() -> str:
    if ENV_FILE.exists():
        for raw_line in ENV_FILE.read_text(encoding="utf-8").splitlines():
            line = raw_line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            if k.strip() == "GEMINI_API_KEY":
                val = v.strip().strip('"').strip("'")
                if val and val != "your_gemini_api_key_here":
                    return val
    env_val = os.environ.get("GEMINI_API_KEY", "").strip()
    if env_val:
        return env_val
    print("ERROR: GEMINI_API_KEY not found in .env.local or environment.", file=sys.stderr)
    print(f"Please put GEMINI_API_KEY=... into {ENV_FILE}", file=sys.stderr)
    sys.exit(1)


def api_request(api_key: str, method: str, path: str, payload: dict | None = None, timeout: int = 120) -> tuple[dict, float]:
    url = f"{BASE_URL}{path}"
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(
        url,
        data=data,
        method=method,
        headers={
            "x-goog-api-key": api_key,
            "Content-Type": "application/json",
        },
    )
    t0 = time.perf_counter()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8")
            elapsed = time.perf_counter() - t0
            return json.loads(raw), elapsed
    except urllib.error.HTTPError as e:
        elapsed = time.perf_counter() - t0
        body = e.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"HTTP {e.code} after {elapsed:.2f}s on {path}: {body[:600]}") from None
    except urllib.error.URLError as e:
        raise RuntimeError(f"Network error on {path}: {e.reason}") from None


def list_models(api_key: str) -> list[dict]:
    models: list[dict] = []
    page_token = None
    while True:
        qs = "?pageSize=200" + (f"&pageToken={page_token}" if page_token else "")
        data, _ = api_request(api_key, "GET", f"/models{qs}", timeout=30)
        models.extend(data.get("models", []))
        page_token = data.get("nextPageToken")
        if not page_token:
            break
    return models


def short_id(model: dict) -> str:
    return model.get("name", "").removeprefix("models/")


def categorize_models(models: list[dict]) -> dict[str, list[dict]]:
    cats = {"flagship": [], "flash": [], "tts": [], "embedding": [], "other": []}
    for m in models:
        mid = short_id(m)
        methods = m.get("supportedGenerationMethods", [])
        low = mid.lower()
        if "tts" in low:
            cats["tts"].append(m)
        elif "embed" in low or "embedContent" in methods:
            cats["embedding"].append(m)
        elif "generateContent" in methods and low.startswith("gemini"):
            if "pro" in low or "ultra" in low or "thinking" in low:
                cats["flagship"].append(m)
            elif "flash" in low:
                cats["flash"].append(m)
            else:
                cats["other"].append(m)
        elif "generateContent" in methods:
            cats["other"].append(m)
    return cats


def pick_best_flagship(flagship: list[dict], flash: list[dict]) -> str | None:
    ids = [short_id(m) for m in flagship]
    # Prefer highest version number, non-deprecated, pro models
    def rank(mid: str) -> tuple:
        nums = [int(x) for x in re.findall(r"\d+", mid)]
        major = nums[0] if len(nums) > 0 else 0
        minor = nums[1] if len(nums) > 1 else 0
        is_preview = 0 if "preview" in mid or "exp" in mid else 1
        is_latest = 1 if "latest" in mid else 0
        return (major, minor, is_latest, is_preview, mid)

    if ids:
        return sorted(ids, key=rank, reverse=True)[0]
    if flash:
        return sorted([short_id(m) for m in flash], key=rank, reverse=True)[0]
    return None


def pick_best_tts(tts_models: list[dict]) -> list[str]:
    ids = [short_id(m) for m in tts_models]
    preferred = [
        "gemini-3.8-flash-tts",
        "gemini-3.8-flash-lite-tts",
        "gemini-3.1-flash-tts-preview",
        "gemini-2.5-flash-preview-tts",
        "gemini-2.5-pro-preview-tts",
    ]
    ordered = [p for p in preferred if p in ids]
    for mid in sorted(ids, reverse=True):
        if mid not in ordered:
            ordered.append(mid)
    return ordered


def probe_grounding_and_thinking(api_key: str, model_id: str) -> None:
    print(f"\n=== 2. Thinking + Google Search Grounding Probe ({model_id}) ===")
    prompt = (
        "请联网查一下近期（2026年）天文或航天领域一个值得聊的进展，用一段约120字的自然中文口语给我讲讲，"
        "不要用列表或Markdown格式。"
    )
    payload = {
        "contents": [{"role": "user", "parts": [{"text": prompt}]}],
        "tools": [{"google_search": {}}],
        "generationConfig": {
            "thinkingConfig": {
                "thinkingLevel": "HIGH",
                "includeThoughts": True,
            }
        },
    }
    try:
        res, elapsed = api_request(api_key, "POST", f"/models/{model_id}:generateContent", payload, timeout=120)
    except RuntimeError as e:
        print(f"  [Info] thinkingLevel=HIGH failed ({str(e)[:180]}), retrying with default thinkingConfig...")
        payload["generationConfig"] = {"thinkingConfig": {"includeThoughts": True}}
        try:
            res, elapsed = api_request(api_key, "POST", f"/models/{model_id}:generateContent", payload, timeout=120)
        except RuntimeError:
            payload.pop("generationConfig", None)
            res, elapsed = api_request(api_key, "POST", f"/models/{model_id}:generateContent", payload, timeout=120)

    cand = (res.get("candidates") or [{}])[0]
    parts = cand.get("content", {}).get("parts", [])
    thought_chars = 0
    answer_chunks = []
    for p in parts:
        if p.get("thought"):
            thought_chars += len(p.get("text", ""))
        elif "text" in p:
            answer_chunks.append(p["text"])
    answer = "".join(answer_chunks).strip()
    usage = res.get("usageMetadata", {})
    gm = cand.get("groundingMetadata", {})
    queries = gm.get("webSearchQueries", [])
    chunks = gm.get("groundingChunks", [])

    print(f"  Latency        : {elapsed:.2f}s")
    print(f"  Thought chars  : {thought_chars}")
    print(f"  Search queries : {queries}")
    print(f"  Sources count  : {len(chunks)}")
    for c in chunks[:4]:
        web = c.get("web", {})
        print(f"    - {web.get('title', 'untitled')} ({web.get('uri', '')[:70]})")
    print(f"  Usage          : {json.dumps(usage, ensure_ascii=False)}")
    print(f"  Answer preview : {answer[:260]}")


def parse_sample_rate(mime_type: str) -> int:
    m = re.search(r"rate=(\d+)", mime_type or "")
    return int(m.group(1)) if m else 24000


def save_audio(audio_bytes: bytes, mime_type: str, out_base: Path) -> tuple[Path, float]:
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    mt = (mime_type or "").lower()
    if "wav" in mt:
        out = out_base.parent / f"{out_base.name}.wav"
        out.write_bytes(audio_bytes)
        with wave.open(str(out), "rb") as wf:
            dur = wf.getnframes() / float(wf.getframerate())
        return out, dur
    if "mpeg" in mt or "mp3" in mt:
        out = out_base.parent / f"{out_base.name}.mp3"
        out.write_bytes(audio_bytes)
        return out, 0.0
    # Default: raw L16 PCM (24kHz, mono, 16-bit)
    rate = parse_sample_rate(mt)
    out = out_base.parent / f"{out_base.name}.wav"
    with wave.open(str(out), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(rate)
        wf.writeframes(audio_bytes)
    dur = len(audio_bytes) / float(rate * 2)
    return out, dur


def probe_tts(api_key: str, model_id: str, voices: list[str], style: str) -> None:
    print(f"\n=== 3. TTS Probe ({model_id}) ===")
    for voice in voices:
        payload_v38 = {
            "contents": [
                {
                    "role": "user",
                    "parts": [
                        {
                            "text": SAMPLE_TTS_TEXT,
                            "speechMetadata": {"style": style},
                        }
                    ],
                }
            ],
            "generationConfig": {
                "responseModalities": ["AUDIO"],
                "speechConfig": {
                    "voiceConfig": {
                        "prebuiltVoiceConfig": {"voiceName": voice}
                    }
                },
            },
        }
        used_mode = "speechMetadata.style"
        try:
            res, elapsed = api_request(api_key, "POST", f"/models/{model_id}:generateContent", payload_v38, timeout=120)
        except RuntimeError as e:
            if "speechMetadata" in str(e) or "400" in str(e):
                used_mode = "plain-text fallback"
                payload_fallback = {
                    "contents": [{"role": "user", "parts": [{"text": SAMPLE_TTS_TEXT}]}],
                    "generationConfig": payload_v38["generationConfig"],
                }
                res, elapsed = api_request(api_key, "POST", f"/models/{model_id}:generateContent", payload_fallback, timeout=120)
            else:
                print(f"  [FAIL] voice={voice}: {e}")
                continue

        cand = (res.get("candidates") or [{}])[0]
        parts = cand.get("content", {}).get("parts", [])
        inline = next((p.get("inlineData") for p in parts if p.get("inlineData")), None)
        if not inline:
            print(f"  [FAIL] voice={voice}: no inlineData in response: {str(res)[:300]}")
            continue

        mime_type = inline.get("mimeType", "audio/L16;rate=24000")
        audio_bytes = base64.b64decode(inline["data"])
        safe_model = model_id.replace("/", "_")
        out_path, dur = save_audio(audio_bytes, mime_type, OUTPUT_DIR / f"{safe_model}_{voice}")
        usage = res.get("usageMetadata", {})
        rtf = elapsed / dur if dur > 0 else 0.0
        print(
            f"  [OK] voice={voice:<12} | mode={used_mode:<20} | latency={elapsed:.2f}s | "
            f"dur={dur:.1f}s (RTF={rtf:.2f}x) | mime={mime_type}"
        )
        print(f"       usage={json.dumps(usage, ensure_ascii=False)}")
        print(f"       saved={out_path}")


def main() -> None:
    parser = argparse.ArgumentParser(description="Gtalkie Gemini API probe")
    parser.add_argument("--chat-model", help="Override flagship model ID for grounding/thinking test")
    parser.add_argument("--tts-model", help="Override TTS model ID")
    parser.add_argument("--voices", nargs="+", default=DEFAULT_VOICES, help="Voices to synthesize")
    parser.add_argument("--style", default=DEFAULT_STYLE, help="speechMetadata.style for Gemini 3.8 TTS")
    parser.add_argument("--models-only", action="store_true", help="Only list available models")
    parser.add_argument("--tts-only", action="store_true", help="Only run TTS probe")
    parser.add_argument("--list-voices", action="store_true", help="Query /v1beta/voices if supported")
    args = parser.parse_args()

    api_key = load_api_key()
    print("=== 1. Listing Available Gemini Models ===")
    models = list_models(api_key)
    cats = categorize_models(models)
    for label, key in [("Flagship / Thinking", "flagship"), ("Flash", "flash"), ("TTS", "tts"), ("Embedding", "embedding"), ("Other generateContent", "other")]:
        print(f"\n[{label}] ({len(cats[key])})")
        for m in cats[key]:
            mid = short_id(m)
            in_lim = m.get("inputTokenLimit", "?")
            out_lim = m.get("outputTokenLimit", "?")
            print(f"  - {mid:<40} in={in_lim} out={out_lim}")

    if args.list_voices:
        print("\n=== Querying /v1beta/voices ===")
        try:
            vdata, _ = api_request(api_key, "GET", "/voices?pageSize=50", timeout=30)
            voices_list = vdata.get("voices", [])
            print(f"  Found {len(voices_list)} voices (showing first 20):")
            for v in voices_list[:20]:
                print(f"  - {v}")
        except RuntimeError as e:
            print(f"  /voices endpoint unavailable: {e}")

    if args.models_only:
        return

    chat_model = args.chat_model or pick_best_flagship(cats["flagship"], cats["flash"])
    tts_candidates = [args.tts_model] if args.tts_model else pick_best_tts(cats["tts"])

    if not args.tts_only:
        if chat_model:
            probe_grounding_and_thinking(api_key, chat_model)
        else:
            print("\n[WARN] No flagship chat model found.")

    if tts_candidates:
        probe_tts(api_key, tts_candidates[0], args.voices, args.style)
        if not args.tts_model and len(tts_candidates) > 1 and "lite" in tts_candidates[1]:
            probe_tts(api_key, tts_candidates[1], [args.voices[0]], args.style)
    else:
        print("\n[WARN] No TTS model found in model list.")


if __name__ == "__main__":
    main()

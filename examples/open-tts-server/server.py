"""A minimal Open TTS Contract server.

Serves GET /v1/info, GET /v1/voices, GET /v1/preview/{voice} and POST /v1/synthesize as described in
docs/open-tts-contract.md. The speech itself comes from a backend: a small class with a list of voices and a
synthesize(text, voice, language) method. Two backends are included:

- "supertonic": the Supertonic 3 model through the `supertonic` package (MIT code, OpenRAIL-M weights).
  Speaks 31 languages with 10 voices. Downloads about 400 MB on first start.
- "tone": a test backend with no model. Each word becomes a short beep, so the client's word highlighting
  can be checked against exact times.

Run:
    pip install -r requirements.txt
    python server.py --host 0.0.0.0 --port 8080

Settings, as options or environment variables:
    --backend   OPEN_TTS_BACKEND   supertonic (default) or tone
    --token     OPEN_TTS_TOKEN     when set, every request must carry "Authorization: Bearer <token>"
    --max-chars OPEN_TTS_MAX_CHARS the longest text one request may carry (default 1000)
"""

from __future__ import annotations

import argparse
import base64
import hmac
import io
import math
import os
import re
import shutil
import struct
import subprocess
import threading
import wave
from dataclasses import dataclass, field
from typing import Optional

import uvicorn
from fastapi import FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse, Response
from pydantic import BaseModel, Field
from starlette.exceptions import HTTPException as StarletteHTTPException

SERVER_VERSION = "1.0"
CONTRACT = "1"


# ---------------------------------------------------------------------------------------------------------
# Backends
# ---------------------------------------------------------------------------------------------------------


@dataclass
class Voice:
    """One voice as listed by GET /v1/voices."""

    id: str
    name: str
    languages: list[str] = field(default_factory=list)
    gender: Optional[str] = None
    description: Optional[str] = None
    timings: bool = False


@dataclass
class Word:
    """A word measured by the engine: where it is in the text (code point index and length) and when it is said."""

    index: int
    length: int
    start: float
    end: float


@dataclass
class Speech:
    """What a backend returns: 16-bit mono PCM, its sample rate, and word times when the engine has them."""

    pcm16: bytes
    sample_rate: int
    words: Optional[list[Word]] = None


class Backend:
    """The part to replace when wrapping another engine.

    voices() lists the voices; synthesize() turns plain text into 16-bit mono PCM. `speed` and `pitch` are
    passed along for engines that can use them; a backend that cannot simply ignores them.
    """

    name = "Backend"
    sample_text = "This is how this voice sounds."

    def voices(self) -> list[Voice]:
        raise NotImplementedError

    def synthesize(self, text: str, voice: str, language: str, speed: float = 1.0, pitch: float = 0.0) -> Speech:
        raise NotImplementedError


class SupertonicBackend(Backend):
    """Supertonic 3 through the `supertonic` package. Gives no word times, so the server estimates them."""

    name = "Supertonic 3"
    voice_names = ["F1", "F2", "F3", "F4", "F5", "M1", "M2", "M3", "M4", "M5"]

    def __init__(self, steps: int = 8) -> None:
        from supertonic import TTS  # imported here so the tone backend works without the package

        self.tts = TTS(auto_download=True)
        self.steps = steps
        self.styles: dict[str, object] = {}
        # The model is used from one request at a time.
        self.lock = threading.Lock()

    def voices(self) -> list[Voice]:
        return [
            Voice(
                id=name.lower(),
                name=f"Voice {name}",
                gender="female" if name.startswith("F") else "male",
                description="Supertonic 3",
            )
            for name in self.voice_names
        ]

    def synthesize(self, text: str, voice: str, language: str, speed: float = 1.0, pitch: float = 0.0) -> Speech:
        name = voice.upper()
        if name not in self.voice_names:
            raise KeyError(voice)
        # Supertonic takes a bare language code such as "uk" or "en", and "na" when the language is unknown.
        lang = base_language(language) or "na"
        with self.lock:
            style = self.styles.get(name)
            if style is None:
                style = self.tts.get_voice_style(voice_name=name)
                self.styles[name] = style
            try:
                samples, _ = self.tts.synthesize(text, voice_style=style, total_steps=self.steps,
                                                 speed=max(0.7, min(2.0, speed)), lang=lang)
            except (ValueError, KeyError):
                # A language the model does not know: let it guess from the text.
                samples, _ = self.tts.synthesize(text, voice_style=style, total_steps=self.steps,
                                                 speed=max(0.7, min(2.0, speed)), lang="na")
        return Speech(pcm16=float_to_pcm16(samples), sample_rate=int(self.tts.sample_rate))


class ToneBackend(Backend):
    """A test engine: one beep per word, with a short gap between words and a longer one at punctuation.

    It gives exact word times, which makes it handy for checking that a client highlights the right words.
    """

    name = "Tone test engine"
    sample_rate = 24000

    def voices(self) -> list[Voice]:
        return [
            Voice(id="low", name="Low tone", gender="neutral", description="Test beeps, 220 Hz", timings=True),
            Voice(id="high", name="High tone", gender="neutral", description="Test beeps, 440 Hz", timings=True),
        ]

    def synthesize(self, text: str, voice: str, language: str, speed: float = 1.0, pitch: float = 0.0) -> Speech:
        if voice not in ("low", "high"):
            raise KeyError(voice)
        frequency = (220.0 if voice == "low" else 440.0) * 2 ** (pitch / 12)
        rate = self.sample_rate
        speed = max(0.5, min(2.0, speed))
        pcm = bytearray()
        words: list[Word] = []
        time = 0.0

        def add(seconds: float, tone: bool) -> None:
            nonlocal time
            count = int(seconds * rate)
            for n in range(count):
                value = 0.0
                if tone:
                    # A soft start and end keeps the beep from clicking.
                    envelope = min(1.0, n / 240, (count - n) / 240)
                    value = 0.3 * envelope * math.sin(2 * math.pi * frequency * n / rate)
                pcm.extend(struct.pack("<h", int(value * 32767)))
            time += count / rate

        position = 0
        for match in WORD_PATTERN.finditer(text):
            between = text[position:match.start()]
            add((0.25 if re.search(r"[.!?;:,]", between) else 0.08) / speed, tone=False)
            start = time
            add((0.06 + 0.05 * len(match.group())) / speed, tone=True)
            words.append(Word(index=match.start(), length=len(match.group()), start=start, end=time))
            position = match.end()
        add(0.1, tone=False)
        return Speech(pcm16=bytes(pcm), sample_rate=rate, words=words)


def make_backend(name: str) -> Backend:
    """Picks the backend by name. Add your own engine here."""
    if name == "supertonic":
        return SupertonicBackend()
    if name == "tone":
        return ToneBackend()
    raise SystemExit(f"Unknown backend: {name}")


# ---------------------------------------------------------------------------------------------------------
# Audio and text helpers
# ---------------------------------------------------------------------------------------------------------

# A word: letters and digits, with apostrophes and hyphens inside it ("don't", "well-known", "п'ять").
WORD_PATTERN = re.compile(r"[^\W_]+(?:['’\-][^\W_]+)*")


def base_language(tag: str) -> str:
    """The bare language of a BCP 47 tag: uk-UA gives uk, pt_BR gives pt."""
    return re.split(r"[-_]", tag.strip().lower(), maxsplit=1)[0] if tag else ""


def float_to_pcm16(samples: object) -> bytes:
    """Float samples from -1 to 1 (a NumPy array of any shape, or a list) as 16-bit little-endian PCM."""
    try:
        import numpy as np

        array = np.asarray(samples, dtype=np.float32).reshape(-1)
        return (np.clip(array, -1.0, 1.0) * 32767).astype("<i2").tobytes()
    except ImportError:
        values = [max(-1.0, min(1.0, float(v))) for v in samples]  # type: ignore[attr-defined]
        return struct.pack(f"<{len(values)}h", *(int(v * 32767) for v in values))


def wav_bytes(pcm16: bytes, sample_rate: int) -> bytes:
    """Mono 16-bit PCM in a WAV file."""
    buffer = io.BytesIO()
    with wave.open(buffer, "wb") as file:
        file.setnchannels(1)
        file.setsampwidth(2)
        file.setframerate(sample_rate)
        file.writeframes(pcm16)
    return buffer.getvalue()


def mp3_bytes(wav: bytes) -> bytes:
    """A WAV file as MP3, through ffmpeg."""
    result = subprocess.run(
        ["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "wav", "-i", "pipe:0",
         "-codec:a", "libmp3lame", "-q:a", "4", "-f", "mp3", "pipe:1"],
        input=wav, capture_output=True, check=True,
    )
    return result.stdout


def utf16_offsets(text: str) -> list[int]:
    """For each code point index i (and one past the end), the UTF-16 offset of that point in the text."""
    offsets = [0]
    for character in text:
        offsets.append(offsets[-1] + (2 if ord(character) > 0xFFFF else 1))
    return offsets


def estimate_words(text: str, duration: float) -> list[Word]:
    """Word times guessed from the length of the words.

    The clip's time is shared out among the words in proportion to their number of characters. These are
    estimates: real speech lingers on some words and pauses at commas, so the times drift within a sentence.
    """
    matches = list(WORD_PATTERN.finditer(text))
    total = sum(len(m.group()) for m in matches)
    if total == 0 or duration <= 0:
        return []
    words = []
    time = 0.0
    for match in matches:
        span = duration * len(match.group()) / total
        words.append(Word(index=match.start(), length=len(match.group()), start=time, end=time + span))
        time += span
    return words


def timing_items(text: str, words: list[Word]) -> list[dict]:
    """Words as contract timings: offsets and lengths in UTF-16 code units of the text."""
    offsets = utf16_offsets(text)
    items = []
    for word in words:
        # A backend may report a word slightly past the text; such words are left out rather than failing.
        if word.index < 0 or word.length < 1 or word.index + word.length > len(text):
            continue
        start = offsets[word.index]
        end = offsets[word.index + word.length]
        items.append({
            "word": text[word.index:word.index + word.length],
            "start": round(word.start, 3),
            "end": round(max(word.end, word.start), 3),
            "offset": start,
            "length": end - start,
        })
    return items


# ---------------------------------------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------------------------------------


class SynthesisRequest(BaseModel):
    text: str
    voice: str
    language: str = ""
    format: Optional[str] = None
    speed: float = Field(default=1.0, ge=0.5, le=2.0)
    pitch: float = Field(default=0.0, ge=-12.0, le=12.0)
    timings: bool = False


class ContractError(Exception):
    """An error answered as {"error": message} with a status code and, for waiting, a Retry-After."""

    def __init__(self, status: int, message: str, retry_after: Optional[int] = None) -> None:
        super().__init__(message)
        self.status = status
        self.message = message
        self.retry_after = retry_after


def error_response(status: int, message: str, retry_after: Optional[int] = None) -> JSONResponse:
    headers = {"Retry-After": str(retry_after)} if retry_after is not None else None
    return JSONResponse({"error": message}, status_code=status, headers=headers)


def create_app(backend: Backend, token: str = "", max_chars: int = 1000, queue: int = 4) -> FastAPI:
    app = FastAPI(title="Open TTS Contract server", version=SERVER_VERSION, docs_url=None, redoc_url=None)
    formats = ["mp3", "wav"] if shutil.which("ffmpeg") else ["wav"]
    voices = {voice.id: voice for voice in backend.voices()}
    previews: dict[str, tuple[bytes, str]] = {}
    # How many requests may be waiting for the engine; more than that get 429.
    slots = threading.BoundedSemaphore(queue)

    @app.exception_handler(ContractError)
    async def contract_error(_: Request, error: ContractError) -> JSONResponse:
        return error_response(error.status, error.message, error.retry_after)

    @app.exception_handler(StarletteHTTPException)
    async def http_error(_: Request, error: StarletteHTTPException) -> JSONResponse:
        message = "Not found." if error.status_code == 404 else str(error.detail)
        return error_response(error.status_code, message)

    @app.exception_handler(RequestValidationError)
    async def validation_error(_: Request, error: RequestValidationError) -> JSONResponse:
        problems = error.errors()
        if problems and problems[0].get("type") == "json_invalid":
            message = "The request body is not valid JSON."
        elif problems:
            where = ".".join(str(part) for part in problems[0].get("loc", ()) if part != "body")
            message = f"Invalid {where}: {problems[0].get('msg', 'bad value')}." if where else "Invalid request."
        else:
            message = "Invalid request."
        return error_response(400, message)

    @app.middleware("http")
    async def check_token(request: Request, call_next):
        if token:
            given = request.headers.get("authorization", "")
            expected = f"Bearer {token}"
            if not hmac.compare_digest(given.encode(), expected.encode()):
                return error_response(401, "The token is missing or wrong.")
        return await call_next(request)

    def speak(text: str, voice: str, language: str, speed: float, pitch: float) -> Speech:
        if not slots.acquire(blocking=False):
            raise ContractError(429, "The server is busy. Try again in a few seconds.", retry_after=3)
        try:
            return backend.synthesize(text, voice, language, speed, pitch)
        except KeyError:
            raise ContractError(404, f"Unknown voice: {voice}")
        except ContractError:
            raise
        except Exception as error:  # the engine failed; say so instead of dropping the connection
            raise ContractError(500, f"The engine failed: {error}")
        finally:
            slots.release()

    def encode(speech: Speech, audio_format: str) -> tuple[bytes, str]:
        wav = wav_bytes(speech.pcm16, speech.sample_rate)
        if audio_format == "mp3":
            try:
                return mp3_bytes(wav), "audio/mpeg"
            except (OSError, subprocess.CalledProcessError):
                raise ContractError(500, "Could not encode MP3.")
        return wav, "audio/wav"

    @app.get("/v1/info")
    def info() -> dict:
        return {
            "name": backend.name,
            "version": SERVER_VERSION,
            "contract": CONTRACT,
            "formats": formats,
            "maxChars": max_chars,
            "features": {"timings": any(voice.timings for voice in voices.values()), "streaming": False, "ssml": False},
        }

    @app.get("/v1/voices")
    def list_voices() -> dict:
        items = []
        for voice in voices.values():
            item: dict = {"id": voice.id, "name": voice.name, "preview": f"/v1/preview/{voice.id}",
                          "timings": voice.timings}
            if len(voice.languages) == 1:
                item["language"] = voice.languages[0]
            elif voice.languages:
                item["languages"] = voice.languages
            if voice.gender:
                item["gender"] = voice.gender
            if voice.description:
                item["description"] = voice.description
            items.append(item)
        return {"voices": items}

    @app.get("/v1/preview/{voice}")
    def preview(voice: str) -> Response:
        if voice not in voices:
            raise ContractError(404, f"Unknown voice: {voice}")
        if voice not in previews:
            language = voices[voice].languages[0] if voices[voice].languages else "en"
            speech = speak(backend.sample_text, voice, language, 1.0, 0.0)
            previews[voice] = encode(speech, formats[0])
        audio, media_type = previews[voice]
        return Response(content=audio, media_type=media_type)

    @app.post("/v1/synthesize")
    def synthesize(body: SynthesisRequest, request: Request) -> Response:
        text = body.text
        if not text.strip():
            raise ContractError(400, "The text is empty.")
        if len(text) > max_chars:
            raise ContractError(413, f"The text is longer than {max_chars} characters.")
        if body.voice not in voices:
            raise ContractError(404, f"Unknown voice: {body.voice}")
        audio_format = body.format or formats[0]
        if audio_format not in formats:
            raise ContractError(415, f"This server cannot make {audio_format}; it makes {', '.join(formats)}.")

        speech = speak(text, body.voice, body.language, body.speed, body.pitch)
        audio, media_type = encode(speech, audio_format)

        if "application/json" not in request.headers.get("accept", "").lower():
            return Response(content=audio, media_type=media_type)

        duration = len(speech.pcm16) / 2 / speech.sample_rate
        result: dict = {
            "audio": base64.b64encode(audio).decode("ascii"),
            "format": audio_format,
            "duration": round(duration, 3),
            "timings": [],
        }
        if body.timings:
            if speech.words is not None:
                result["timings"] = timing_items(text, speech.words)
            else:
                result["timings"] = timing_items(text, estimate_words(text, duration))
                result["estimated"] = True
        return JSONResponse(result)

    return app


def main() -> None:
    parser = argparse.ArgumentParser(description="A minimal Open TTS Contract server.")
    parser.add_argument("--host", default="127.0.0.1", help="address to listen on; 0.0.0.0 for the whole network")
    parser.add_argument("--port", type=int, default=8080)
    parser.add_argument("--backend", default=os.environ.get("OPEN_TTS_BACKEND", "supertonic"))
    parser.add_argument("--token", default=os.environ.get("OPEN_TTS_TOKEN", ""))
    parser.add_argument("--max-chars", type=int, default=int(os.environ.get("OPEN_TTS_MAX_CHARS", "1000")))
    args = parser.parse_args()

    app = create_app(make_backend(args.backend), token=args.token, max_chars=max(200, args.max_chars))
    uvicorn.run(app, host=args.host, port=args.port)


if __name__ == "__main__":
    main()

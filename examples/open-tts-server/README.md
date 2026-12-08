# Open TTS Contract example server

A small server that speaks the [Open TTS Contract](../../docs/open-tts-contract.md), so a speech engine running
on your own computer can read books aloud in Just Read & Listen. It is one Python file built on FastAPI. The
speech comes from a backend class that you can swap for your own engine.

## Run it

You need Python 3.10 or newer.

```sh
python3 -m venv .venv
. .venv/bin/activate
pip install -r requirements.txt
python server.py --host 0.0.0.0 --port 8080
```

On first start, the default backend downloads the Supertonic 3 model (about 400 MB) into
`~/.cache/supertonic3/`.

To try the server without a model, use the test backend. It turns each word into a beep, with exact word times:

```sh
python server.py --backend tone
```

`--host 0.0.0.0` makes the server reachable from other devices on your network. Then enter the computer's
address in the app, for example `http://192.168.1.10:8080`. The default, `127.0.0.1`, only accepts requests
from the same computer.

| Option | Environment variable | Default | Meaning |
|---|---|---|---|
| `--host` | | `127.0.0.1` | Address to listen on |
| `--port` | | `8080` | Port |
| `--backend` | `OPEN_TTS_BACKEND` | `supertonic` | `supertonic` or `tone` |
| `--token` | `OPEN_TTS_TOKEN` | none | When set, every request must send `Authorization: Bearer <token>` |
| `--max-chars` | `OPEN_TTS_MAX_CHARS` | `1000` | The longest text one request may carry (at least 200) |

MP3 is offered when `ffmpeg` is on the `PATH`. Without it, the server makes WAV only (16-bit PCM, mono).

## Try it

```sh
curl http://127.0.0.1:8080/v1/info
curl http://127.0.0.1:8080/v1/voices

curl -X POST http://127.0.0.1:8080/v1/synthesize \
  -H "Content-Type: application/json" \
  -d '{"text": "The old house stood at the end of the road.", "voice": "f1", "format": "wav"}' \
  -o speech.wav

curl -X POST http://127.0.0.1:8080/v1/synthesize \
  -H "Content-Type: application/json" -H "Accept: application/json" \
  -d '{"text": "The old house stood at the end of the road.", "voice": "f1", "format": "wav", "timings": true}'
```

## What it does

- `GET /v1/info`, `GET /v1/voices`, `GET /v1/preview/{voice}` and `POST /v1/synthesize`, as in the contract.
- Raw audio by default; JSON with base64 audio and word timings when the request sends
  `Accept: application/json`.
- Errors as `{"error": "..."}`, with 400, 401, 404, 413, 415, 429 and 500 where the contract says.
- At most four requests at a time. More than that get `429` with `Retry-After: 3`, and the app waits and
  tries again.
- Voice samples for `/v1/preview/{voice}` are made on first request and kept in memory.

### Word timings

The tone backend measures its word times exactly. Supertonic gives no word times, so for its voices the server
estimates them: the length of the clip is shared out among the words in proportion to their number of
characters. These times are estimates. They are roughly right at the start and end of a sentence and can drift
in the middle, because real speech lingers on some words and pauses at commas. Responses with estimated times
carry `"estimated": true`, and the Supertonic voices are listed with `"timings": false`, so the app highlights
whole sentences for them unless you change that.

Offsets and lengths are counted in UTF-16 code units of the request text, as the contract requires. See
`utf16_offsets()` in `server.py`.

### Speed and pitch

The app always sends `"speed": 1.0` and changes the speed during playback. The server still passes `speed` to
the backend for other clients; Supertonic accepts 0.7 to 2.0, and values outside that are clamped. Supertonic
cannot change pitch, so `pitch` is ignored for it. The tone backend follows both.

## Use another engine

A backend is a class with two methods:

```python
class MyBackend(Backend):
    name = "My engine"

    def voices(self) -> list[Voice]:
        return [Voice(id="anna", name="Anna", languages=["uk-UA"], gender="female")]

    def synthesize(self, text, voice, language, speed=1.0, pitch=0.0) -> Speech:
        samples, sample_rate = ...  # run your engine here
        return Speech(pcm16=float_to_pcm16(samples), sample_rate=sample_rate)
```

- Return 16-bit mono PCM in `Speech.pcm16`. `float_to_pcm16()` converts float samples from -1 to 1.
- Raise `KeyError` for an unknown voice; the server answers 404.
- If your engine reports word times, fill `Speech.words` with `Word(index, length, start, end)`, where `index` and
  `length` are positions in the Python string (code points). The server converts them to UTF-16. Leave it
  `None` to get estimated times.
- Add your class to `make_backend()` and start the server with `--backend <name>`.

Hints for common engines follow. Check each project's own documentation for the current API and licence.

**Piper.** The current Piper (`piper-tts` on PyPI, from the `OHF-Voice/piper1-gpl` project) is licensed under
GPL-3.0, and so is the espeak-ng phonemiser it uses. That is fine for a server you run yourself, but keep it out
of code you distribute under another licence. Load a voice with `PiperVoice.load("uk_UA-ukrainian_tts-medium.onnx")`,
read the sample rate from `voice.config.sample_rate`, and join the 16-bit audio of the chunks that
`voice.synthesize(text)` yields. Piper gives no word times.

**Coqui TTS.** The `coqui-tts` package (MPL-2.0 code; check each model's own licence, XTTS v2 is for
non-commercial use only). `TTS("tts_models/multilingual/multi-dataset/xtts_v2").tts(text=..., speaker=..., language=...)`
returns float samples; the sample rate is in `tts.synthesizer.output_sample_rate`.

**Silero.** The Silero models are loaded through `torch.hub` (`snakers4/silero-models`) and are licensed
CC BY-NC-SA 4.0, so non-commercial only. `model.apply_tts(text=..., speaker=..., sample_rate=48000)` returns a
float tensor; pass `tensor.numpy()` to `float_to_pcm16()`. Russian and Ukrainian voices are available.

**An engine behind its own HTTP API.** Call it from `synthesize()` with `urllib.request` and decode its WAV with
the `wave` module.

## Licences of the default backend

Supertonic's code is MIT and its model weights are under the OpenRAIL-M licence,
which has use restrictions; read it before you make the server public.

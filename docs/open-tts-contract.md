# Open TTS Contract, version 1

The Open TTS Contract is a small HTTP interface for speech servers. A server that follows it can read books
aloud in Just Read & Listen without any change to the app: the reader enters the server's base address and,
if the server asks for one, a token.

The contract is meant for people who run their own speech engine: a model on a home computer, a server on
the local network, or a hosted service. It asks for very little: list the voices, turn a piece of text into
audio, and, if the engine can, say when each word is spoken so the text can follow the voice word by word.

The machine-readable description of the same interface is [`open-tts-openapi.yaml`](open-tts-openapi.yaml).
A minimal server in Python is in [`examples/open-tts-server`](../examples/open-tts-server).

The words MUST, SHOULD and MAY are used as in RFC 2119.

## Contents

1. [Overview](#1-overview)
2. [Versioning](#2-versioning)
3. [Connection and authentication](#3-connection-and-authentication)
4. [GET /v1/info](#4-get-v1info)
5. [GET /v1/voices](#5-get-v1voices)
6. [GET /v1/preview/{voice}](#6-get-v1previewvoice)
7. [POST /v1/synthesize](#7-post-v1synthesize)
8. [Word timings](#8-word-timings)
9. [Errors and waiting](#9-errors-and-waiting)
10. [Audio formats](#10-audio-formats)
11. [Guidance for clients](#11-guidance-for-clients)
12. [Guidance for servers](#12-guidance-for-servers)

## 1. Overview

| Method | Path | Required | What it does |
|---|---|---|---|
| `GET` | `/v1/info` | yes | Name of the engine, contract version, formats, text limit, features |
| `GET` | `/v1/voices` | yes | The voices the server offers |
| `GET` | `/v1/preview/{voice}` | no | A short sample of one voice |
| `POST` | `/v1/synthesize` | yes | Speech for a piece of text, as raw audio or as JSON with word timings |

All JSON is UTF-8. Request bodies are sent with `Content-Type: application/json`. Clients MUST ignore
fields they do not know, and servers MUST ignore request fields they do not know, so that later additions do
not break older programs.

The paths are relative to the base address the reader enters. With the base address
`https://tts.example.com`, the info document is at `https://tts.example.com/v1/info`. A base address MAY
include a path prefix: with `https://tts.example.com/speech`, the info document is at
`https://tts.example.com/speech/v1/info`.

Browser cross-origin rules (CORS) do not apply: the app is a native program, so servers do not need to send
CORS headers.

## 2. Versioning

`GET /v1/info` returns `"contract": "1"` for this version. It is a string, not a number.

- New optional fields and new optional endpoints may be added to version 1. They never change what an
  existing field means.
- A change that older clients could not handle gets a new contract version and new paths (`/v2/...`). A
  server MAY serve several versions side by side.
- A client that finds a contract version it does not know SHOULD tell the reader that the server needs a
  newer version of the app, and not guess.

## 3. Connection and authentication

The reader enters:

- **Base address**, for example `http://192.168.1.10:8080` on the local network or `https://tts.example.com`
  on the internet.
- **Token**, optional.

When a token is set, the client sends it on every request:

```
Authorization: Bearer <token>
```

A server that requires a token MUST answer `401` with an error body when the header is missing or the token
is wrong, on every endpoint including `/v1/info`. This lets the client check the token with one cheap
request. A server that needs no token ignores the header.

Plain `http` is fine on a home network. A server reachable from the internet SHOULD use `https`, since the
token and the book's text travel in each request.

## 4. GET /v1/info

Describes the engine. The client calls it when the reader adds the server and again from time to time to
check that the server is up.

Response `200`, `Content-Type: application/json`:

```json
{
  "name": "My Ukrainian TTS",
  "version": "1.0",
  "contract": "1",
  "formats": ["mp3", "wav"],
  "maxChars": 2000,
  "features": { "timings": true, "streaming": false, "ssml": false }
}
```

| Field | Type | Required | Meaning |
|---|---|---|---|
| `name` | string | yes | A name to show the reader. |
| `version` | string | yes | The server's own version, free form. |
| `contract` | string | yes | The contract version, `"1"`. |
| `formats` | array of strings | yes | Audio formats the server can return, in the order it prefers them. See [section 10](#10-audio-formats). At least one of `mp3` or `wav`. |
| `maxChars` | integer | yes | The longest text one synthesize request may carry, in characters (Unicode code points). At least 200. |
| `features.timings` | boolean | no, default `false` | The server can return word timings for at least some voices. |
| `features.streaming` | boolean | no, default `false` | Reserved for a later addition. Version 1 defines no streaming; servers send `false`. |
| `features.ssml` | boolean | no, default `false` | Reserved. In version 1 the text is always plain text; servers send `false`. |

## 5. GET /v1/voices

Lists the voices.

Response `200`, `Content-Type: application/json`:

```json
{
  "voices": [
    {
      "id": "oksana",
      "name": "Oksana",
      "language": "uk-UA",
      "gender": "female",
      "preview": "/v1/preview/oksana"
    },
    {
      "id": "m1",
      "name": "Voice M1",
      "languages": ["en", "uk", "de"],
      "gender": "male",
      "timings": false
    }
  ]
}
```

| Field | Type | Required | Meaning |
|---|---|---|---|
| `id` | string | yes | The id to send back in synthesize requests. Unique on the server. Stable across restarts, since clients store it and use it in cache keys. |
| `name` | string | yes | A name to show the reader. |
| `language` | string | no | The language the voice speaks, as a BCP 47 tag (`uk-UA`, `en`, `pt-BR`). |
| `languages` | array of strings | no | Several BCP 47 tags, for a voice that speaks more than one language. When both `language` and `languages` are missing or empty, the voice is taken to speak any language. |
| `gender` | string | no | `female`, `male` or `neutral`. Shown to the reader only. |
| `description` | string | no | A short line shown under the name: quality, model, accent. |
| `preview` | string | no | Where to fetch a short sample: a path relative to the base address (`/v1/preview/oksana`) or a full URL. |
| `timings` | boolean | no | Whether this voice returns word timings. When missing, `features.timings` from `/v1/info` applies. |

## 6. GET /v1/preview/{voice}

Optional. Returns a short sample of the voice, a few seconds long, so the reader can hear it before choosing.
`{voice}` is the voice id, percent-encoded.

- Response `200` with the audio bytes and a matching `Content-Type` (`audio/mpeg` or `audio/wav`).
- Response `404` with an error body when the voice is unknown or the server has no samples.

A client uses the `preview` field of a voice when it is present and calls this path only then.

## 7. POST /v1/synthesize

Turns text into speech.

Request:

```
POST /v1/synthesize
Content-Type: application/json
Accept: application/json
Authorization: Bearer <token>
```

```json
{
  "text": "The old house stood at the end of the road.",
  "voice": "oksana",
  "language": "en",
  "format": "mp3",
  "speed": 1.0,
  "pitch": 0.0,
  "timings": true
}
```

| Field | Type | Required | Meaning |
|---|---|---|---|
| `text` | string | yes | Plain text to speak, exactly as it should be said. Not empty, at most `maxChars` characters. No markup. |
| `voice` | string | yes | A voice id from `/v1/voices`. |
| `language` | string | no | The language of the text, a BCP 47 tag. Useful for voices that speak several languages. A server MAY ignore it. |
| `format` | string | no | The audio format wanted, one of the server's `formats`. When missing, the server uses the first of its `formats`. |
| `speed` | number | no, default `1.0` | Speaking rate as a multiplier: `1.0` is normal, `0.5` half as fast, `2.0` twice as fast. Range `0.5` to `2.0`. |
| `pitch` | number | no, default `0.0` | Pitch shift in semitones, from `-12.0` to `12.0`. `0.0` leaves the voice as it is. |
| `timings` | boolean | no, default `false` | Asks for word timings in a JSON response. |

**Speed and pitch.** A server that cannot change speed or pitch ignores the field and returns speech at the
normal rate or pitch; it does not fail. Just Read & Listen always sends `"speed": 1.0` and changes the speed
itself during playback, so one clip serves every speed setting and the cache stays valid when the reader
moves the slider. A server MUST NOT fail when it sees `1.0`.

A server MAY answer `400` when `speed` or `pitch` is outside its range, or clamp the value to the range.

### Response as raw audio

When the request's `Accept` header does not include `application/json` (for example `Accept: audio/mpeg`,
`Accept: */*`, or no `Accept` header at all), the server returns the audio bytes:

```
HTTP/1.1 200 OK
Content-Type: audio/mpeg
Content-Length: 18342

<audio bytes>
```

The `Content-Type` is `audio/mpeg` for `mp3` and `audio/wav` for `wav`. Word timings cannot be carried in
this form and are left out, even when the request asked for them.

### Response as JSON with timings

When the request's `Accept` header includes `application/json`, the server returns JSON:

```
HTTP/1.1 200 OK
Content-Type: application/json
```

```json
{
  "audio": "SUQzBAAAAAAAI1RTU0UAAAAPAAADTGF2ZjYxLjcuMTAwAAAAAAAAAAAAAAD/...",
  "format": "mp3",
  "duration": 2.61,
  "timings": [
    { "word": "The",   "start": 0.00, "end": 0.18, "offset": 0,  "length": 3 },
    { "word": "old",   "start": 0.18, "end": 0.41, "offset": 4,  "length": 3 },
    { "word": "house", "start": 0.41, "end": 0.80, "offset": 8,  "length": 5 },
    { "word": "stood", "start": 0.80, "end": 1.16, "offset": 14, "length": 5 }
  ]
}
```

| Field | Type | Required | Meaning |
|---|---|---|---|
| `audio` | string | yes | The audio bytes in standard base64 (RFC 4648 section 4, with padding, no line breaks). |
| `format` | string | yes | The format of `audio`: `mp3` or `wav`. |
| `timings` | array | yes | Word timings, see [section 8](#8-word-timings). An empty array when the request did not ask for timings or the voice has none. |
| `duration` | number | no | The length of the audio in seconds. |
| `estimated` | boolean | no, default `false` | `true` when the timings were not measured by the engine but guessed, for example from the length of each word. A client may then prefer to highlight whole sentences. |

A client that wants timings sends both `"timings": true` and `Accept: application/json`. A client that only
wants audio sends neither and saves the base64 overhead.

## 8. Word timings

Each item says where a word is in the request's text and when it is spoken in the audio.

| Field | Type | Required | Meaning |
|---|---|---|---|
| `offset` | integer | yes | Where the word starts in the request's `text`, counted in UTF-16 code units from the start. |
| `length` | integer | yes | The word's length in UTF-16 code units. At least 1. |
| `start` | number | yes | Seconds from the start of the audio when the word begins. |
| `end` | number | yes | Seconds from the start of the audio when the word ends. Not less than `start`. |
| `word` | string | no | The word as written in the text, for reading and debugging. Clients rely on `offset` and `length`. |

Rules:

- Offsets refer to the exact `text` of the request, before any normalisation the engine does. If the engine
  expands "1984" into four spoken words, the timing still points at the four characters `1984` in the text,
  once, covering the time of all four spoken words.
- Items are in order of `offset`, and do not overlap in the text.
- Items are in order of time: each `start` is not earlier than the previous item's `start`.
- Not every word needs an item. A word the engine skipped is simply missing.
- Punctuation and spaces are not words and are not listed.

**Why UTF-16.** Apple's text system, which the app uses to show and highlight the text, measures text in
UTF-16 code units. In most languages one letter is one unit; letters outside the Basic Multilingual Plane
(many emoji, some rare scripts) take two. In Python the offset of a character at code point index `i` is:

```python
utf16_offset = len(text[:i].encode("utf-16-le")) // 2
```

For example, in the text `"Привіт, 🌍 world"`, the word `world` starts at code point index 10 but at UTF-16
offset 11, since the globe emoji takes two units.

## 9. Errors and waiting

Errors use the usual HTTP status codes with a JSON body:

```json
{ "error": "Unknown voice: oksanka" }
```

The message is a short sentence the app may show to the reader as it is, so it should make sense to a person.

| Status | When |
|---|---|
| `400` | The request is malformed: no text, empty text, a field of the wrong type, a value out of range. |
| `401` | A token is required and it is missing or wrong. |
| `403` | The token is valid but not allowed to use this server or voice. |
| `404` | Unknown path, unknown voice, or no preview for the voice. |
| `413` | The text is longer than `maxChars`. |
| `415` | The requested `format` is not one the server can make. |
| `429` | The server is busy or a quota is used up; try again later. |
| `500` | The engine failed. |
| `503` | The server is starting up or loading a model. |

**Waiting.** With `429` and `503` the server SHOULD send a `Retry-After` header with a whole number of
seconds:

```
HTTP/1.1 429 Too Many Requests
Retry-After: 5
Content-Type: application/json

{ "error": "The server is busy. Try again in a few seconds." }
```

The client waits that long and sends the same request again. Without `Retry-After`, the client waits a few
seconds, doubling the pause on each new `429`, and gives up after a few tries. A `429` is not shown to the
reader as a failure unless the tries run out.

## 10. Audio formats

| Value | Content-Type | Content |
|---|---|---|
| `mp3` | `audio/mpeg` | MPEG-1/2 Layer III, any common bitrate, mono or stereo. |
| `wav` | `audio/wav` | RIFF WAVE with uncompressed 16-bit signed little-endian PCM, mono or stereo, any common sample rate (16000, 22050, 24000, 44100, 48000 Hz). The header carries the real data size. |

Clients SHOULD also accept `audio/x-wav` and `audio/wave` for `wav`, and `audio/mp3` for `mp3`, since some
servers send those older names.

A server MUST offer at least one of `mp3` and `wav`. It MAY list other formats in `/v1/info` (for example
`opus` for Ogg Opus), but version 1 gives them no fixed meaning and clients may ignore them.

Each response is one complete file that a player can open on its own. Audio SHOULD NOT start or end with long
silence; a short pause of up to about 0.3 seconds is fine and helps sentences flow when clips are played one
after another.

## 11. Guidance for clients

These rules describe how Just Read & Listen uses a server. Other clients can follow them too.

- **Split at sentence boundaries.** The book is sent piece by piece. Each piece is one or more whole
  sentences and no longer than `maxChars`. A sentence longer than `maxChars` is split at a comma, a semicolon
  or a dash, and only as a last resort between words. Pieces are never cut inside a word. Count length in
  UTF-16 code units; that count is never smaller than the server's count in code points, so a piece within
  the limit in UTF-16 is also within it for the server.
- **Fetch ahead.** Audio for the next few paragraphs is requested while the current one plays, so playback
  does not pause between pieces. Requests to one server are sent one or two at a time, not all at once.
- **Cache on disk.** A clip is stored under a key made of the engine (the server's base address), the voice
  id, every parameter that changes the sound (format, speed, pitch, language) and a hash of the exact text,
  for example SHA-256. The same text in the same voice is then never synthesized twice.
- **Speed on playback.** Send `"speed": 1.0` and change the rate in the player, so one cached clip serves all
  speeds.
- **Without timings, follow sentences.** When the server returns no timings, or marks them as estimated,
  highlight the whole piece or sentence being read instead of single words.
- **Retry politely.** Honour `Retry-After` on `429` and `503`. Do not retry `400`, `401`, `403`, `404`, `413`
  or `415` without a change to the request.
- **Check with `/v1/info`.** It is cheap, so use it to test the address and the token when the reader adds
  a server.

## 12. Guidance for servers

- Keep voice ids stable. Clients store them and use them in cache keys.
- Return the same audio for the same request when the engine allows it. Clients cache clips and may mix
  clips made at different times in one chapter.
- Do not depend on the order or timing of requests. Each request stands alone; the client may ask for the
  pieces of a chapter out of order.
- Read the `text` as plain text. Characters such as `<`, `&` and `*` are part of the book and are spoken or
  skipped as the engine sees fit, never treated as markup.
- If the engine can only work on short inputs, split the text inside the server and join the audio, keeping
  `maxChars` honest.
- If the engine gives no word times, either return an empty `timings` array, or guess them from the length
  of each word and set `"estimated": true`.
- A server that runs one engine on one GPU should answer `429` with `Retry-After` when its queue is full,
  rather than let requests time out.

## Examples with curl

Check the server on the local network:

```sh
curl http://192.168.1.10:8080/v1/info
```

List the voices of a server that needs a token:

```sh
curl -H "Authorization: Bearer test-key" https://tts.example.com/v1/voices
```

Save speech as an MP3 file:

```sh
curl -X POST http://192.168.1.10:8080/v1/synthesize \
  -H "Content-Type: application/json" \
  -H "Accept: audio/mpeg" \
  -d '{"text": "The old house stood at the end of the road.", "voice": "oksana", "format": "mp3"}' \
  -o speech.mp3
```

Ask for WAV with word timings and decode the audio:

```sh
curl -X POST https://tts.example.com/v1/synthesize \
  -H "Authorization: Bearer test-key" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json" \
  -d '{"text": "The old house stood at the end of the road.", "voice": "oksana", "format": "wav", "timings": true}' \
  -o speech.json

python3 -c 'import json, base64; d = json.load(open("speech.json")); open("speech.wav", "wb").write(base64.b64decode(d["audio"])); print(d["timings"])'
```

Hear a voice sample:

```sh
curl http://192.168.1.10:8080/v1/preview/oksana -o sample.mp3
```

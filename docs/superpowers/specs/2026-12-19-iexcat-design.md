# iexcat design

Date: 2026-12-19
Status: draft for approval (reviewed by a builder check; its questions are answered below)
UI mockups: [docs/ui/iexcat-ui-proposal.html](../../ui/iexcat-ui-proposal.html)

## Intent

iexcat is a self-hosted voice assistant written in Elixir, for one person. You install it on a VPS with one command, sign in with a password, and talk to it from a phone or a laptop browser.

Conversations are organised into **projects**, such as "TikTok recommendation" or "Rising SaaS ideas". Each project has notes you write (a guide for the assistant), a memory the assistant builds while you talk, and voice **sessions** you can switch between and resume.

It takes its ideas from [pipecat](https://github.com/pipecat-ai/pipecat): the pipeline of Ears → Turn detection → Brain → Mouth, and cancelling cleanly when you interrupt. It is **not** a port. It has one transport, two speech providers and an LLM client that works with any provider, and everything is chosen in a Settings page instead of in code.

Why: the owner wants a private voice companion for separate topics, reachable from any device, where they control which providers and models are used and pay for them with their own keys.

## Goals

- Talk hands-free with low delay: the reply starts while the Brain is still writing it, and you can interrupt by speaking (on laptops and with headphones) or by tapping the orb (everywhere).
- Pick each stage in Settings, with model lists fetched live from the provider:
  - **Ears** (speech to text): Groq or ElevenLabs, plus a model.
  - **Turn detection**: Silero VAD running in the browser, with adjustable patience and sensitivity.
  - **Brain** (LLM): any endpoint, key and model ID, in one of three formats: OpenAI Chat Completions, Anthropic Messages or OpenAI Responses.
  - **Mouth** (text to speech): Groq or ElevenLabs, plus a model. For ElevenLabs, a voice from the full account list (with previews and search) or from the voice library, plus speed, stability and similarity.
- API keys are entered in the UI, stored encrypted on the server, and never sent to the browser.
- Projects, each with notes (`AGENTS.md`), memory (`MEMORY.md`) and sessions you can resume. Old sessions have a readable transcript.
- The assistant saves memories and edits notes **during** the conversation, using tool calls, and a small confirmation shows each time.
- Long conversations compact automatically. The threshold (default 500,000 tokens), how many recent messages stay word for word, and the compaction instructions are all set in Settings.
- Password sign-in, safe to expose on the internet.
- One install command on a fresh Ubuntu VPS. With a domain (for example `voice.example.com`) it serves HTTPS on that domain. Without one it serves `https://<server-ip>:<port>` using a free Let's Encrypt certificate for the IP.

## Non-goals

- More than one user or account.
- Telephony, video, avatars, WebRTC, and any providers beyond those listed.
- pipecat's Smart Turn model. A "wait after you stop talking" slider replaces it.
- Per-project voice or model overrides. There is one setup for everything.
- Typing to the assistant. It is voice only, and transcripts are read-only.
- Showing logs, latency charts, token counters or a pipeline view in the UI.

## Anti-goals (it fails if…)

- It feels like a developer console instead of a calm voice app.
- Interrupting it leaves it talking, or the next reply refers to words you never heard.
- Something changes notes or memory without a visible confirmation.
- Setup requires editing config files, or installing Elixir on the VPS.
- It is overengineered. When a choice is unclear, take the simpler one.

## Constraints and facts (checked 2026-12-19)

- Phones only allow the microphone on HTTPS pages, so plain `http://ip:port` cannot work for voice.
- **Groq** (OpenAI-compatible, `https://api.groq.com/openai/v1`):
  - Ears models: `whisper-large-v3-turbo` and `whisper-large-v3`. Both are batch only, one upload per turn, and each request is billed as at least 10 s.
  - Mouth models: `canopylabs/orpheus-v1-english`, which is in Preview. It has 6 fixed voices (autumn, diana, hannah, austin, daniel, troy), accepts at most 200 characters per request, returns WAV only and does not stream.
  - `GET /models` has no field that says what a model does, so models are classified by ID.
- **ElevenLabs**:
  - `GET /v1/models` returns a bare array; keep entries where `can_do_text_to_speech` is true and hide the deprecated `eleven_turbo_v2*`.
  - `GET /v2/voices` is paged with `next_page_token`. `GET /v1/shared-voices` searches the library, and `POST /v1/voices/add/{owner}/{voice}` adds a library voice to the account.
  - Text to speech:
    - `eleven_flash_v2_5`, `eleven_flash_v2` and `eleven_multilingual_v2` use `POST /v1/text-to-speech/{voice_id}/stream`.
    - `eleven_v3*` and `eleven_v4*` only work through Text to Dialogue, `POST /v1/text-to-dialogue/stream`.
  - Request `pcm_16000` or `pcm_24000`; both are available on every plan.
  - Realtime speech to text: `wss://api.elevenlabs.io/v1/speech-to-text/realtime` with `scribe_v3_live` or `scribe_v2_realtime`, `commit_strategy=manual`, and events `partial_transcript` and `committed_transcript`.
  - ElevenLabs' default voices, Jessica among them, are retired on 2026-12-31.
- The owner's ElevenLabs test key is on the **free plan with about 2,000 characters left** this month. Most Mouth testing has to use Groq.
- iOS Safari: echo cancellation ducks playback volume, and interrupting by voice while audio plays from the phone speaker is unreliable. Tapping the orb to interrupt must always work.
- The owner's global rules forbid mock-based unit tests. Tests run against the real providers (integration and end to end).
- Elixir is not installed on the dev host. Everything builds and runs in Docker.
- The repository is `github.com/zaalipro/iexcat`, which starts empty.
- **Delivery:** the builder pushes to GitHub, and the owner tests on macOS, probably Apple Silicon. The Docker image must therefore be built for both amd64 and arm64, and there must be a local mode that runs on a Mac without a domain. The builder cannot test the VPS certificate paths. They ship marked "untested by the builder".
- **Browser automation:** Playwright, with WebKit as the main engine (Safari's engine, which matches the owner's Mac and iPhone) and Firefox as the second. Chromium is not used, per the owner's organisation rule against Chrome for smoke tests.

## Approaches considered

1. **One Phoenix app (chosen).** LiveView renders every screen. One Phoenix Channel carries microphone audio up and speech down as binary frames. Silero VAD runs in the browser. Each live session is one supervised process. Data lives in SQLite plus project folders. It ships as Docker Compose with Caddy. Chosen because it is one codebase and one container, has no separate frontend build beyond Phoenix's own assets, and Elixir's supervision fits cancelling on interruption.
2. **A Phoenix API plus a separate React or Svelte frontend.** Rejected: two codebases and two build setups, with no benefit for one user.
3. **WebRTC media transport (ex_webrtc or Membrane), as pipecat does.** Rejected: it needs UDP ports and a TURN relay on the VPS and has more ways to fail on phones, and it barely lowers latency because the providers work request by request anyway.

## Decided UX

The visual source is the owner's reference video "loader_thinking": a vermilion (`#EC4E14`) halftone dot orb on near-black, with soft, low-contrast type (Onest, falling back to the system font). Captions are optional single lines. There is no scrolling log on the talk screen.

**Orb states**, drawn on a canvas as in the prototype:

| State | Meaning | Look |
|---|---|---|
| Idle | Session paused | Slow breathing |
| Listening | Mic open, the user is talking or may talk | Dots swell with the mic level |
| Thinking | Waiting for the Brain | A bright spot wanders inside the grid |
| Speaking | Assistant audio playing | Rings move outward, driven by playback level |

- A Settings toggle swaps "Thinking" for playful lines from the owner's "beautiful_loader" video ("let him cook…", "done bestie"). It is off by default.
- Tapping the orb starts a paused session, pauses a listening one, and interrupts while speaking.
- Errors appear as one plain line under the orb that says what to do (for example "ElevenLabs rejected the key. Update it in Settings.").

**Laptop, 1024 px wide and up: the workspace layout (option C).**

- **Left rail:** the projects list. The selected project expands to show its sessions, with New session and New project. A settings button sits at the bottom.
- **Centre:** the orb, the state line, an optional caption, and the mute and pause buttons.
- **Right pane, collapsible:** tabs for Notes (`AGENTS.md`), Memory (`MEMORY.md`) and Transcript (this session). Notes and Memory are editable text areas that save on blur and refresh live when the assistant edits them.

**Phone, below 1024 px: talk first (option A).**

- The app opens straight into the last session.
- The top bar shows the project name with a ▾. Tapping it opens a bottom sheet listing projects with their sessions, New session, New project and Settings. The top bar also has two icons: notes, which opens a sheet with Notes and Memory tabs, and transcript.
- While a sheet is open and a session is live, the conversation shrinks into a pill at the bottom (mini orb plus state text). Tapping the pill returns to the talk screen.

**Shared behaviour:**

- When the assistant saves a memory or edits notes, a toast says what changed (for example "Saved to memory: 7pm posts outperform mornings"). The transcript shows a "Saved to memory" line at that point.
- A new session's title is the first ~6 words of the first thing the user says. It can be renamed.
- Resuming an old session shows the orb, idle, ready to continue with its context. Its transcript is in the Transcript tab or sheet.

**Settings** is one page (a full-height panel on laptop, a page on phone), in this order. Each change saves itself:

1. **Provider keys:** Groq and ElevenLabs. Saving a key validates it right away and shows a status line, for example "Works. 11 models found." or, for ElevenLabs, the plan and characters left.
2. **Ears:** provider (Groq or ElevenLabs), model, language ("Detect automatically" or a specific language).
3. **Turn detection:** "Wait after you stop talking" (0.3–2.0 s, default 0.8), voice sensitivity (Low, Normal, High), "Interrupt by talking" (on).
4. **Brain:** API format, endpoint URL, API key, model (fetched list with a type-your-own fallback), thinking effort ("Don't send", the default, or Low, Medium, High, Max), and a Test connection button. The test lists models, streams a one-token reply and checks tool calling.
5. **Mouth:** provider. For ElevenLabs: model, voice picker (Your voices and Voice library tabs, search, preview play buttons), and a "Tune the voice" section (speed 0.7–1.2, stability, similarity). For Groq: model and one of its 6 voices, marked Preview.
6. **Memory and long conversations:** "Let the assistant save memories and edit notes" (on), the compaction threshold (default 500,000 tokens, or custom), "Keep word for word" (default 20 messages), and editable compaction instructions.
7. **Access:** change password, sign out of other devices, and the read-only server address.
8. **Look:** playful thinking lines (off).

Settings that are not set yet, or a key that failed validation, show inline on the talk screen as a direction ("Add a Groq or ElevenLabs key in Settings to start talking.").

## Architecture

```
Browser (LiveView UI + JS hooks)
  mic ─ AudioWorklet 16 kHz PCM16 ─ Silero VAD (vad-web) ─┐
  speaker ◄─ playback queue (one AudioContext) ◄─┐        │ binary frames + JSON events
                                                 │        ▼
Phoenix ─ VoiceChannel "voice:<session_id>" ◄──► Session process (GenServer, one per live session)
                                                   ├─ Ears adapter   (Groq batch | ElevenLabs realtime WS)
                                                   ├─ Brain adapter  (OpenAI Chat | Anthropic | OpenAI Responses, SSE, tools)
                                                   ├─ Sentence splitter
                                                   └─ Mouth adapter  (ElevenLabs HTTP stream | Groq per-sentence WAV)
LiveViews (workspace / talk / settings / login) ◄─ PubSub ─ Session process (state, captions, toasts)
SQLite (settings, projects, sessions, messages)  +  /data/projects/<slug>/{AGENTS.md, MEMORY.md}
```

### Stack

- Elixir and OTP, at whatever versions Phoenix 1.8 supports, chosen at build time.
- Phoenix 1.8, LiveView 1.2, `ecto_sqlite3`, `req` for HTTP and SSE, `mint_web_socket` or `websockex` for the ElevenLabs STT socket, `argon2_elixir`, `hammer` for rate limiting, `plug_crypto` / `:crypto` for AES-256-GCM.
- Browser: `@ricky0123/vad-web` with `onnxruntime-web`. The worklet, ONNX and WASM files are served by the app itself, with no CDN.
- No React. Talk-screen behaviour lives in LiveView JS hooks.

### Audio path

- **Capture:** `getUserMedia` with echo cancellation, noise suppression and auto gain control, mono. It is opened once per session and kept open between turns. One shared AudioContext is resumed after the permission prompt and when the tab becomes visible again.
- **VAD settings in the browser:**
  - "Wait after you stop talking" maps to the VAD's end-of-speech silence.
  - Sensitivity maps to the speech probability threshold.
  - Defaults follow pipecat: confidence 0.7, start 0.2 s.
- **Upload:** the client sends PCM frames to the server only between speech-start (with about 300 ms of pre-roll) and speech-end, then sends `turn_end`.
- **Interrupting:**
  - If VAD detects speech while assistant audio is playing, and it lasts more than about 250 ms, the client stops playback immediately and sends `interrupt`. Tapping the orb does the same.
  - "Interrupt by talking: off" disables the voice path, but tapping still works.
  - **Risk:** on laptop speakers, the browser's echo cancellation may not remove the assistant's own playback, especially in Safari, so the assistant could interrupt itself. The builder verifies this in WebKit and Firefox. If it happens, raise the VAD threshold while the assistant is speaking and keep the 250 ms gate. Either way, the hint under "Interrupt by talking" recommends headphones.
- **Playback:** the server sends `audio` frames with a small header (turn id, sentence index, sample rate) and PCM16 data. The client plays them gaplessly through the AudioContext, drops frames whose turn id is stale, and reports `played` (turn id, sentence index) when each sentence finishes. The playback level drives the Speaking orb.
- **Channel messages:**
  - Client → server: `start`, `pause`, `audio` (binary), `turn_end`, `interrupt`, `played`.
  - Server → client: `state` (idle, listening, thinking, speaking), `caption` (role, text, partial?), `audio` (binary), `toast`, `error`.

### Session process

- There is one GenServer per **live** session, started under a DynamicSupervisor and registered by session id. It stops after the session has been paused or the socket has been gone for 10 minutes. Its state lives in SQLite, so nothing is lost when it stops.
- **One turn:**
  1. Ears produces the user's text.
  2. The user message is saved.
  3. Brain streams tokens; the sentence splitter cuts them into sentences, using punctuation plus a maximum length (200 characters when the Mouth is Groq).
  4. Each sentence goes to the Mouth, at most one request in flight per sentence, and audio is relayed in order.
  5. The assistant message is saved as sentences are confirmed `played`.
- **Interrupting:** the process kills the Brain and Mouth tasks and increments the turn id, so late chunks are dropped. The assistant message is truncated to the sentences the client confirmed it played, and marked interrupted. That way the next reply knows what the user actually heard.
- **Talking again while Thinking, before any audio has played:** cancel the pending reply and merge the new speech into the same user turn. For Groq and Cohere, the merged audio is transcribed once. No partial assistant message is saved.
- **A second tab or device opens the same live session:** the newest connection takes over, and the older one shows "Opened on another device" and goes idle.
- **Settings changed mid-session:** they apply from the next turn.
- **Tool calls:**
  - When the Brain returns a tool call, the process runs it, shows a toast, appends the tool result, and continues the same turn.
  - If the endpoint rejects tools (HTTP 400 or a similar "tools not supported" error), the process retries the turn without tools, turns memory saving off for that Brain setup, and shows one error line explaining why.

### Brain (LLM)

- A behaviour with three adapters. All of them stream, take the same input (system prompt, message list, tools, thinking effort) and emit the same events (text delta, tool call, usage, done):
  - **OpenAI Chat:** `POST {base}/chat/completions`, SSE.
  - **Anthropic Messages:** `POST {base}/messages` with `x-api-key` and `anthropic-version`, SSE events.
  - **OpenAI Responses:** `POST {base}/responses`, SSE events.
- Only send fields the user set. In particular, never send `stop`, `n`, `logit_bias`, temperature or penalties by default.
- Thinking effort maps to each format's own reasoning parameter, and nothing is sent when it is set to "Don't send".
- The base URL is normalised (trailing slash removed). If `{base}/models` returns 404, retry with `/v1` appended and suggest that URL.
- The model list comes from `GET {base}/models`. Accept `{data:[{id}]}` or a bare array. If that fails, show a free-text field.
- Reasoning or "thinking" deltas are never sent to the Mouth.
- **System prompt**, in this order:
  1. A short built-in base prompt (voice style: short spoken answers, no markdown or lists unless asked, and when to use the tools).
  2. The project's `AGENTS.md`.
  3. The project's `MEMORY.md`.
  4. The session summary, if the session has been compacted.
- **Tools**, only when memory saving is on:
  - `save_memory(text)` appends `- text` to `MEMORY.md`.
  - `update_notes(content)` replaces `AGENTS.md`. The model sees the current notes in the system prompt.

### Ears and Mouth adapters

- **Ears, Groq:** at `turn_end`, wrap the turn's PCM as a 16 kHz WAV and `POST /audio/transcriptions` with model, `response_format=json`, `temperature=0` and language if set. There are no partial captions; the caption appears when the text arrives.
- **Ears, ElevenLabs:**
  - At `start`, open the realtime STT socket (`audio_format=pcm_16000`, `commit_strategy=manual`) and stream frames while VAD reports speech.
  - At `turn_end`, send a commit. `partial_transcript` becomes a live caption, and `committed_transcript` becomes the turn text.
  - Reconnect on demand if the socket closed while idle.
- **Mouth, ElevenLabs:** a streaming HTTP request per sentence, `output_format=pcm_24000`, with the voice id, model and voice settings.
  - `eleven_v3*` and `eleven_v4*` models use the Text to Dialogue stream endpoint with a single voice.
  - Cancelling a request is how interruption works.
- **Mouth, Groq:** `POST /audio/speech` per chunk of 200 characters or less, `response_format=wav`. Read the sample rate from the WAV header and send PCM.
- **Model and voice lists** are fetched with the stored key, cached in memory per key for 6 hours, and refreshed with a button.
  - Groq models are classified by ID: `whisper` means Ears, `orpheus` or `tts` means Mouth, and anything else is a chat model, which is not shown (Brain is configured separately).

### Compaction

- After every Brain response, compare the provider-reported input token count with the threshold. Also compact when the provider returns a context-length error, then retry the turn once.
- Compaction is one non-streaming Brain call:
  - Input: the current summary, the messages being compacted, and the compaction instructions.
  - The `save_memory` tool stays available, so facts worth keeping can be saved first.
  - Output: a new summary. Everything except the last N messages is marked compacted.
- Compacted messages stay in the database for the transcript. The transcript shows a line where the summary begins.

### Data

- SQLite, at `/data/iexcat.db` in WAL mode:
  - `settings`: one row with a JSON map. Secrets live in a separate encrypted column.
  - `projects`: id, slug, name, timestamps.
  - `sessions`: id, project_id, title, summary, timestamps.
  - `messages`: id, session_id, role (user, assistant, tool), content, tool name and arguments, interrupted flag, compacted flag, timestamps.
- Project files live in `/data/projects/<slug>/`, as `AGENTS.md` and `MEMORY.md`. They are the source of truth: read at the start of every turn and written atomically (write a temp file, then rename). `/data` is a host directory, so the owner can edit the files over SSH or put them in git.
- API keys are encrypted with AES-256-GCM using `IEXCAT_ENCRYPTION_KEY`, which the installer generates. They are decrypted only inside the server process and shown in the UI masked to the last 4 characters.

### Auth

- Exactly one password. The installer prompts for it and stores only an Argon2id hash in `.env` as `IEXCAT_PASSWORD_HASH`. Settings → Access → Change password writes a new hash to the database, which overrides the env hash from then on.
- Sign-in sets a signed session cookie (secure, http-only, SameSite=Lax). "Remember this device" makes it last 30 days; otherwise it ends with the browser session.
- "Sign out of other devices" rotates a session-generation value that every cookie must match.
- The sign-in endpoint is rate limited per IP: 5 tries per minute and 20 per hour. The Channel socket connects with a `Phoenix.Token` issued to the signed-in page and checked on join.

### Install and deploy

The repo ships:

- a `Dockerfile` (multi-stage, `mix release`);
- a `docker-compose.yml` (app plus Caddy);
- `install.sh`;
- a GitHub Actions workflow. On every push to `main` it builds the image for `linux/amd64` and `linux/arm64` and pushes it to GitHub's container registry as `ghcr.io/zaalipro/iexcat:latest`, plus a commit-SHA tag. The package must be public so installs need no login.

Servers never build the image. They pull it, which keeps installs fast and makes small VPSes safe. Installation is one line:

```
curl -fsSL https://raw.githubusercontent.com/zaalipro/iexcat/main/install.sh | sudo bash
```

`install.sh` is idempotent; running it again updates the app. It:

1. Installs Docker if it is missing.
2. Asks for:
   - the password (twice);
   - an optional domain;
   - when there is no domain, a port (default 8443).
3. Writes `/opt/iexcat/.env` (`SECRET_KEY_BASE`, `IEXCAT_ENCRYPTION_KEY`, `IEXCAT_PASSWORD_HASH`, host and port) and a `Caddyfile`:
   - **With a domain:** Caddy serves `https://<domain>` with an automatic certificate. Ports 80 and 443 must be open, and the domain's DNS must point at the server.
   - **Without a domain:** Caddy serves `https://<public-ip>:<port>` with a Let's Encrypt IP certificate (short-lived profile, renewed automatically). Port 80 must be reachable so the certificate can be issued and renewed. If issuing fails, the installer says so and falls back to Caddy's internal self-signed certificate, with a clear message that browsers will warn.
4. Runs `docker compose pull && docker compose up -d` and prints the URL.

**Local mode, for trying it on a Mac or laptop:** `install.sh --local` (or a documented `docker compose -f docker-compose.local.yml up`).

- It runs on Linux and macOS, where it needs Docker Desktop and won't try to install Docker.
- It skips Caddy and serves `http://localhost:4000`. Browsers treat localhost as secure, so the microphone works.
- It still asks for a password.
- Its data goes in `./iexcat-data` next to where it was run.

Data lives in `/opt/iexcat/data`. Logs go to stdout (`docker compose logs`). There is a health check at `/healthz`.

## Testing

Following the owner's rules, there are no mocks and no mock-based unit tests. The tests that exist hit the real services.

- **Integration tests (ExUnit, tagged `:integration`):** they read keys from `~/.config/iexcat-dev/keys.env`, which is passed into the test container and never committed. They cover:
  - Groq: list models, transcribe a short recorded WAV, speak with Orpheus.
  - ElevenLabs: list models and voices, and one very short speech request (to protect the free-plan quota).
  - Brain in OpenAI Chat format against Groq chat (`openai/gpt-oss-120b`), including a tool call.
  - Brain in Responses format against Groq, if Groq's Responses endpoint supports it.
  - Anthropic format, run only when an Anthropic-compatible key is provided.
  - Compaction, with a low threshold.
- **End to end, with Playwright (WebKit first, then Firefox):** run the app in Docker, then smoke test this path:
  1. Sign in.
  2. Create a project.
  3. Settings: add keys and pick models.
  4. Run a voice session. A test init script replaces `getUserMedia` with a stream that plays a recorded speech WAV. That is test input, not a fake service; Groq, the Brain and the Mouth are all real.
  5. The transcript shows both sides.
  6. The memory toast appears and `MEMORY.md` changes.
  7. Interrupt mid-reply.
  8. The phone layout at 390 px wide.
- **Delivery:** push to GitHub. The owner tests on macOS with local mode, and later on a VPS with the installer.

## Left to the builder

- Exact Elixir and OTP versions, library versions, module names and file layout.
- How sentences are split, as long as they never exceed the Mouth's limit.
- The wording of the base system prompt and the default compaction instructions. Start from the mockup text.
- Visual details not fixed by the mockups (spacing, icons), staying within the mockups' tokens and restraint.
- How the client playback queue and jitter handling work, provided playback has no gaps and stops instantly.
- Whether ElevenLabs realtime STT keeps its socket open between turns or reconnects per turn.

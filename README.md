# iexcat

A self-hosted voice assistant for one person, written in Elixir and Phoenix. You sign in with a password and talk to it from a phone or laptop browser. Conversations are organised into projects, each with notes (`AGENTS.md`), a memory the assistant keeps (`MEMORY.md`) and sessions you can resume. Speech to text, the LLM and text to speech are chosen in Settings, and you use your own API keys (Groq, ElevenLabs, Cohere for speech to text, and any OpenAI- or Anthropic-compatible LLM).

## Install on a VPS

On a fresh Ubuntu or Debian server, as root:

```sh
curl -fsSL https://raw.githubusercontent.com/zaalipro/iexcat/main/install.sh | sudo bash
```

It installs Docker if needed, asks for a password, an optional domain and, without a domain, a port (default 8443). Then it starts iexcat behind Caddy and prints the URL.

- **With a domain**, it serves `https://<domain>`. The domain's DNS must point at the server, and ports 80 and 443 must be open. Use an A record only, no AAAA: Docker forwards IPv6 visitors from one internal address, so they would all share one sign-in rate limit, and a stranger could lock you out.
- **Without a domain**, it serves `https://<server-ip>:<port>` with a free Let's Encrypt certificate for the IP. Ports 80 and the chosen port must be open. If the certificate can't be issued, it falls back to a self-signed one and tells you; your browser will then warn before you continue.

To skip the questions, set `IEXCAT_PASSWORD`, `IEXCAT_DOMAIN` and/or `IEXCAT_PORT`:

```sh
curl -fsSL https://raw.githubusercontent.com/zaalipro/iexcat/main/install.sh | sudo IEXCAT_PASSWORD='…' IEXCAT_DOMAIN=voice.example.com bash
```

## Sign-in and settings

Sign in to the same server from your phone and laptop with one password. Use HTTPS for remote access. Five consecutive failed sign-ins block that IP for 15 minutes, starting with the fifth failure. A successful sign-in or an hour without failures resets the count. Temporary bans are in server memory and clear on restart. Under **Settings → Access**, you can change the password or sign out other devices.

Provider keys and backups are encrypted in the server's SQLite database. Enter them once; other devices see only masked hints. Back up the database and keep the server's `IEXCAT_ENCRYPTION_KEY` safe separately. Settings, shortcuts and desktop sidebar positions are shared. The server remembers audio selections per browser using a signed, non-login device cookie, so your phone won't try to use your laptop's microphone.

## API keys

In Settings, paste a provider key and choose **Save**. Use **Add** for each backup (up to five per provider). Leaving a key field or autofilling it does not save or validate its contents. Other settings still save automatically.

If a key is rejected, refused, out of credits, rate limited or still needs a model's terms accepted, the next one takes over, and later requests start from the key that worked. When every key is briefly rate limited (Groq's free tier allows a few thousand tokens a minute), iexcat waits up to 20 seconds and tries again instead of failing the turn. Keys are stored encrypted and only shown masked.

**Cohere** is offered only for Ears (speech to text): it has no text to speech, so Mouth still uses Groq or ElevenLabs. Like Groq, each turn is uploaded once you stop talking. Cohere Transcribe doesn't cover Georgian or Russian, so Settings hides them while Cohere is selected, and switching to Cohere resets either one to Detect automatically. A trial key allows 20 transcriptions a minute and 1,000 a month; past the monthly limit Cohere may report a rate limit, so add a backup key or switch Ears to Groq.

**Settings → Mouth → Check Groq speech** tests the selected Groq voice with a short request, without using ElevenLabs. If Groq requires your organisation to accept [the Orpheus terms](https://console.groq.com/playground?model=canopylabs%2Forpheus-v1-english), follow the link in Settings and check again.

If no Groq key can speak because acceptance is pending, voice mode sends the remaining reply text to ElevenLabs using your saved voice and credits. On ElevenLabs' free plan, use a premade voice; Settings marks the others. If there's no ElevenLabs key or it can't speak either, the full reply appears as text. Groq stays selected. Idle text chat never uses speech credits.

## Conversation controls

- Type a message and press **Enter** to send or **Shift+Enter** for a new line. Chat and voice share one transcript. With voice off, only the Brain is needed and replies are silent. With voice on, replies are spoken.
- Click **Play** or press **Alt+V** (**Option+V** on Mac) to start continuous listening. Click **Stop** or press the same shortcut again to stop. With voice off, hold **Space** for one turn and release to send it. Change or disable either shortcut under **Settings → Voice shortcuts**. Shortcuts work on the conversation screen, not while typing.
- Open **Audio devices** beside Play to choose a microphone and speaker independently. Allow microphone access to reveal device names. If your browser can’t route playback, choose the output in your system sound settings.
- Use the two arrows beside the session title to collapse or reopen each desktop sidebar. Both positions are saved on the server.

## Try it on a Mac or laptop

With Docker Desktop running, from a checkout of this repo:

```sh
./install.sh --local
```

It asks for a password and serves `http://localhost:4000` (no Caddy; browsers allow the microphone on localhost). Config and data go in `./iexcat-data`. Stop it with `cd iexcat-data && docker compose down`.

## Updating

Run the same install command again. It keeps your secrets, password and settings, pulls the newest image (or rebuilds from source) and restarts. To change the password from the command line, rerun it with `IEXCAT_PASSWORD` set; this also replaces a password changed in Settings, and then signs every device out. You can also change it in Settings.

To try a branch build before it is merged, run the installer from a checkout of that branch and pass its image:

```sh
git clone -b feat/iexcat-v1 https://github.com/zaalipro/iexcat && cd iexcat
sudo ./install.sh --image ghcr.io/zaalipro/iexcat:feat-iexcat-v1   # on a laptop: ./install.sh --local --image …
```

Later runs keep that image until you pass another `--image` (for example `--image ghcr.io/zaalipro/iexcat:latest`).

## Where things live

- Server: `/opt/iexcat` holds `.env` (secrets; keep it private), `Caddyfile` and `docker-compose.yml`.
- Data: `/opt/iexcat/data` (local mode: `./iexcat-data/data`). It holds the SQLite database `iexcat.db` and `projects/<slug>/AGENTS.md` and `MEMORY.md`, which you can edit over SSH or keep in git.
- Logs: `cd /opt/iexcat && docker compose logs -f app`. Health check: `/healthz`.

## Image

`install.sh` pulls `ghcr.io/zaalipro/iexcat:latest`. When that image can't be pulled (it hasn't been published, or the package is still private), the installer builds iexcat from this repository's `main` branch instead, which takes a few minutes. `./install.sh --build` (or `--local --build`) always builds from source.

The multi-arch image build for GitHub Actions is in [`deploy/github-actions/image.yml`](deploy/github-actions/image.yml). To turn it on, move it to `.github/workflows/image.yml` (GitHub only accepts that change from a token with the `workflow` permission, or from the web editor). It then builds `linux/amd64` and `linux/arm64` on every push: `latest` from `main`, a branch tag such as `feat-iexcat-v1` from `feat/*` branches, and `sha-<commit>` for each build. GitHub creates the package as private on the first push: make it public once (the package's settings on GitHub, "Change visibility") so installs need no login.

## Development

Elixir doesn't need to be installed: `bin/dev` runs commands with the pinned OTP 28 and Elixir 1.19 toolchain (Linux x86_64).

```sh
bin/dev mix setup
bin/dev mix phx.server   # http://localhost:4000
bin/dev mix test
node --experimental-default-type=module --test test/js/*.test.mjs
```

`mix assets.setup` also runs `npm ci` in `assets/` and copies the browser VAD files into `priv/static/vad/`.

Tests call the real providers, with no mocks. `bin/dev` loads keys from `~/.config/iexcat-dev/keys.env` (`GROQ_API_KEY`, `ELEVENLABS_API_KEY`; optional `GROQ_API_KEY_OLD`, `COHERE_API_KEY`, `ANTHROPIC_*`, `RESPONSES_*`). Tests whose key or access is missing are excluded and listed at the start of the run.

- `IEXCAT_TEST_BRAIN_MODEL` picks the Groq chat model the tests use (default `openai/gpt-oss-20b`). Groq's free tier allows 100 requests a day per model, so switch models when one runs out.
- Tests that spend ElevenLabs credits (speech and transcription) only run with `IEXCAT_TEST_ELEVENLABS_CREDITS=1`. Tests that make the assistant speak run when Groq speech works, or with that same opt-in.
- Cohere tests (`:cohere`) need `COHERE_API_KEY` and make four requests with it per run (two key checks, two transcriptions), within a trial key's 20 a minute. Without it, a few tests still reach api.cohere.com with a made-up key, which Cohere rejects at no cost.
- Browser tests (Playwright for Python, WebKit and Firefox) build and start what they need:

```sh
bin/dev python -m pytest test/e2e -q
```

Set `IEXCAT_E2E_SPEAK=1` to also check spoken replies, playback and interrupting once a voice provider works.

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

In Settings, paste a provider key and choose **Save**. Use **Add** for each further key (up to six per provider). Saved keys are tried from the top: drag a key by its handle, or focus the handle and press the up or down arrow, to change the order. Leaving a key field or autofilling it does not save or validate its contents. Other settings still save automatically.

If a key is rejected, refused, out of credits, rate limited or still needs a model's terms accepted, the next one takes over, and later requests start from the key that worked. When every key is briefly rate limited (Groq's free tier allows a few thousand tokens a minute), iexcat waits up to 20 seconds and tries again instead of failing the turn. Keys are stored encrypted and only shown masked.

**Cohere** is offered only for Ears (speech to text): it has no text to speech, so Mouth still uses Groq or ElevenLabs. Like Groq, each turn is uploaded once you stop talking. Cohere Transcribe doesn't cover Georgian or Russian, so Settings hides them while Cohere is selected, and switching to Cohere resets either one to Detect automatically. A trial key allows 20 transcriptions a minute and 1,000 a month; past the monthly limit Cohere may report a rate limit, so add a backup key or switch Ears to Groq.

**Settings → Mouth → Check Groq speech** tests the selected Groq voice with a short request, without using ElevenLabs. If Groq requires your organisation to accept [the Orpheus terms](https://console.groq.com/playground?model=canopylabs%2Forpheus-v1-english), follow the link in Settings and check again.

If no Groq key can speak because acceptance is pending, voice mode sends the remaining reply text to ElevenLabs using your saved voice and credits. On ElevenLabs' free plan, use a premade voice; Settings marks the others. If there's no ElevenLabs key or it can't speak either, the full reply appears as text. Groq stays selected. Idle text chat never uses speech credits.

## Brain providers

Under **Settings → Brain**, **Add provider** adds another endpoint with its own name, API format, keys, model and thinking effort. **Make default** sets the one conversations use. **Refresh list** fetches the endpoint's models again; otherwise a list is kept for 6 hours. **Test connection** sends the chosen thinking effort too, so you see it if a model refuses it.

**Backup model**, for each provider, names another model at the same endpoint. It takes over a reply when the provider's own model fails, or hasn't started to answer after 4 seconds (30 with files attached), and a short note on the screen says so. Thinking counts, so a model that thinks for longer needs a lower effort or no backup. The backup uses its default effort, and the next reply starts with the provider's own model again. **Test connection** tries both.

**Settings → Answers** sets how long replies are: Short, Medium or Long. Asking for a longer or shorter answer still works at any setting.

## Attached files

The Brain model has to take the kind of file you attach. Most vision models take images, and few take videos or PDFs. A text file goes to any model, as text, up to 60,000 characters. If a model refuses a file, iexcat asks it again without the file, tells you why, and doesn't send it to that model again. Pick another model in the menu and it gets the file.

Files are sent again with your next five messages, so you can ask more about them. One request carries the newest 10 files and at most 35 MB in all, counting those of earlier messages. Of any other file the model only sees the name: attach it again to go back to it. Pictures larger than 2,048 pixels are made smaller in the browser first.

Files are kept in the database with their conversation, count towards your backups, and are deleted with it. Only a signed-in browser can open them.

## Conversation controls

- Type a message and press **Enter** to send or **Shift+Enter** for a new line. Chat and voice share one conversation. With voice off, only the Brain is needed and replies are silent. With voice on, replies are spoken.
- **Attach files** with the paperclip, by pasting a screenshot, or by dropping them anywhere on the page. They wait above the text field and go with your next message, typed or spoken. A message takes up to 10 files, each up to 35 MB: images, videos (MP4, MOV, WebM), PDFs and text files. See [Attached files](#attached-files) for what your model needs.
- Click **Play** or press **Alt+V** (**Option+V** on Mac) to start continuous listening. Click **Stop** or press the same shortcut again to stop. With voice off, hold **Space** for one turn and release to send it. Change or disable either shortcut under **Settings → Voice shortcuts**. Shortcuts work on the conversation screen, not while typing.
- Open the **menu** beside Play to choose the provider, model, thinking effort, answer length and, under **Advanced**, the voice. These apply to the open conversation only, from the next reply; **Use defaults** goes back to Settings. New conversations start from Settings.
- The same menu has the microphone and speaker of this device. Allow microphone access to reveal device names. If your browser can’t route playback, choose the output in your system sound settings.
- **Text size** in the same menu, and under **Settings → Look**, makes the conversation's text smaller or larger.
- Use the two arrows beside the session title to collapse or reopen each desktop sidebar. Both positions are saved on the server.
- Drag a sidebar's inner edge to resize it, or the line above the text at the bottom of **Activity**. Double-click an edge for its usual size, or focus it and use the arrow keys. This browser remembers the sizes.
- Right-click a project or session in the left sidebar to open its menu. On a phone, press and hold it in the projects sheet instead. From the keyboard, press **Shift+F10** or the **Menu** key. The menu has **Rename**, **Pin** or **Unpin**, and **Delete**; a project's menu also has **New session**. Double-clicking the name in the desktop sidebar also renames it. **Delete** asks for a second click first. Deleting a project also deletes its sessions and its folder, with its `AGENTS.md` and `MEMORY.md`.

## Memory and time

Say "remember that…" and iexcat adds a line to the project's `MEMORY.md`. Say "forget that…" and it removes the lines that say it, or replaces a line when you correct it. The conversation itself still has what was said. You can also edit the file in the **Memory** tab.

iexcat knows your date and time. The time zone comes from the first browser that opens it; change it under **Settings → Date and time**.

## Web search

Ask iexcat to look something up, such as "find me the best-selling car", and keep talking. It says at once, in one short sentence, that it's searching, and reads the answer out later. It searches when you ask it to, or when you ask about something current it can't know. Ask for several things at once and each gets its own search; any number can run at the same time. Tavily goes first, through your own MCP server, and Brave Search takes over when Tavily fails or isn't set up. Your Brain model needs tool calling. To stop iexcat searching, turn off **Let iexcat search the web** under **Settings → Web search**.

**Tavily** runs through an MCP server that offers `tavily_search`, such as a Tavily-hikari proxy. Under **Settings → Web search**, paste its `tavily` entry from `~/.claude.json`, where Claude Code keeps it, and choose **Save**:

```json
"tavily": {
  "type": "http",
  "url": "https://your-hikari-proxy.example/mcp",
  "headers": { "Authorization": "Bearer <token>" }
}
```

The entry must be an `http` server with a Bearer token. Paste it alone, in braces or inside `mcpServers`, or paste the whole file. Only its URL and token are kept: anything pasted with it is dropped, and the box is cleared after each **Save**. A URL with a query string is refused, since Tavily's own URLs carry the key there: put the key in the `Authorization` header. Once saved, the server's host is shown with **Change server**, and its tokens work like other keys (see API keys). Settings checks each one by asking the server for its tools.

**Brave Search** keys go in the same section and work like other keys. Checking one costs a search, so a key that works isn't checked again for 6 hours. When every Tavily token is rate limited, a search goes to Brave Search at once instead of waiting.

Answers come one at a time, in the order the searches finished, and each starts with what it was about:

- **In continuous voice**, an answer is read out at a quiet moment: nobody is speaking, no reply is running, and nothing has happened for about 1.5 seconds. It never cuts in on you or on another answer, and your own turn comes first.
- **After push-to-talk**, waiting answers are read out right after your next push-to-talk reply, while the speaker is still open. Pressing the push-to-talk key during one of them stops it and starts a new turn.
- **While voice is off**, results wait.
- **A glowing line below the orb** is the search that is running or waiting. Click it to read what was found, hear it now or remove it. With several searches, **a thread runs from the orb to each**. It reaches its question when the answer is in, and moves with the voice while you hear it. Click a question to read what was found, or point at it to hear it now or remove it. The text below the orb folds the threads into one line. A running search grows by time, not by real progress, which search providers don't report.
- **Activity** in the right sidebar has the same searches on top and one line below for each thing said, searched or saved. Click a line, or move with the arrow keys, to read all of it at the bottom of the tab. There, the play button says a saved answer again, using your voice provider but not the Brain, and **−** and **+** change the size of the text.
- **Tell me now** gives you a waiting result at once: as text with voice off, spoken in continuous voice.
- **×** removes a search: a running one is cancelled, and a waiting one is dropped, even while it is being read out.
- **Stopping an answer** works like stopping any reply: talk over it, tap the orb or click **Stop**. Any stop pauses the remaining results until your next message, spoken or typed. An answer counts as heard once your browser has finished playing its first sentence, or once you stop it after its audio has started arriving. One that wasn't heard, because it failed or the connection dropped, goes back to the front of the queue, and the results pause in the same way.

Ask about a result at any time, even one still waiting to be read out ("what else did you find?"), and iexcat answers from that search's results. A waiting result you ask about this way isn't read out again later. Asking for a search that is still running starts nothing new; asking again for a finished one searches again. If every provider fails, its result says so and names each provider's error. A search still running after 60 seconds is stopped, and its result says it took too long. A search still running when iexcat restarts is reported as cut off: ask again.

The live search tests make one real search each: `:tavily_mcp` needs `TAVILY_MCP_URL` and `TAVILY_HIKARI_TOKEN` (your MCP server's URL and token) and spends one Tavily credit, and `:brave` needs `BRAVE_API_KEY` and makes one billed Brave request. Without them, they are excluded and listed like the other live tests (see Development).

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

To go back to an image from before web search, undo the web search migration first, with the current image and the app stopped. The older code can't read the rows that search writes. From the install folder (`/opt/iexcat`, or `./iexcat-data` in local mode):

```sh
docker compose stop app
docker compose run --rm app bin/iexcat eval 'Iexcat.Release.rollback(Iexcat.Repo, 20261221061856)'
```

Then run the installer with the older `--image`. This loses the searches, the notices that brought their answers, the conversations' records of the search tool calls, all attached files and each conversation's own menu choices, so copy `data/iexcat.db` first if they matter. The rest of the conversations stays. To go back only to an image from before attached files, undo nothing: it leaves them alone.

## Where things live

- Server: `/opt/iexcat` holds `.env` (secrets; keep it private), `Caddyfile` and `docker-compose.yml`.
- Data: `/opt/iexcat/data` (local mode: `./iexcat-data/data`). It holds the SQLite database `iexcat.db` and `projects/<slug>/AGENTS.md` and `MEMORY.md`, which you can edit over SSH or keep in git.
- Logs: `cd /opt/iexcat && docker compose logs -f app`. Health check: `/healthz`.

## Image

`install.sh` pulls `ghcr.io/zaalipro/iexcat:latest`. When that image can't be pulled (it hasn't been published, or the package is still private), the installer builds iexcat from this repository's `main` branch instead, which takes a few minutes. `./install.sh --build` (or `--local --build`) always builds from source.

The multi-arch image build for GitHub Actions is in [`deploy/github-actions/image.yml`](deploy/github-actions/image.yml). To turn it on, move it to `.github/workflows/image.yml` (GitHub only accepts that change from a token with the `workflow` permission, or from the web editor). It then builds `linux/amd64` and `linux/arm64` on every push: `latest` from `main`, a branch tag such as `feat-iexcat-v1` from `feat/*` branches, and `sha-<commit>` for each build. GitHub creates the package as private on the first push: make it public once (the package's settings on GitHub, "Change visibility") so installs need no login.

## Without Docker

A release also runs as a plain service behind a proxy on the same host: [`deploy/iexcat.service`](deploy/iexcat.service) is a systemd unit for it. It sets `IEXCAT_BIND=127.0.0.1`, so the app's port is not on the network; without that variable the app listens on every interface, as a container needs.

## Development

Elixir doesn't need to be installed: `bin/dev` runs commands with the pinned OTP 28 and Elixir 1.19 toolchain (Linux x86_64).

```sh
bin/dev mix setup
bin/dev mix phx.server   # http://localhost:4000
bin/dev mix test
node --experimental-default-type=module --test test/js/*.test.mjs
```

`mix assets.setup` also runs `npm ci` in `assets/` and copies the browser VAD files into `priv/static/vad/`.

Live tests call the real providers; offline tests use local fake endpoints, never mocks. `bin/dev` loads keys from `~/.config/iexcat-dev/keys.env` (`GROQ_API_KEY`, `ELEVENLABS_API_KEY`; optional `GROQ_API_KEY_OLD`, `COHERE_API_KEY`, `ANTHROPIC_*`, `RESPONSES_*`, `TAVILY_*`, `BRAVE_API_KEY`). Tests whose key or access is missing are excluded and listed at the start of the run.

- `IEXCAT_TEST_BRAIN_MODEL` picks the Groq chat model the tests use (default `openai/gpt-oss-20b`). Groq's free tier allows 100 requests a day per model, so switch models when one runs out.
- Tests that spend ElevenLabs credits (speech and transcription) only run with `IEXCAT_TEST_ELEVENLABS_CREDITS=1`. Tests that make the assistant speak run when Groq speech works, or with that same opt-in.
- Cohere tests (`:cohere`) need `COHERE_API_KEY` and make four requests with it per run (two key checks, two transcriptions), within a trial key's 20 a minute. Without it, a few tests still reach api.cohere.com with a made-up key, which Cohere rejects at no cost.
- Browser tests (Playwright for Python, WebKit and Firefox) build and start what they need:

```sh
bin/dev python -m pytest test/e2e -q
```

Set `IEXCAT_E2E_SPEAK=1` to also check spoken replies, playback and interrupting once a voice provider works.

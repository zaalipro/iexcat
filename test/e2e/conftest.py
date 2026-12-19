"""Playwright fixtures for the browser e2e tests.

The dev server runs on port 4020 against a fresh data dir under tmp/. It is
seeded with a password, one project and session, and Groq as Ears, Brain
and Mouth. The Groq key is read from the environment inside Elixir (bin/dev
loads it), so it never appears on a command line or in a file.

The fake microphone replaces getUserMedia with a stream that plays a
committed WAV about 1 s after the mic opens, then stays silent. It stands in
for the hardware; the server and providers are real.

The `release` fixture builds the production release and runs it on port
4040 against its own fresh data dir, as the installer would: secrets made
per run, the password given as an Argon2 hash, bin/migrate, then bin/server.
It gets no provider keys; the smoke test enters them in Settings.
"""

import base64
import json
import os
import secrets
import shutil
import signal
import subprocess
import tempfile
import time
import urllib.request
from dataclasses import dataclass
from pathlib import Path

import pytest
from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parents[2]
PORT = 4020
BASE_URL = f"http://127.0.0.1:{PORT}"
PASSWORD = "e2e-voice-pass"
SPEECH = ROOT / "test/fixtures/speech"

SEED = """
alias Iexcat.{Auth, Projects, Sessions, Settings}
:ok = Auth.change_password(System.fetch_env!("IEXCAT_E2E_PASSWORD"))
key = System.fetch_env!("GROQ_API_KEY")
:ok = Settings.put_secret("groq", key)
:ok = Settings.put_secret("brain", key)
:ok = Settings.put(["ears", "provider"], "groq")
:ok = Settings.put(["ears", "model"], "whisper-large-v3-turbo")
:ok = Settings.put(["brain", "format"], "openai_chat")
:ok = Settings.put(["brain", "base_url"], "https://api.groq.com/openai/v1")
:ok = Settings.put(["brain", "model"], System.get_env("IEXCAT_TEST_BRAIN_MODEL", "openai/gpt-oss-20b"))
:ok = Settings.put(["mouth", "provider"], "groq")
{:ok, project} = Projects.create_project("Voice check")
# Fresh sessions per browser engine: one for the spoken turn, one for the
# checks that must send nothing.
for engine <- ~w(webkit firefox), name <- [engine, engine <> "_quiet"] do
  {:ok, session} = Sessions.create_session(project.id)
  IO.puts("E2E_SESSION_#{name}=#{session.id}")
end
"""


@dataclass
class Server:
    base_url: str
    sessions: dict
    log: Path


def _env(data_dir):
    env = dict(os.environ)
    env.update(
        MIX_ENV="dev",
        PORT=str(PORT),
        IEXCAT_DATA_DIR=str(data_dir),
        IEXCAT_E2E_PASSWORD=PASSWORD,
    )
    return env


def _mix(env, *args):
    out = subprocess.run(
        [str(ROOT / "bin/dev"), "mix", *args],
        cwd=ROOT,
        env=env,
        capture_output=True,
        text=True,
        timeout=600,
    )
    if out.returncode != 0:
        raise RuntimeError(f"mix {args[0]} failed:\n{out.stdout[-2000:]}\n{out.stderr[-2000:]}")
    return out.stdout


def _wait_for(url, deadline):
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(url, timeout=2) as resp:
                if resp.status == 200:
                    return
        except OSError:
            pass
        time.sleep(0.5)
    raise TimeoutError(f"{url} did not answer")


@pytest.fixture(scope="session")
def server():
    (ROOT / "tmp").mkdir(exist_ok=True)
    tmp = Path(tempfile.mkdtemp(prefix="e2e-", dir=ROOT / "tmp"))
    data_dir = tmp / "data"
    data_dir.mkdir()
    env = _env(data_dir)
    log = tmp / "server.log"
    proc = None

    try:
        _mix(env, "do", "ecto.create", "--quiet", "+", "ecto.migrate", "--quiet")
        seeded = _mix(env, "run", "-e", SEED)
        sessions = {
            line.split("=")[0].removeprefix("E2E_SESSION_"): int(line.split("=")[1])
            for line in seeded.splitlines()
            if line.startswith("E2E_SESSION_")
        }

        with open(log, "w") as out:
            proc = subprocess.Popen(
                [str(ROOT / "bin/dev"), "mix", "phx.server"],
                cwd=ROOT,
                env=env,
                stdout=out,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        deadline = time.monotonic() + 180
        _wait_for(f"{BASE_URL}/healthz", deadline)
        _wait_for(f"{BASE_URL}/assets/js/app.js", deadline)
        yield Server(BASE_URL, sessions, log)
    finally:
        if proc is not None:
            _stop(proc)
            print("\n--- dev server log (tail) ---\n" + "".join(log.read_text().splitlines(True)[-80:]))
        shutil.rmtree(tmp, ignore_errors=True)


RELEASE_PORT = 4040
RELEASE_DIR = ROOT / "_build/prod/rel/iexcat"


@pytest.fixture(scope="session")
def release_build():
    # The release keeps its own copy of the digested assets; cleaning them
    # from priv/static leaves the working tree as it was.
    out = subprocess.run(
        [
            str(ROOT / "bin/dev"),
            "mix",
            "do",
            "assets.deploy,",
            "release",
            "--overwrite,",
            "phx.digest.clean",
            "--all",
        ],
        cwd=ROOT,
        env={**os.environ, "MIX_ENV": "prod"},
        capture_output=True,
        text=True,
        timeout=900,
    )
    if out.returncode != 0:
        raise RuntimeError(f"release build failed:\n{out.stdout[-2000:]}\n{out.stderr[-2000:]}")
    return RELEASE_DIR


def _release_env(data_dir):
    """Only what the installer's .env holds: no provider keys reach the server."""
    env = {k: os.environ[k] for k in ("PATH", "HOME", "LANG") if k in os.environ}
    env.update(
        IEXCAT_DATA_DIR=str(data_dir),
        SECRET_KEY_BASE=secrets.token_urlsafe(48),
        IEXCAT_ENCRYPTION_KEY=base64.b64encode(secrets.token_bytes(32)).decode(),
        PHX_HOST="127.0.0.1",
        PHX_SCHEME="http",
        IEXCAT_PUBLIC_PORT=str(RELEASE_PORT),
        PORT=str(RELEASE_PORT),
        RELEASE_DISTRIBUTION="none",
        RELEASE_TMP=str(data_dir.parent),
    )
    return env


def _release_run(env, *args):
    out = subprocess.run(
        [str(RELEASE_DIR / "bin" / args[0]), *args[1:]],
        env=env,
        capture_output=True,
        text=True,
        timeout=120,
    )
    if out.returncode != 0:
        raise RuntimeError(f"bin/{args[0]} failed:\n{out.stdout[-2000:]}\n{out.stderr[-2000:]}")
    return out.stdout


@pytest.fixture
def release(release_build):
    """A fresh production release on port 4040; yields its base URL."""
    (ROOT / "tmp").mkdir(exist_ok=True)
    tmp = Path(tempfile.mkdtemp(prefix="smoke-", dir=ROOT / "tmp"))
    data_dir = tmp / "data"
    env = _release_env(data_dir)
    log = tmp / "server.log"
    proc = None
    try:
        hashed = _release_run(
            {**env, "PW": PASSWORD},
            "iexcat",
            "eval",
            'IO.puts(Iexcat.Release.hash_password(System.get_env("PW")))',
        ).strip().splitlines()[-1]
        assert hashed.startswith("$argon2id$"), "hash_password did not return an Argon2id hash"
        env["IEXCAT_PASSWORD_HASH"] = hashed
        _release_run(env, "migrate")

        with open(log, "w") as out:
            proc = subprocess.Popen(
                [str(RELEASE_DIR / "bin/server")],
                env=env,
                stdout=out,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        base_url = f"http://127.0.0.1:{RELEASE_PORT}"
        _wait_for(f"{base_url}/healthz", time.monotonic() + 60)
        yield base_url
    finally:
        if proc is not None:
            _stop(proc)
            print("\n--- release log (tail) ---\n" + "".join(log.read_text().splitlines(True)[-80:]))
        shutil.rmtree(tmp, ignore_errors=True)


def _stop(proc):
    try:
        os.killpg(proc.pid, signal.SIGTERM)
        proc.wait(timeout=20)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait(timeout=10)
    except ProcessLookupError:
        pass


@pytest.fixture(scope="session")
def playwright_instance():
    with sync_playwright() as p:
        yield p


FIREFOX_PREFS = {
    # Headless Firefox would otherwise keep the fake mic's AudioContext suspended.
    "media.autoplay.default": 0,
    "media.autoplay.block-webaudio": False,
}


@pytest.fixture(params=["webkit", "firefox"])
def engine(request):
    return request.param


@pytest.fixture
def browser(engine, playwright_instance):
    opts = {"firefox_user_prefs": FIREFOX_PREFS} if engine == "firefox" else {}
    browser = getattr(playwright_instance, engine).launch(**opts)
    yield browser
    browser.close()


def fake_mic_script(wav_name=None, delay_s=1.0, extra=()):
    """Init script: getUserMedia returns a stream that plays the WAV once.

    `window.__say(name)` plays one of the `extra` WAVs into the open mic now.
    """
    b64 = lambda name: base64.b64encode((SPEECH / name).read_bytes()).decode()
    wavs = {name: b64(name) for name in [*extra, *([wav_name] if wav_name else [])]}
    return """
(() => {
  const WAVS = %s, FIRST = %s, DELAY = %f
  const bytes = name => Uint8Array.from(atob(WAVS[name]), c => c.charCodeAt(0))
  async function play(ctx, dest, name, at) {
    const src = ctx.createBufferSource()
    src.buffer = await ctx.decodeAudioData(bytes(name).buffer)
    src.connect(dest)
    src.start(at)
  }
  async function fakeMic() {
    const ctx = new AudioContext()
    await ctx.resume()
    const dest = ctx.createMediaStreamDestination()
    if (FIRST) await play(ctx, dest, FIRST, ctx.currentTime + DELAY)
    window.__say = name => play(ctx, dest, name, ctx.currentTime)
    // Keeps the track carrying (silent) audio after the WAV ends, as a real
    // mic does; Firefox stops delivering frames once no source is playing.
    const silence = ctx.createConstantSource()
    silence.offset.value = 0
    silence.connect(dest)
    silence.start()
    return dest.stream
  }
  // On the prototype: WebKit may hand out a fresh navigator.mediaDevices later.
  MediaDevices.prototype.getUserMedia = () => fakeMic()
})()
""" % (json.dumps(wavs), json.dumps(wav_name), delay_s)


# Records every event pushed on any WebSocket (binary ones as "<binary>") and
# every text the state line shows, so the tests can check order without
# racing short states.
RECORDER = """
(() => {
  window.__sent = []
  window.__states = []
  const send = WebSocket.prototype.send
  WebSocket.prototype.send = function (data) {
    if (typeof data !== "string") window.__sent.push("<binary>")
    else {
      try {
        const msg = JSON.parse(data)
        if (Array.isArray(msg)) window.__sent.push(msg[3])
      } catch (_) {}
    }
    return send.call(this, data)
  }
  const watch = () => {
    const el = document.getElementById("state-line")
    const text = el && el.textContent.trim().replace(/\\s+/g, " ")
    if (text && window.__states[window.__states.length - 1] !== text) window.__states.push(text)
  }
  document.addEventListener("DOMContentLoaded", () => {
    new MutationObserver(watch).observe(document.body, {subtree: true, childList: true, characterData: true})
    watch()
  })
})()
"""


# True when the state line showed `seq` in this order (other states may sit between).
SEEN_IN_ORDER = """seq => {
  let i = 0
  for (const s of window.__states) if (s === seq[i]) i++
  return i === seq.length
}"""


def wait_for_states(page, seq, timeout_ms):
    page.wait_for_function(SEEN_IN_ORDER, arg=seq, timeout=timeout_ms)


def sign_in(page, base_url):
    page.goto(f"{base_url}/login")
    page.fill("input[name=password]", PASSWORD)
    page.click("button[type=submit]")
    page.wait_for_url(lambda url: "/login" not in url)


def log_page(page):
    """Browser console, errors and failed requests, shown by pytest on failure."""
    page.on("console", lambda m: print(f"[console.{m.type}] {m.text}"))
    page.on("pageerror", lambda e: print(f"[pageerror] {e}"))
    page.on("requestfailed", lambda r: print(f"[requestfailed] {r.url} {r.failure}"))


@pytest.fixture
def mic_delay():
    """Seconds between the mic opening and the WAV; a test may parametrize it."""
    return 1.0


@pytest.fixture
def page(browser, server, mic_delay):
    context = browser.new_context(viewport={"width": 1440, "height": 900})
    context.add_init_script(fake_mic_script("two_plus_two.wav", mic_delay))
    context.add_init_script(RECORDER)
    page = context.new_page()
    # Shown by pytest when a test fails (or always with -s).
    log_page(page)
    page.on("requestfinished", lambda r: "/vad/" in r.url and print(f"[vad] {r.url}"))
    sign_in(page, server.base_url)
    yield page
    context.close()

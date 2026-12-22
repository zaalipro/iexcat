"""Release smoke test: the spec's end-to-end path against the production release.

Each configuration starts a fresh release (no keys, no projects), signs in,
creates a project, sets up Groq in Settings through the UI and runs a spoken
turn with the fake mic ("Please remember that my favourite colour is
green."). Groq, Whisper and the Brain are real.

Groq refuses Orpheus text-to-speech on this account (terms not accepted), so
by default the turn checks what is reachable without a Mouth: the memory
tool still runs (a reply's text is only spoken after the tool call), the
toast and MEMORY.md change, the reply appears as text without a setup
warning and the state returns to Listening.
With IEXCAT_E2E_SPEAK=1 and a working Mouth it checks Speaking, both sides
of the Transcript and an interrupt by tapping the orb mid-reply.
"""

import os
import re

import pytest
from playwright.sync_api import expect

from conftest import RECORDER, fake_mic_script, log_page, sign_in, wait_for_states

SPEAK = os.environ.get("IEXCAT_E2E_SPEAK") == "1"
BRAIN_URL = "https://api.groq.com/openai/v1"
BRAIN_MODEL = os.environ.get("IEXCAT_TEST_BRAIN_MODEL", "openai/gpt-oss-20b")
PROJECT = "TikTok recommendation"


@pytest.mark.parametrize(
    "engine, viewport",
    [
        pytest.param("webkit", (1440, 900), id="webkit-1440"),
        pytest.param("firefox", (1440, 900), id="firefox-1440"),
        pytest.param("webkit", (390, 844), id="webkit-390"),
    ],
)
def test_smoke(release, browser, viewport):
    phone = viewport[0] < 1024
    width, height = viewport
    context = browser.new_context(viewport={"width": width, "height": height})
    context.add_init_script(
        fake_mic_script("remember_green.wav", extra=["count_to_thirty.wav"])
    )
    context.add_init_script(RECORDER)
    page = context.new_page()
    log_page(page)
    try:
        sign_in(page, release)
        create_project(page, phone)
        open_settings(page, phone)
        set_up_groq(page)
        page.click("#close-settings")
        spoken_turn(page, phone)
    finally:
        context.close()


def create_project(page, phone):
    page.fill("#new-project-empty-name", PROJECT)
    page.click("#new-project-empty button[type=submit]")
    page.wait_for_url(re.compile(r"/s/\d+$"))
    where = "#project-menu" if phone else "#rail .proj.open"
    expect(page.locator(where)).to_contain_text(PROJECT)


def open_settings(page, phone):
    if phone:
        page.click("#project-menu")
        sheet = page.locator("#proj-sheet")
        expect(sheet).to_be_visible()
        expect(sheet).to_contain_text(PROJECT)
        page.click("#sheet-settings")
    else:
        page.click("#rail-settings")
    expect(page.locator("#settings-panel")).to_be_visible()


def paste_key(page, form, env_name):
    """Pastes the key from the environment and submits it. Never logged.

    A provider's first key form gives way to its key list; the Add form is
    cleared for the next key.
    """
    field = page.locator(f"{form} input[name=api_key]")
    field.fill(os.environ[env_name])
    page.locator(f"{form} button[type=submit]").click()
    if form.endswith("-key-form"):
        expect(page.locator(form)).to_have_count(0)
    else:
        expect(field).to_be_empty()


def key_status(page, provider, position):
    """The check line inside the bar of the key tried at `position`."""
    return page.locator(f"#{provider}-keys > li .kb-stat").nth(position)


def set_up_groq(page):
    draft = page.locator("#elevenlabs-key-input")
    draft.fill("unsaved-example")
    draft.press("Tab")
    paste_key(page, "#groq-key-form", "GROQ_API_KEY")
    expect(key_status(page, "groq", 0)).to_contain_text("Works.", timeout=20_000)
    expect(draft).to_have_value("unsaved-example")
    expect(page.locator("#elevenlabs-backup-form")).to_have_count(0)
    draft.fill("")
    paste_key(page, "#groq-backup-form", "GROQ_API_KEY_OLD")
    expect(key_status(page, "groq", 1)).to_contain_text("Works.", timeout=20_000)

    choose(page, "#ears-form", "Groq", "groq")
    choose(page, "#mouth-form", "Groq", "groq")
    if not SPEAK:
        expect(page.locator("#groq-mouth-error a")).to_contain_text("terms", timeout=30_000)
    choose(page, "#brain-form", "OpenAI Chat", "openai_chat")

    page.fill("#brain-base", BRAIN_URL)
    page.press("#brain-base", "Tab")
    paste_key(page, "#brain-key-form", "GROQ_API_KEY")
    models = page.locator("#brain-model")
    expect(models).to_be_attached(timeout=20_000)
    expect(page.locator("#brain-models-error")).to_have_count(0)
    # The list comes from the endpoint; a model it doesn't offer is typed in.
    if models.locator(f'option[value="{BRAIN_MODEL}"]').count():
        models.select_option(BRAIN_MODEL)
        expect(models).to_have_value(BRAIN_MODEL)
    else:
        models.select_option("__custom__")
        page.fill("#brain-custom-model", BRAIN_MODEL)
        page.press("#brain-custom-model", "Tab")
        expect(page.locator("#brain-custom-model")).to_have_value(BRAIN_MODEL)


def choose(page, form, label, value):
    page.locator(f"{form} .seg label", has_text=label).click()
    expect(page.locator(f"{form} input[type=radio][value={value}]")).to_be_checked()


def spoken_turn(page, phone):
    page.wait_for_selector("[data-phx-main].phx-connected")
    page.evaluate("window.__states = []")
    page.click("#orb")

    # The memory tool runs before any of the reply is spoken.
    expect(page.locator("#toast.on")).to_contain_text("Saved to memory", timeout=45_000)
    wait_for_states(page, ["Listening", "Thinking"], 1_000)

    if SPEAK:
        wait_for_states(page, ["Listening", "Thinking", "Speaking", "Listening"], 60_000)
    else:
        wait_for_states(page, ["Listening", "Thinking", "Listening"], 45_000)
        expect(page.locator("#chat-thread .chat-message:not(.you)").last).to_be_visible()
        expect(page.locator("#voice-note")).not_to_contain_text("accept this model's terms")

    open_pane(page, phone, "notes")
    page.click("#tab-memory")
    expect(page.locator("#memory")).to_have_value(re.compile("green", re.I))

    if phone:
        page.click("#close-side")
    transcript = open_pane(page, phone, "transcript")
    said = re.compile(r"favou?rite colou?r is green", re.I)
    expect(transcript.locator(".msg.you")).to_contain_text(said)
    expect(transcript.locator(".msg.note")).to_contain_text("Saved to memory")
    answer = transcript.locator(".msg:not(.you):not(.note)").last
    expect(answer).to_be_visible()
    if SPEAK:
        expect(answer).to_contain_text("green")
    if phone:
        # The live conversation shrinks into the pill while a sheet is open.
        expect(page.locator("#pill")).to_be_visible()
        expect(page.locator("#pill")).to_contain_text("Listening")
        page.click("#pill")
        expect(page.locator("#pill")).to_be_hidden()

    if SPEAK:
        interrupt_mid_reply(page)

    sent = page.evaluate("window.__sent")
    assert "turn_start" in sent and "turn_end" in sent


def open_pane(page, phone, tab):
    if phone:
        page.click(f"#open-{tab}")
        expect(page.locator("#side")).to_be_visible()
    else:
        page.click(f"#tab-{tab}")
    return page.locator("#transcript")


def interrupt_mid_reply(page):
    page.evaluate("window.__states = []")
    page.evaluate("window.__say('count_to_thirty.wav')")
    wait_for_states(page, ["Thinking", "Speaking"], 45_000)
    page.click("#orb")
    expect(page.locator("#state-line")).to_have_text("Listening", timeout=1_000)

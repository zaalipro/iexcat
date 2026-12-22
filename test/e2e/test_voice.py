"""A spoken turn in the browser: fake mic -> VAD -> channel -> Groq Ears and Brain.

By default Orpheus terms are pending, so both sides should be readable
without any configuration warning in the conversation, and the state should
return to Listening. With IEXCAT_E2E_SPEAK=1 and a working Mouth it checks
the full turn, the spoken answer and that playback never triggers an
interrupt (echo check).
"""

import os
import re

import pytest
from playwright.sync_api import expect

from conftest import wait_for_states

SPEAK = os.environ.get("IEXCAT_E2E_SPEAK") == "1"


def open_transcript(page):
    page.click("#tab-transcript")
    return page.locator("#transcript")


def test_spoken_turn(page, server, engine):
    page.goto(f"{server.base_url}/s/{server.sessions[engine]}")
    page.wait_for_selector("[data-phx-main].phx-connected")
    page.evaluate("window.__states = []")

    page.click("#orb")
    wait_for_states(page, ["Listening", "Thinking"], 30_000)

    if SPEAK:
        wait_for_states(page, ["Listening", "Thinking", "Speaking"], 20_000)
        wait_for_states(page, ["Listening", "Thinking", "Speaking", "Listening"], 60_000)
        reply = open_transcript(page).locator(".entry.is-answer").last
        expect(reply).to_contain_text(re.compile(r"\bfour\b|\b4\b", re.I))
    else:
        wait_for_states(page, ["Listening", "Thinking", "Listening"], 30_000)
        expect(page.locator("#chat-thread .chat-message:not(.you)").last).to_contain_text(
            re.compile(r"\bfour\b|\b4\b", re.I)
        )
        expect(page.locator("#voice-note")).not_to_contain_text("accept this model's terms")
        said = open_transcript(page).locator(".entry.is-you")
        expect(said).to_contain_text(re.compile(r"\b(two|2) plus (two|2)\b", re.I))

    sent = page.evaluate("window.__sent")
    assert "turn_start" in sent and "turn_end" in sent
    # The fake mic is silent after the question, so nothing may interrupt.
    assert "interrupt" not in sent


# The WAV (3.1 s) starts 3 s after the mic opens, so mute lands before it.
@pytest.mark.parametrize("mic_delay", [3.0])
def test_muted_mic_sends_nothing_and_pause_stops(page, server, engine):
    page.goto(f"{server.base_url}/s/{server.sessions[engine + '_quiet']}")
    page.wait_for_selector("[data-phx-main].phx-connected")

    page.click("#orb")
    expect(page.locator("#state-line")).to_contain_text("Listening", timeout=15_000)
    page.evaluate("window.__sent = []")

    page.click("#mute")
    expect(page.locator("#mute")).to_have_attribute("aria-pressed", "true")
    expect(page.locator("#state-line")).to_have_attribute("data-say", "Muted")
    # The question plays into the muted mic: no turn and no audio may leave.
    page.wait_for_timeout(8_000)
    sent = page.evaluate("window.__sent")
    assert "turn_start" not in sent and "<binary>" not in sent, sent

    page.click("#mute")
    expect(page.locator("#state-line")).not_to_have_attribute("data-say", "Muted")
    page.click("#pause")
    expect(page.locator("#state-line")).to_contain_text("Click the orb to talk")
    assert "pause" in page.evaluate("window.__sent")

"""Text fields on the phone layout and the session title. No provider calls.

iOS Safari zooms into a focused field whose font is under 16px, and the
fixed-height layout then stays zoomed, so every visible text field on the
phone layout must be at least 16px. The session title can be renamed on the
phone too, and a cleared title shows the stored one again.
"""

from playwright.sync_api import expect

from conftest import log_page, sign_in

# Font sizes (px) of the text fields on the page, by id or class.
SMALL_FIELDS = """() => [...document.querySelectorAll(
  "input:not([type=hidden]):not([type=checkbox]):not([type=range]):not([type=radio]), textarea, select"
)].map(el => [el.id || el.className || el.name, parseFloat(getComputedStyle(el).fontSize)])
  .filter(([, size]) => size < 16)"""


def new_page(browser, server, width, height):
    context = browser.new_context(viewport={"width": width, "height": height})
    page = context.new_page()
    log_page(page)
    return context, page


def test_phone_fields_are_16px_and_title_renames(browser, server, engine):
    context, page = new_page(browser, server, 390, 844)
    try:
        page.goto(f"{server.base_url}/login")
        assert page.evaluate(SMALL_FIELDS) == []

        sign_in(page, server.base_url)
        session = server.sessions[engine + "_quiet"]
        page.goto(f"{server.base_url}/s/{session}")
        page.wait_for_selector("[data-phx-main].phx-connected")
        assert page.evaluate(SMALL_FIELDS) == []

        title = page.locator("#session-title-phone")
        expect(title).to_be_visible()
        title.fill(f"Phone title {engine}")
        title.press("Enter")
        expect(page).to_have_title(f"Phone title {engine} · iexcat", timeout=5_000)

        page.reload()
        page.wait_for_selector("[data-phx-main].phx-connected")
        expect(page.locator("#session-title-phone")).to_have_value(f"Phone title {engine}")

        page.goto(f"{server.base_url}/settings")
        page.wait_for_selector("#settings-panel")
        assert page.evaluate(SMALL_FIELDS) == []
    finally:
        context.close()


def test_cleared_title_shows_the_stored_one_again(browser, server, engine):
    context, page = new_page(browser, server, 1440, 900)
    try:
        sign_in(page, server.base_url)
        session = server.sessions[engine + "_quiet"]
        page.goto(f"{server.base_url}/s/{session}")
        page.wait_for_selector("[data-phx-main].phx-connected")

        title = page.locator("#session-title")
        title.fill(f"Laptop title {engine}")
        title.press("Enter")
        expect(page).to_have_title(f"Laptop title {engine} · iexcat", timeout=5_000)

        title.fill("")
        title.blur()
        expect(title).to_have_value(f"Laptop title {engine}", timeout=5_000)
        expect(page).to_have_title(f"Laptop title {engine} · iexcat")
    finally:
        context.close()

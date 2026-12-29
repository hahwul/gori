"""Check both Theme Playground locales against hwaro serve with Playwright."""

import json
import os
import sys
from pathlib import Path

from playwright.sync_api import expect, sync_playwright


def check(page, prefix, width):
    page.set_viewport_size({"width": width, "height": 900})
    page.goto(prefix + "guide/")
    nav = ".top-nav"
    if width < 860:
        page.locator(".nav-compact-trigger").click()
        nav = ".nav-compact"
    page.locator(nav + ' a[href$="/themes/"]').click()
    expect(page.locator("#workspace")).to_be_visible()
    assert page.evaluate("document.documentElement.scrollWidth <= innerWidth")
    assert page.locator("h1").bounding_box()["y"] >= page.locator(".docs-header").bounding_box()["height"]

    art = page.locator(".pg-title .section-orbit")
    expect(art).to_have_attribute("data-orbit", "meridian")
    expect(art).to_have_attribute("aria-hidden", "true")
    assert art.bounding_box()["width"] > 60
    assert art.evaluate("svg => svg.getBBox().width > 0")

    expect(page.locator("#history")).to_contain_text("METHOD")
    expect(page.locator("#history")).to_contain_text("/preview")
    cards = page.locator(".pg-card")
    expect(cards).to_have_count(len(themes))
    page.locator('[data-filter="light"]').click()
    expect(cards.filter(has_text="najeon")).not_to_be_visible()
    cards.filter(has_text="hanji").click()
    expect(page.locator("#base")).to_have_value("hanji")
    page.locator('[data-pane="settings"]').click()
    expect(page.locator("#settings")).to_contain_text("Appearance")
    expect(page.locator("#settings")).to_contain_text("hanji")
    page.locator('[data-pane="detail"]').click()
    expect(page.locator("#detail")).to_contain_text("application/json")
    expect(page.locator("#detail")).to_contain_text('"hanji"')
    assert page.locator("#terminal").evaluate("el => el.scrollWidth <= el.clientWidth")

    page.locator('#fields button').first.click()
    page.locator("#random").click()
    expect(page.locator("#color-bg")).to_have_value(themes["hanji"]["bg"])
    expect(page.locator("#custom")).to_have_text("true")
    page.locator("#reset").click()
    expect(page.locator("#mode")).to_be_enabled()
    expect(page.locator("#custom")).to_have_text("false")

    # Contrast needs to hold on the selected row as well as the canvas.
    page.locator('[aria-label="accent_bg hex"]').fill(themes["hanji"]["text_bright"])
    expect(page.locator("#contrast")).to_be_visible()
    page.locator("#contrast summary").click()
    expect(page.locator("#contrast ul")).to_contain_text("text_bright / accent_bg")
    page.locator("#reset").click()
    expect(page.locator("#contrast-ok")).to_be_visible()

    page.locator('[data-group="syntax"]').click()
    page.locator('input[aria-label="syn_header hex"]').fill("#123456")
    header = page.locator("#detail span").filter(has_text="cache-control")
    expect(header).to_have_css("color", "rgb(18, 52, 86)")
    page.locator("#reset").click()

    page.locator('[data-group="text"]').click()
    entry = page.locator('[aria-label="accent hex"]')
    entry.fill("#12345678")
    expect(page.locator("#hex-error")).to_be_visible()
    expect(page.locator("#color-accent")).to_have_value(themes["hanji"]["accent"])
    entry.press("Tab")
    expect(entry).to_have_value(themes["hanji"]["accent"])
    expect(page.locator("#hex-error")).not_to_be_visible()
    page.locator('input[aria-label="text hex"]').fill(themes["hanji"]["bg"])
    expect(page.locator("#contrast")).to_be_visible()
    page.locator("#contrast summary").click()
    expect(page.locator("#contrast li").first).to_contain_text("text / bg")

    def upload(data):
        page.locator("#file").set_input_files({
            "name": "custom.json", "mimeType": "application/json", "buffer": data
        })

    upload(b'{"base":"najeon","accent":"#123456"}')
    expect(page.locator("#color-accent")).to_have_value("#123456")
    expect(page.locator("#base")).to_have_value("najeon")
    upload(b'{"base":"missing"}')
    expect(page.locator("#notice")).to_be_visible()
    expect(page.locator("#base")).to_have_value("najeon")

    page.locator("#copy").click()
    expect(page.locator("#notice")).to_have_text(page.locator("#notice").get_attribute("data-copied"))
    copied = json.loads(page.evaluate("navigator.clipboard.readText()"))
    assert copied == {"base": "najeon", "accent": "#123456"}
    with page.expect_download() as saved:
        page.locator("#download").click()
    assert json.loads(saved.value.path().read_text()) == copied
    assert saved.value.suggested_filename == "najeon-custom.json"
    page.locator(".pg-field", has=page.locator("#color-accent")).locator("button").click()
    page.locator("#mode").select_option("light")
    page.locator("#share").click()
    expect(page.locator("#notice")).to_have_text(page.locator("#notice").get_attribute("data-shared"))
    url = page.evaluate("navigator.clipboard.readText()")
    assert "#theme=" in url and "locks=" not in url and "mode=" not in url

    # The language switch keeps the draft, locks and generation mode.
    page.locator(".lang-switch a:not(.is-current)").click()
    expect(page.locator("html")).to_have_attribute("lang", "ko" if prefix == "/" else "en")
    expect(page.locator("#base")).to_have_value("najeon")
    expect(page.locator("#mode")).to_have_value("light")
    page.locator('[data-group="text"]').click()
    expect(page.locator("#color-accent")).to_have_value("#123456")
    page.locator("#random").click()
    expect(page.locator("#color-accent")).to_have_value("#123456")

    page.goto("about:blank")
    page.goto(url)
    expect(page.locator("#mode")).to_have_value("dark")
    page.locator('[data-group="text"]').click()
    expect(page.locator("#fields button[aria-pressed=true]")).to_have_count(0)
    expect(page.locator("#color-accent")).to_have_value("#123456")
    page.locator("#themeToggle").click()
    expect(page.locator("#color-accent")).to_have_value("#123456")


if __name__ == "__main__":
    themes = json.loads((Path(__file__).parents[1] / "static/data/themes.json").read_text())
    with sync_playwright() as playwright:
        browser = playwright.chromium.launch(executable_path=os.getenv("CHROMIUM"))
        base = sys.argv[1] if len(sys.argv) > 1 else "http://localhost:3000/"
        page = browser.new_page(base_url=base, permissions=["clipboard-read", "clipboard-write"])
        errors = []
        page.on("pageerror", lambda error: errors.append(str(error)))
        for prefix in ("/", "/ko/"):
            for width in (1440, 390):
                check(page, prefix, width)
        page.route("**/data/theme-samples.json", lambda route: route.abort())
        page.goto("/themes/")
        expect(page.locator("#preview-error")).to_be_visible()
        page.locator("#base").select_option("hanji")
        expect(page.locator("#color-bg")).to_have_value(themes["hanji"]["bg"])
        expect(page.locator("#download")).to_be_enabled()
        assert not errors, errors
        browser.close()

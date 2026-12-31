"""Exercise the documentation in Chromium against a running hwaro serve."""

import os
import sys
from urllib.parse import urljoin

from playwright.sync_api import expect, sync_playwright


def check_static_home(page):
    page.goto("/")
    page.wait_for_selector(".home-rail a.is-on")
    page.evaluate("""() => {
        const context = document.getElementById("homeArt").getContext("2d")
        const put = context.putImageData.bind(context)
        window.paints = 0
        context.putImageData = (...args) => { window.paints++; put(...args) }
    }""")
    page.locator("#themeToggle").click()
    page.wait_for_function("paints > 0")
    # Wait for a quiet run of frames, allowing the initial artwork to load.
    page.wait_for_function("""() => {
        window.quiet = window.previousPaints === paints ? window.quiet + 1 : 0
        window.previousPaints = paints
        return window.quiet >= 4
    }""")
    page.evaluate("window.scrollTo(0, document.body.scrollHeight)")
    expect(page.locator(".home-rail a").last).to_have_class("is-on")
    page.wait_for_function("paints > previousPaints")
    page.locator("#themeToggle").click()


def check_cover(page, name):
    art = page.locator("main .section-orbit")
    expect(art).to_have_attribute("data-orbit", name)
    expect(art).to_have_attribute("aria-hidden", "true")
    assert art.evaluate("svg => svg.getBBox().width > 0")
    bounds = art.bounding_box()
    if name == "moonrise":
        assert page.locator(".book-front").evaluate("el => el.scrollHeight <= el.clientHeight + 1")
        title = page.locator(".cover-title").bounding_box()
        assert title["y"] + title["height"] <= bounds["y"]
        assert bounds["y"] + bounds["height"] <= page.locator(".cover-foot").bounding_box()["y"]
    else:
        title = page.locator("main h1").bounding_box()
        assert title["x"] + title["width"] <= bounds["x"] + 1
    if page.locator(".intro-heading").count():
        assert bounds["y"] + bounds["height"] <= page.locator(".document-body").bounding_box()["y"]


def check_header(page, prefix):
    page.goto(prefix + "getting-started/")
    expect(page.locator("h1")).to_have_text("시작하기" if prefix == "/ko/" else "Getting Started")
    check_cover(page, "horizon")
    logo = page.locator(".logo-mark").first
    menu = page.locator("#logo-menu")
    logo.click(button="right")
    expect(menu).to_be_visible()
    page.keyboard.press("Escape")
    expect(menu).to_be_hidden()
    logo.click(button="right")
    expect(menu).to_be_visible()
    page.locator("h1").click()
    expect(menu).to_be_hidden()
    controls = page.locator(".header-right > *")
    expect(controls).to_have_count(4)
    boxes = [control.bounding_box() for control in controls.all()]
    assert len({(box["y"], box["height"]) for box in boxes}) == 1, boxes
    trigger = page.locator(".search-trigger")
    if page.viewport_size["width"] >= 1100:
        assert boxes[0]["height"] == 32, boxes
        expect(trigger.locator("span")).to_be_visible()
        expect(trigger.locator("kbd")).to_be_visible()
    else:
        expect(trigger.locator("span")).to_be_hidden()
        expect(trigger.locator("kbd")).to_be_hidden()
    for label in trigger.locator(":is(span, kbd):visible").all():
        assert label.evaluate("""el => {
            const range = document.createRange()
            range.selectNodeContents(el)
            return range.getClientRects().length === 1
        }""")
    page.locator('.catalog-card[href$="/quick-start/"]').click()
    expect(page.locator("h1")).to_have_text("빠른 시작" if prefix == "/ko/" else "Quick Start")
    check_cover(page, "comet")
    for slug, art in (("installation", "liftoff"), ("ai-setup", "relay"), ("configuration", "compass")):
        page.goto(prefix + "getting-started/" + slug + "/")
        check_cover(page, art)
    page.goto(prefix + "playbooks/")
    check_cover(page, "moonrise")
    viewport = page.viewport_size
    if viewport["width"] == 390:
        page.set_viewport_size({"width": 320, "height": viewport["height"]})
        check_cover(page, "moonrise")
        page.set_viewport_size(viewport)


def check_reading(page, prefix):
    page.goto(prefix + "guide/")
    check_cover(page, "binary")
    paths = page.locator("#topics a")
    expect(paths).to_have_count(2)
    expect(paths.first).to_have_attribute("href", urljoin(page.url, "../getting-started/quick-start/"))
    expect(paths.last).to_have_attribute("href", urljoin(page.url, "../playbooks/"))
    expect(paths.last).to_be_in_viewport()
    expect(page.locator('#tocRail a[href^="#group-"]')).to_have_count(4)

    page.goto(prefix + "guide/hotkeys/")
    expect(page.locator('main a[rel="prev"]')).to_have_attribute("href", urljoin(page.url, "../wallpapers/"))
    expect(page.locator("article")).not_to_contain_text("**")
    expect(page.locator("article strong code", has_text="Settings: Key Bindings").first).to_be_visible()
    chord = page.locator(".key-input", has_text="Ctrl + P").first
    expect(chord.locator("kbd")).to_have_text(["Ctrl", "P"])
    expect(page.locator("pre kbd")).to_have_count(0)
    links = page.locator("#tocRail a")
    expect(links.first).to_have_attribute("aria-current", "location")
    # Skip several headings in a single frame, without a TOC click.
    middle = links.nth(links.count() // 2)
    # Let Chromium finish the previous scroll before sending a keyboard jump.
    # Otherwise it can consume End while committing scrollIntoView on mobile.
    middle.evaluate("""link => new Promise(done => {
        document.addEventListener("scrollend", () => requestAnimationFrame(() => done()), {once: true})
        document.getElementById(link.dataset.target).scrollIntoView()
    })""")
    expect(middle).to_have_attribute("aria-current", "location")
    page.keyboard.press("End")
    expect(links.last).to_have_attribute("aria-current", "location")
    if page.viewport_size["width"] >= 1200:
        expect(links.last).to_be_in_viewport()
    else:
        expect(page.locator(".toc-current")).to_have_text(links.last.text_content())
    page.keyboard.press("Home")
    expect(links.first).to_have_attribute("aria-current", "location")


def check_search_and_contents(page, prefix):
    # Search within the open article. A fragment jump keeps the dialog's DOM.
    trigger = page.locator(".search-trigger")
    trigger.focus()
    page.keyboard.press("Control+k")
    field = page.locator("#searchInput")
    expect(field).to_be_focused()
    results = page.locator(".search-result-item")
    field.fill("<")
    expect(results).to_have_count(10)
    expect(results.locator("mark").first).to_have_text("<")
    field.press("ArrowUp")
    expect(page.locator(".search-result-item.active")).to_have_attribute("data-index", "9")
    field.fill("MCP")
    expect(results.first).to_have_attribute("href", prefix + "guide/mcp/")
    field.press("ArrowDown")
    expect(page.locator(".search-result-item.active")).to_have_attribute("data-index", "1")
    first = results.first.element_handle()
    field.fill(" mcp ")
    expect(page.locator(".search-result-item.active")).to_have_attribute("data-index", "0")
    assert first.evaluate("row => row === document.querySelector('.search-result-item')")
    heading = page.locator("#palette-search")
    link = page.locator('#tocRail a[data-target="palette-search"]')
    field.fill(link.text_content())
    expect(results.first).to_have_attribute("href", prefix + "guide/hotkeys/#palette-search")
    expect(results.first.locator(".search-path")).to_contain_text("/")
    field.press("Enter")
    expect(page.locator("#searchOverlay")).to_be_hidden()
    expect(heading).to_be_in_viewport()

    expect(link).to_have_attribute("aria-current", "location")
    if page.viewport_size["width"] < 1200:
        page.locator(".toc-title").click()
    toggle = page.locator(".toc-group", has=page.locator('a[data-target="palette-search"]')).locator("button")
    expect(toggle).to_have_attribute("aria-expanded", "true")
    toggle.press("Space")
    expect(link).to_be_hidden()
    toggle.press("Enter")
    expect(link).to_be_visible()
    expect(heading).to_be_in_viewport()


def check_viewer(page, prefix):
    page.goto(prefix + "guide/space-menu-and-palette/")
    opener = page.locator(".shot-open").first
    opener.press("Enter")
    dialog = page.locator(".shot-viewer")
    expect(dialog).to_be_visible()
    expect(dialog.locator("output")).to_have_text("100%")
    stage = dialog.locator(".shot-stage")
    page.wait_for_function("document.querySelector('.shot-stage img').naturalWidth > 0")
    assert stage.evaluate("s => s.scrollHeight <= s.clientHeight + 1")
    page.keyboard.press("-")
    expect(dialog.locator('[data-zoom="-1"]')).to_be_disabled()
    page.keyboard.press("=")
    expect(dialog.locator("output")).to_have_text("125%")
    assert stage.evaluate("s => s.scrollWidth > s.clientWidth && s.scrollLeft > 0")
    dialog.locator('[data-zoom="-1"]').click()
    expect(dialog.locator("output")).to_have_text("100%")
    page.keyboard.press("Escape")
    expect(dialog).to_be_hidden()
    expect(opener).to_be_focused()
    opener.press("Enter")
    for _ in range(6):
        page.keyboard.press("+")
    expect(dialog.locator("output")).to_have_text("400%")
    expect(dialog.locator('[data-zoom="1"]')).to_be_disabled()
    page.keyboard.press("Escape")
    expect(opener).to_be_focused()
    opener.press("Enter")
    expect(dialog.locator("output")).to_have_text("100%")
    assert stage.evaluate("s => s.scrollLeft === 0 && s.scrollTop === 0")
    page.keyboard.press("Escape")
    expect(dialog).to_be_hidden()


def check_code_copy(page, prefix):
    page.goto(prefix + "guide/")
    code = page.locator("pre > code").first
    code.evaluate("""node => {
        Object.defineProperty(navigator, "clipboard", {
            value: {writeText: async text => { window.copiedText = text }}
        })
        node.innerHTML = '<span class="ln"><b>1</b></span><em>Hello</em> &amp; 안녕<br>\\n'
    }""")
    page.locator(".code-copy").first.click()
    page.wait_for_function("window.copiedText === 'Hello & 안녕'")
    expect(code.locator(".ln")).to_have_text("1")


def check_tables(page, prefix):
    page.goto(prefix + "guide/statusline/")
    fields = page.locator("article table").first
    expect(fields).to_have_class("prose-table")
    assert fields.evaluate("t => t.scrollWidth <= t.clientWidth")

    page.goto(prefix + "reference/")
    check_cover(page, "saturn")

    page.goto(prefix + "reference/capabilities/")
    table = page.locator("article table").first
    expect(table).to_have_attribute("tabindex", "0")
    expect(page.locator(".table-scroll-hint").first).to_be_visible()
    label = table.locator("tbody tr:first-child td:first-child")
    x = label.bounding_box()["x"]
    table.evaluate("t => t.scrollLeft = t.scrollWidth")
    assert table.evaluate("t => t.scrollLeft > 0")
    assert abs(label.bounding_box()["x"] - x) < 1
    page.set_viewport_size({"width": 1440, "height": 900})
    expect(page.locator(".table-scroll-hint")).to_have_count(0)


if __name__ == "__main__":
    with sync_playwright() as playwright:
        browser = playwright.chromium.launch(executable_path=os.getenv("CHROMIUM"))
        base = sys.argv[1] if len(sys.argv) > 1 else "http://localhost:3000/"
        page = browser.new_page(base_url=base, reduced_motion="reduce")
        check_static_home(page)
        for prefix in ("/", "/ko/"):
            for width in (1440, 390):
                page.set_viewport_size({"width": width, "height": 844})
                check_header(page, prefix)
                check_reading(page, prefix)
                check_search_and_contents(page, prefix)
                check_viewer(page, prefix)
            check_code_copy(page, prefix)
            check_tables(page, prefix)
        browser.close()

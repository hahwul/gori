"""Exercise the documentation in Chromium against a running hwaro serve."""

import os
import sys
from urllib.parse import urljoin

from playwright.sync_api import expect, sync_playwright


def check_reading(page, prefix):
    page.goto(prefix + "guide/")
    paths = page.locator("#topics a")
    expect(paths).to_have_count(2)
    expect(paths.first).to_have_attribute("href", urljoin(page.url, "../getting-started/quick-start/"))
    expect(paths.last).to_have_attribute("href", urljoin(page.url, "../playbooks/"))
    expect(paths.last).to_be_in_viewport()
    expect(page.locator('#tocRail a[href^="#group-"]')).to_have_count(4)

    page.goto(prefix + "guide/hotkeys/")
    expect(page.locator("article")).not_to_contain_text("**")
    expect(page.locator("article strong code", has_text="settings:hotkeys").first).to_be_visible()
    links = page.locator("#tocRail a")
    expect(links.first).to_have_attribute("aria-current", "location")
    # Skip several headings in a single frame, without a TOC click.
    middle = links.nth(links.count() // 2)
    middle.evaluate("link => document.getElementById(link.dataset.target).scrollIntoView()")
    expect(middle).to_have_attribute("aria-current", "location")
    page.keyboard.press("End")
    expect(links.last).to_have_attribute("aria-current", "location")
    if page.viewport_size["width"] >= 1200:
        expect(links.last).to_be_in_viewport()
    else:
        expect(page.locator(".toc-current")).to_have_text(links.last.text_content())
    page.keyboard.press("Home")
    expect(links.first).to_have_attribute("aria-current", "location")


def check_tables(page, prefix):
    page.goto(prefix + "guide/statusline/")
    fields = page.locator("article table").first
    expect(fields).to_have_class("prose-table")
    assert fields.evaluate("t => t.scrollWidth <= t.clientWidth")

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
        for prefix in ("/", "/ko/"):
            for width in (1440, 390):
                page.set_viewport_size({"width": width, "height": 844})
                check_reading(page, prefix)
            check_tables(page, prefix)
        browser.close()

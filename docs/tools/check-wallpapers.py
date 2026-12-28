"""Check the wallpaper guides against hwaro serve, or rebuild their ZIP with --pack."""

import os
import re
import sys
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo


docs = Path(__file__).resolve().parents[1]
samples = docs / "static/samples/wallpapers"


def read_drawing(path):
    # Keep the ZIP installable on every platform, including Windows.
    if not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", path.stem) or re.fullmatch(
        r"con|prn|aux|nul|com[0-9]|lpt[0-9]", path.stem
    ):
        raise ValueError(f"Invalid wallpaper name: {path.name}")
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 65536:
        raise ValueError(f"Expected a regular drawing up to 64 KiB: {path.name}")
    # read_text() would also translate a lone CR, which the picker rejects.
    text = path.read_bytes().decode("utf-8-sig").replace("\r\n", "\n")
    if not text.strip() or re.search(r"[^\n\x20-\x7e]", text):
        raise ValueError(f"Expected a nonempty drawing in printable ASCII: {path.name}")
    rows = text.splitlines()
    if len(rows) > 256 or any(len(row) > 512 for row in rows):
        raise ValueError(f"Drawing exceeds 512 columns or 256 lines: {path.name}")
    return text


drawings = {}
for path in sorted(samples.glob("*.txt")):
    drawings[path.stem] = read_drawing(path)
    for guide in ("wallpapers.md", "wallpapers.ko.md"):
        if f'href="/samples/wallpapers/{path.name}"' not in (docs / "content/guide" / guide).read_text():
            raise ValueError(f"Add {path.name} to the gallery in {guide} before packaging")


def pack():
    # Stable entry dates, order, permissions and line endings across checkouts.
    target = samples / "wallpapers.zip"
    if target.is_symlink() or not drawings:
        raise ValueError("Expected a local ZIP and at least one drawing")
    with ZipFile(target, "w") as archive:
        for name, text in drawings.items():
            entry = ZipInfo(name + ".txt")
            entry.create_system = 3
            entry.external_attr = 0o100644 << 16
            archive.writestr(entry, text.encode(), compress_type=ZIP_DEFLATED)


def check_samples(page, prefix):
    page.goto(prefix + "guide/wallpapers/")
    expect(page.locator("#wp-name")).to_have_value("terminal-cat")
    assert page.locator("article a[download]").count() == len(drawings)
    assert set(page.locator("#wp-sample option").evaluate_all("els => els.map(el => el.value)")) == set(drawings) | {""}
    expect(page.locator("#contribute")).to_have_count(1)
    for index, name in enumerate(("terminal-cat", "coffee", "rocket")):
        assert page.locator("article pre code").nth(index).text_content().rstrip("\n") == drawings[name].rstrip("\n")
    for name, text in drawings.items():
        page.select_option("#wp-sample", name)
        expect(page.locator("#wp-name")).to_have_value(name)
        expect(page.locator("#wp-art")).to_have_value(text)
        # SVG normally collapses spaces, which would shear the drawing.
        ink = page.locator("#wp-preview text").evaluate_all(
            "nodes => nodes.map(n => [n.textContent, n.getNumberOfChars()])"
        )
        for i, row in enumerate(text.splitlines()):
            if not row:
                ink.insert(i, ["", 0])
            assert ink[i] == [row, len(row)], (name, i, ink[i])
        with page.expect_download() as download:
            page.click("#wp-download")
        assert download.value.suggested_filename == name + ".txt"
        assert download.value.path().read_bytes() == text.encode()

    page.select_option("#wp-sample", "moon-ridge")
    expect(page.locator("#wp-name")).to_have_value("moon-ridge")
    fit = page.locator("#wp-fit")
    expect(fit).to_contain_text(fit.get_attribute("data-below"))
    page.select_option("#wp-size", "80")
    expect(fit).to_contain_text(fit.get_attribute("data-stars"))
    page.click("#wp-share")
    assert page.evaluate("navigator.clipboard.readText()").endswith("#sample=moon-ridge")


def check_open(page):
    art = page.locator("#wp-art")
    filename = page.locator("#wp-name")
    status = page.locator("#wp-status")

    def select_file(name, body):
        with page.expect_file_chooser() as chooser:
            page.click("#wp-open")
        chooser.value.set_files({"name": name, "mimeType": "text/plain", "buffer": body})

    raw = b"\xef\xbb\xbf    M  M\r\n  ( o  o )\r\n"
    select_file("my-cat.txt", raw)
    expect(filename).to_have_value("my-cat")
    expect(page.locator("#wp-fit")).to_contain_text("8 × 2")
    art.fill("   /\\\n  /  \\\n")
    page.select_option("#wp-size", "120")
    page.select_option("#wp-sample", "rocket")
    expect(filename).to_have_value("rocket")
    page.select_option("#wp-sample", "")
    expect(filename).to_have_value("my-cat")
    expect(page.locator("#wp-size")).to_have_value("120")
    expect(art).to_have_value("   /\\\n  /  \\\n")
    for name, body, error in [
        ("bad.txt", b"x\ry", "ascii"), ("bad.txt", b"x\t", "ascii"), ("bad.txt", b"\xff", "file"),
        ("bad.txt", b"\xef\xbb\xbf" + raw, "ascii"), ("bad.txt", b"x" * 65537, "large"),
        ("con.txt", b"A", "invalid"), ("bad.png", b"A", "file"),
    ]:
        select_file(name, body)
        expect(status).to_have_text(status.get_attribute("data-" + error))
        expect(art).to_have_value("   /\\\n  /  \\\n")
        expect(filename).to_have_value("my-cat")
    with page.expect_download() as download:
        page.click("#wp-download")
    assert download.value.suggested_filename == "my-cat.txt"
    assert download.value.path().read_text() == art.input_value()


def check_edits(page, prefix):
    text = '  |  <tag>  |\n  |   A&B   |\n  +---------+\n'
    art = page.locator("#wp-art")
    art.fill(text)
    page.fill("#wp-name", "test-cat_2")
    page.click("#wp-share")
    expect(page.locator("#wp-status")).to_have_text(page.locator("#wp-status").get_attribute("data-shared"))
    url = page.evaluate("navigator.clipboard.readText()")
    assert "#wallpaper=test-cat_2&" in url
    page.goto("about:blank")
    page.goto(url)
    expect(art).to_have_value(text)
    expect(page.locator("#wp-name")).to_have_value("test-cat_2")
    expect(page.locator("#wp-preview tag")).to_have_count(0)
    expect(page.locator("#wp-preview text").first).to_have_text("|  <tag>  |")
    # Back from the table of contents must not reload a shared drawing over an edit.
    expect(page).to_have_url(url)
    art.fill("new drawing")
    expect(page).to_have_url(url.split("#")[0])
    page.evaluate('location.hash = "#install"')
    expect(page).to_have_url(url.split("#")[0] + "#install")
    page.go_back()
    expect(page).to_have_url(url.split("#")[0])
    expect(art).to_have_value("new drawing")
    for bad in ("NUL", "aux", "../cat", "cat.png", "-cat", "한글", "x" * 65):
        page.fill("#wp-name", bad)
        expect(page.locator("#wp-download")).to_be_disabled()
    page.fill("#wp-name", "ok")
    for bad in ("   ", "x\ty", "cat😺", "x\x1b[2J", "x" * 513, "x\n" * 257, ("x" * 256 + "\n") * 256):
        art.fill(bad)
        expect(page.locator("#wp-share")).to_be_disabled()
        expect(page.locator("#wp-download")).to_be_disabled()
    art.fill(("x" * 255 + "\n") * 256)
    expect(page.locator("#wp-download")).to_be_enabled()
    page.click("#wp-share")
    status = page.locator("#wp-status")
    expect(status).to_have_text(status.get_attribute("data-long"))
    for bad in ("sample=../cat", "wallpaper=cat&art=%1B", "wallpaper=cat&art=" + "x" * 2050):
        page.goto(prefix + "guide/wallpapers/#" + bad)
        expect(status).to_have_text(status.get_attribute("data-link"))


if __name__ == "__main__":
    if sys.argv[1:] == ["--pack"]:
        pack()
        sys.exit(0)

    from playwright.sync_api import expect, sync_playwright

    with ZipFile(samples / "wallpapers.zip") as archive:
        assert {f"{key}.txt": text.encode() for key, text in drawings.items()} == {
            name: archive.read(name) for name in archive.namelist()
        }
    with sync_playwright() as p:
        browser = p.chromium.launch(executable_path=os.getenv("CHROMIUM"))
        page = browser.new_page(
            base_url=sys.argv[1] if len(sys.argv) > 1 else "http://localhost:3000/",
            permissions=["clipboard-read", "clipboard-write"],
            reduced_motion="reduce",
        )
        for prefix in ("/", "/ko/"):
            check_samples(page, prefix)
            check_open(page)
            check_edits(page, prefix)
            for width in (320, 390, 768, 1024, 1440):
                page.set_viewport_size({"width": width, "height": 840})
                assert page.evaluate("document.documentElement.scrollWidth <= innerWidth"), width
        browser.close()

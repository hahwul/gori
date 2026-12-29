+++
title = "Project picker wallpapers"
description = "Preview and switch between built-in backgrounds and custom ASCII drawings. Share your drawings as text files or links."
weight = 105

[extra]
group = "Customize"
wallpaper_playground = true
+++

## Choose a built-in wallpaper {#built-in}

Press `Ctrl-,`, go to **Appearance → Display → Picker wallpaper** and press `Space`. Preview with `↑` and `↓`, press `Enter` to choose, then press `Enter` again on the settings row to save. These backgrounds ship with gori.

| Setting | Wallpaper |
|---|---|
| `stars` | [Twinkling stars](/images/picker-stars.png) (default) |
| `gold` | [Five Peaks in Gold](/images/picker-gold.png) |
| `orbit` | Orbital Rings |
| `hanriver` | Han River at Night |
| `neon` | Neon Horizon |
| `plum` | Plum Blossoms |
| `contours` | Jade Contours |
| `aurora` | Aurora Forest |

![Project picker with Orbit, Han River, Neon, Plum, Contours and Aurora backgrounds](/images/picker-scenes.png)

## Install an ASCII wallpaper {#install}

1. [Download the gallery as a ZIP](/samples/wallpapers/wallpapers.zip) or pick a single file below. Extract the ZIP first.
2. Create `~/.gori/wallpapers/` and copy the `.txt` files you want into it. On Windows use `%USERPROFILE%\.gori\wallpapers\`. If you set `GORI_HOME`, use its `wallpapers/` directory. `--config` and `GORI_CONFIG` only relocate the settings file.
3. Press `Ctrl-,` to open [Settings](/guide/settings/#appearance). Search for `picker wallpaper` or go to **Appearance → Display → Picker wallpaper**. This works before opening a project too.
4. Press `Space` to browse, then `↑` or `↓` to preview. Press `Enter` to choose or `Esc` to cancel. Back on the row, **press `Enter` again to save Display**. To save several sections together, review with `Ctrl-S` and press `Ctrl-S` again to save.

You can also cycle with `←` and `→` on the settings row. Files appear in name order after the built-in wallpapers. For long filenames, look at the end of the name and the position in the list. Reopen the list to pick up new or edited files. Resetting Display and saving restores the stars and leaves your drawings in place.

## Download examples {#examples}

These original gori drawings are available under [Apache-2.0](https://github.com/hahwul/gori/blob/main/LICENSE). The last column gives one screen size where each drawing fits. Try the cat, coffee or rocket on an 80×24 terminal.

| File | Drawing | Columns × rows | Example placement |
|---|---|---|---|
| <a href="/samples/wallpapers/terminal-cat.txt" download>terminal-cat.txt</a> | Cat with a laptop | 11×6 | Left at 80×24 |
| <a href="/samples/wallpapers/coffee.txt" download>coffee.txt</a> | Steaming mug | 12×8 | Left at 80×24 |
| <a href="/samples/wallpapers/rocket.txt" download>rocket.txt</a> | Rocket at liftoff | 12×8 | Left at 80×24 |
| <a href="/samples/wallpapers/sailboat.txt" download>sailboat.txt</a> | Sailboat and gulls | 27×12 | Left at 120×36 |
| <a href="/samples/wallpapers/moon-ridge.txt" download>moon-ridge.txt</a> | Moonlit mountain lake | 109×8 | Below the card at 160×48 |

The picker centres the drawing in the left margin first. Below the project details, a wide drawing can sit beside or just above Miss Ring. If neither area has enough room, you see stars until you enlarge the terminal. The preview can crop a thumbnail. The picker always displays the whole drawing.

### Cat with a laptop

```text
  /\_/\
 ( o.o )
  > ^ <
 /|-----|\
( | >_  | )
  '-----'
```

### Coffee

```text
  (  )  )
   )(  (
 .------.
 |      |__
 |  >_  |  )
 |      |-'
  \____/
'--------'
```

### Rocket

```text
.     /\
     /  \
    | () | *
    |    |
 + /|    |\
  /_|____|_\
     /\/\
      \/
```

## Create and share {#share}

Choose **Open .txt** to preview a file someone sent you. The editor reads it locally and keeps the current drawing if the file is invalid. You can also paste text or start with a sample.

You can move between sections of this guide without losing your edits. After trying another sample, choose **My drawing** to return to your last edit and terminal size. Choose **Download .txt** to keep a copy before reloading, leaving the page or editing another drawing.

- Use a monospaced editor and save as `my-cat.txt`. Use 1–64 lowercase English letters, digits, hyphens or underscores before `.txt`. Start with a letter or digit. Avoid Windows device names such as `con` and `nul`. Use regular files directly in the folder, without symlinks.
- Use printable ASCII, spaces and line breaks (LF or CRLF). Replace tabs with spaces and remove ANSI colours. One leading UTF-8 BOM is fine. Each file can contain up to 64 KiB, 512 columns per line and 256 lines. gori trims blank edges and shared indentation, keeps the internal spacing and uses your [theme colours](/guide/themes/).
- **Send just the `.txt` file** to share one drawing. For several drawings, bundle the files in a ZIP. Recipients can extract the files and copy their favourites. Rename a duplicate to `my-cat-2.txt` to keep both.
- **Copy link** in the editor on this page gives you a short link for a sample. An edited drawing and its filename travel in the part after `#`. Anyone who has the link can read it, so leave out private information. Send larger drawings as files. Opening a link previews the drawing locally. Recipients choose whether to download and install it.

Your [settings file](/reference/config/) and exported profile store only the selection in `display.picker_wallpaper`. Choosing `terminal-cat.txt` gives the following entry. If the drawing is missing on another machine, gori keeps the selection and displays stars. Install the same filename and reopen the list to restore it.

```json
{
  "display": {
    "picker_wallpaper": "custom:terminal-cat"
  }
}
```

## Contribute a drawing {#contribute}

1. Download your drawing, then reopen it with **Open .txt** and check which terminal size shows the whole picture.
2. Add the file to `docs/static/samples/wallpapers/` in a fork of [gori](https://github.com/hahwul/gori). Use a new filename so existing links keep pointing to the original drawing.
3. In both `docs/content/guide/wallpapers.md` and `wallpapers.ko.md`, copy a gallery row and update its download link, title, dimensions and example placement. Include credit and a source link alongside the title. The editor picks up the new entry from the table.
4. Run `python3 docs/tools/check-wallpapers.py --pack` from the repository root and include the updated ZIP in your pull request.

Keep credits outside the drawing. In your pull request, include the title, creator, source and permission to redistribute the work under the [project license](https://github.com/hahwul/gori/blob/main/.github/CONTRIBUTING.md#licensing). A screenshot or a preview link helps reviewers check spacing.

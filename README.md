# window-border

![window-border — each app gets its own outline color](assets/demo.png)

This app was forked from https://github.com/crazyathlete220-stack/window-border/

A tiny macOS menu-bar app that draws a **colored outline around every window**,
with **one stable color per app** — so when you have a dozen windows open you can
tell at a glance which is which.

It reads only each window's position and owning app, so it needs **no screen
recording permission**. The outlines are transparent and click-through, and each
one is layered just above its own window, so they don't get in your way.

## Build

```sh
make app
```

Requires the Xcode Command Line Tools (`clang`). macOS 13+.

## Install (use it every day)

```sh
make install
```

This builds the app and copies it to `/Applications`. Open it once, then click
the ⬜ menu-bar icon and choose **Open at Login** so it starts automatically with
every login — no Terminal needed after that.

## Run

```sh
open WindowBorder.app
```

> If you got a prebuilt copy instead of building it yourself, it's unsigned, so
> macOS Gatekeeper may refuse to open it on first launch. Either right-click the
> app and choose **Open**, or clear the quarantine flag:
> `xattr -dr com.apple.quarantine WindowBorder.app`. Building from source (above)
> avoids this entirely.

It lives in the menu bar (look for the ⬜ icon). Open windows get an outline; the
color is assigned per app and stays consistent. Move or resize a window and its
outline follows.

From the menu bar icon:

- **Borders On/Off** — toggle the outlines
- **Reload Colors** — re-read your color config
- **Use Any Shade** — on (default): apps not in your config get a color anywhere on the color wheel, picked from their name; off: one of 12 fixed colors
- **Separate Colors per Space** — on (default, with Use Any Shade): apps in the same space get colors picked to look as different as possible from each other; an app can have a different color in each space
- **Open at Login** — start automatically when you log in
- **Quit**

## Settings

Run `WindowBorder.app/Contents/MacOS/WindowBorder --help` for a summary
(or `open -n WindowBorder.app --args --help` to see it in a dialog).

| Setting | Default | Meaning |
|---|---|---|
| `thickness` | 0.5 | Border thickness, percent of the screen (side edges: width; top/bottom: height). 0 to 5 |
| `rate` | 5 | Window checks per second. Lower uses less CPU; borders lag up to 1/rate s. 0.2 to 60 |
| `minWidth`, `minHeight` | 80, 60 | Windows smaller than this (points) get no border |
| `skipApps` | none | App names never to outline, on top of the built-in list (Dock, Spotlight, …) |

For one run, pass them on the command line (quit the app first, or `open`
just brings up the running copy):

```sh
open WindowBorder.app --args -thickness 0.8 -rate 4 -skipApps '("ChatGPT", "Notes")'
```

To keep them, including when the app starts at login:

```sh
defaults write local.windowborder thickness -float 0.8
defaults write local.windowborder rate -float 4
defaults write local.windowborder skipApps -array ChatGPT Notes
```

Remove one with e.g. `defaults delete local.windowborder skipApps`. A value
that's out of range is ignored and the default is used. App names are the ones
macOS shows in the menu bar.

## Choosing your own colors (optional)

By default each app gets the next color from a built-in palette. To pin specific
apps to specific colors, create `~/.config/window-border/colors.json`:

```json
{
  "Safari": "#1E90FF",
  "Finder": "#FF3B30",
  "Terminal": "#34C759",
  "Code": "#AF52DE",
  "Google Chrome": "#FFCC00"
}
```

Keys are the app names as macOS reports them; values are hex colors. Then pick
**Reload Colors** from the menu. Apps not listed keep getting palette colors.

## How it works

- `CGWindowList` gives the on-screen windows, their bounds, and owning app.
- For each window we keep a transparent, click-through overlay window the same
  size, drawing a rounded-rect stroke in the app's color.
- Each overlay is ordered just above its target window, so the borders layer the
  same way your windows do.
- A light timer (5 checks per second by default, the `rate` setting) keeps the outlines following moves and resizes.

## Limitations

- The outline tracks via polling, so during a fast drag it can lag a frame.
- Multi-display setups use the primary display as the coordinate reference;
  edge cases on mixed-resolution layouts are possible.
- It draws around normal app windows only (not menus, panels, or the desktop).

## License

MIT

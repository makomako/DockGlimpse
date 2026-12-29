# DockGlimpse

**Keep your Dock hidden, but its notification badges visible at the
edge of the screen.**

[日本語](README.md)

![DockGlimpse pins on the bottom, left, and right Dock](assets/demo.en.svg)

When you auto-hide the macOS Dock, its notification badges disappear
with it. DockGlimpse is a small menu-bar app that leaves a red pin peeking
in from the screen edge for each app that has a badge. The pin tip
points at the app's position in the Dock, and the head shows the
count. When the Dock appears, the pins go away.

## Features

- **Bottom, left, and right Dock** — the count stays upright on every
  edge, and the pin head stretches toward the center of the screen as
  the text gets wider
- **Bounce on badge change** — only the pin whose badge changed hops
  to get your attention
- **Pop on new badge** — when a badge newly appears (0 → n), the pin
  pops with an expanding ripple
- **Hide when the pointer is near** — a pin fades out while the
  pointer is within 45 pt of its center, and comes back once the
  pointer is more than 65 pt away
- **Transitions** — pins appear and disappear with none / fade /
  slide (in and out of the screen edge) / fade + slide, driven by a
  spring so reversing mid-way keeps its velocity
- **Reduce Motion** — when the macOS accessibility setting is on,
  slides become fades and bounce/pop are suppressed
- **Count-free mode** — show just a ▼ instead of the count
- **Text badges** — non-numeric badges ("NEW", "!", …) are shown as-is
  in the pin head (truncated at nine characters)
- **Opacity** — 100 / 80 / 60 / 40 / 25%
- **Pin color** — eight presets that follow light/dark mode, the app icon's color (white/gray icons stay white/gray), or any
  color from the standard macOS color panel. Bright colors switch
  the count to black text
- **Multiple displays** — pins appear only on the display with the Dock
- **Click-through** — pins never block the window underneath
- **Launch at login** — toggleable from the menu bar
- **Japanese and English** — the menu follows your system language

## Requirements

- macOS 13 or later
- Xcode Command Line Tools (`swiftc`) to build
- Accessibility permission (to read Dock badges)

## Install

```sh
git clone https://github.com/makomako/DockGlimpse.git
cd DockGlimpse
./install.sh
```

This installs to `~/Applications/DockGlimpse.app` and launches it. Then
turn DockGlimpse on in **System Settings > Privacy & Security >
Accessibility**.

Building requires the Xcode Command Line Tools. If they are not
installed, running `./install.sh` shows a dialog prompting you to
install them; follow it, then run `./install.sh` again.

> **Note:** DockGlimpse is built with an ad-hoc signature, which changes
> on every build, so `install.sh` resets the old Accessibility
> permission each time it installs
> (`tccutil reset Accessibility local.dockglimpse`). Turn the permission
> back on after each update.

A prebuilt `DockGlimpse.X.Y.zip` is available on the
[Releases](https://github.com/makomako/DockGlimpse/releases) page.
Unzip it into `~/Applications` and enable Accessibility permission.
The release zip is signed with a self-signed certificate but not notarized, so Gatekeeper blocks the first launch. Try to open
it once, then click "Open Anyway" in System Settings > Privacy &
Security. If it stops working after updating from the zip, remove
DockGlimpse from the Accessibility list and add it again.

To remove it, run `./uninstall.sh`. It deletes the app, the login
item registration, the Accessibility permission, and the settings
(use `./uninstall.sh --keep-settings` to keep the settings).

## Usage

Settings live in the pin menu-bar icon and are saved automatically.

| Setting | Description | Default |
| --- | --- | --- |
| Show Count | Off shows just a ▼ | On |
| Bounce on Badge Change | Hop the pin whose badge changed | On |
| Pop on New Badge | Pop the pin when a badge newly appears | On |
| Hide When Pointer Is Near | Fade out a pin while the pointer is within 45 pt of its center; back at 65 pt | On |
| Transition | How pins appear/disappear (none / fade / slide / fade + slide) | Fade + Slide |
| Polling Interval | How often badges are read (0.1 / 0.2 / 0.5 / 1.0 s) | 0.5 s |
| Opacity | Pin opacity (100 / 80 / 60 / 40 / 25%) | 80% |
| Pin Color | Eight presets, app color, or the color panel | Red (Default) |
| Pin Border | Thin dark outline around pins | Off |
| Cat Ears | Cat ears on the pin head | Off |
| Remind | Bounce unchanged badges, more often the longer they sit (min. every 3 sec) (suppressed by Reduce Motion) | Off |
| Breathing | Pins slowly fade in and out (3-second cycle, suppressed by Reduce Motion) | Off |
| Launch at Login | Register as a login item | Off |

Shorter polling intervals react faster to badge changes but load the
Dock a little more. 0.5 s is usually plenty.

## How it works

1. Read each tile's `AXStatusLabel` (the badge text) and frame from
   the Dock process's Accessibility tree
2. While the Dock is hidden, the center-facing edge of a tile
   coincides with the screen edge. Draw a pin there in a
   click-through transparent overlay
3. When the Dock appears, the edges no longer coincide, so the pins
   disappear on their own

DockGlimpse reads only the app name, badge, position, and app location of Dock tiles. With "App Color" selected, it also reads the app icon to pick a color.
There is no network traffic. The tile list is cached, tile additions
and removals are picked up immediately via Dock change notifications
(AXObserver), and because badge changes themselves produce no
notification, badges are detected by polling — reading only badge
and position each time, so the load stays small. Breathing changes only the window alpha, in 0.1 s steps with no redraws, so it does not hold 60 fps; opacity cycles between 50% and 100% of the set opacity.

## Limitations

- Only apps whose Dock tile currently shows a badge
- Display in full-screen Spaces is not guaranteed
- `AXStatusLabel` is not a public API; a macOS update may break it
- The release zip is signed with a self-signed certificate but not
  notarized; building from source uses an ad-hoc signature. It cannot
  be distributed on the App Store

## Development

A single Swift file (`main.swift`), plus `Localizable.strings` for
Japanese and English.

```sh
./build.sh    # build DockGlimpse.app
./install.sh  # install to ~/Applications and launch
```

For checking badge reading, there is a debug mode:

```sh
./DockGlimpse.app/Contents/MacOS/DockGlimpse --debug
```

It prints the Accessibility permission state and the list of badged
tiles, then exits.

## Prior art

Reading Dock badges through the Accessibility tree is the same route
[BadgeBar](https://github.com/hk-vk/badgebar) takes. BadgeBar
collects badges into the menu bar; DockGlimpse aims to leave them at the
screen edge, in their Dock positions.

## License

[MIT](LICENSE)

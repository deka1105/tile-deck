# Tile Deck

**A retired Spotify Car Thing, turned into a wireless tile deck for your Mac.**

[![Tile Deck on a Car Thing: click to watch the 20-second video](docs/hero.jpg)](docs/tile-deck.mp4)

Spotify stopped supporting the Car Thing, but the hardware is still good: an 800×480 touchscreen,
a clicky knob and Bluetooth. Tile Deck turns it into a 3×3 macro pad. Tap a tile and your Mac opens
an app, presses a shortcut, types a snippet or pastes something you copied earlier. It needs no
data cable, just a USB charger.

![Demo: tapping tiles, switching profiles, pasting a clip, the screensaver](docs/demo.gif)

▶ **[Watch the full video with sound](docs/tile-deck.mp4)** (20 s, MP4)

> Screenshots and the video use demo data: sample tiles, sample clips and a sample GitHub calendar.
> The device around the screen is an illustration; everything on the screen is the real deck page.

> **Before you start:** Tile Deck is for macOS only, and the Car Thing must already be flashed with a
> firmware that has `adb` and Python 3. Setup uses `adb`, building the Mac app from source and granting
> macOS permissions. Allow about 30 minutes. See [Requirements](#requirements).

## Features

- **Tiles:** a 3×3 grid of actions. A tile can open an app or a link, press a key combo, type text, or mute or change the volume.
- **App-aware profiles:** the tiles follow the frontmost app. Switch to Terminal and you get your coding tiles; switch to a browser and you get tab controls.
- **Clipboard history (v0.5):** your last 9 text copies on the Car Thing. Tap one to paste it into the frontmost app, or press and hold to delete it.
- **Snippets:** every text tile from every profile, gathered on one panel.
- **GitHub calendar:** your contribution graph with today's count, streak and best day. The Mac fetches it with `gh`.
- **Media and screensaver:** drop images, GIFs or videos into a folder on the Mac. They sync to the Car Thing, and after 5 idle minutes it becomes a picture frame with a clock.
- **Stays connected:** a heartbeat brings the Bluetooth link back after the Mac sleeps.

## Screens

| | |
|---|---|
| ![Tiles, Desk profile](docs/screens/tiles-desk.png) **Tiles:** the Desk profile | ![Tiles, Coding profile](docs/screens/tiles-coding.png) **Auto mode:** Terminal in front, so the Coding profile shows |
| ![Clipboard panel](docs/screens/clips.png) **Clipboard:** newest copy outlined | ![Deleting a clip](docs/screens/clips-delete.png) **Press and hold** a clip, then tap to delete |
| ![Snippets panel](docs/screens/snippets.png) **Snippets** from all profiles | ![GitHub panel](docs/screens/github.png) **GitHub** contributions (sample data) |
| ![Media panel](docs/screens/media.png) **Media** synced from the Mac | ![Screensaver](docs/screens/screensaver.png) **Screensaver** with the Mac's time |

## Media

| File | What it is |
|---|---|
| [`docs/tile-deck.mp4`](docs/tile-deck.mp4) | 20-second launch video with sound, 1920×1080 |
| [`docs/demo.gif`](docs/demo.gif) | The same video as a silent GIF, for inline previews |
| [`docs/hero.jpg`](docs/hero.jpg) | Poster frame, also the video's thumbnail |
| [`docs/screens/`](docs/screens) | Every panel in the device frame (transparent PNGs) |
| [`docs/share-copy.txt`](docs/share-copy.txt) | A caption ready to post |

The screens are rendered from `device/deck.html` with demo data.

## How it works

```mermaid
flowchart LR
  subgraph Mac
    A[TileDeck.app<br/>mac/tiledeck.swift] --- P[(profiles.json)]
    A --- M[~/Pictures/TileDeck Media]
  end
  subgraph CT[Car Thing]
    B[bridge.py<br/>127.0.0.1:8891] --- D[deck.html<br/>in Chromium]
  end
  A <-- "RFCOMM 22: profiles, taps, clips, ping" --> B
  A -- "RFCOMM 23: media files" --> B
```

| Piece | Where it runs | What it does |
|---|---|---|
| `mac/tiledeck.swift` | Mac, `~/Applications/TileDeck.app` | Holds the Bluetooth link, sends the current profile and clipboard previews, runs tapped actions, syncs media, fetches GitHub data |
| `mac/Info.plist` | Mac, inside the app bundle | Bundle settings and the Bluetooth and Automation permission texts |
| `mac/com.deka1105.tiledeck.plist` | Mac, `~/Library/LaunchAgents/` | Starts Tile Deck at login and keeps it running |
| `profiles.json` | Mac, `~/Library/Application Support/TileDeck/` | Your profiles and tiles. Edits apply within 2 s |
| `device/bridge.py` | Car Thing, `/var/tiledeck/` | Serves the deck, relays taps to the Mac, receives media, sets brightness, keeps Bluetooth connectable, logs health |
| `device/deck.html` | Car Thing, `/var/tiledeck/` | The deck page (written for the Car Thing's Chromium 69) |
| `tiles.json` | Car Thing, `/var/tiledeck/` | Fallback tiles shown before the Mac sends a profile |
| `device/tiledeck.conf` | Car Thing, `/etc/supervisor.d/` | Starts the bridge at boot. The only file on the system partition |

The Car Thing only ever sends a tile id or a clip id. The Mac looks the action up in its own
`profiles.json`, so the Car Thing can't make the Mac run anything that isn't already in that file.

## Requirements

- A Car Thing flashed with a firmware that has `adb` and Python 3 (this project uses 8.9.2-thinglabs; see the [flashing guide](https://carthing.wiki/first-steps/flashing/)).
- The Car Thing and the Mac paired over Bluetooth. The bridge only accepts encrypted links from paired devices.
- macOS with the Xcode command line tools (`swiftc`).
- Optional: `ffmpeg` for video and HEIC media, and an authenticated [`gh`](https://cli.github.com) for the GitHub panel.

## Install

### Car Thing

With the Car Thing plugged into the Mac by USB (`adb devices` lists it):

```sh
adb shell mkdir -p /var/tiledeck
adb push device/bridge.py device/deck.html tiles.json /var/tiledeck/
adb shell 'mount -o remount,rw / && cat > /etc/supervisor.d/tiledeck.conf' < device/tiledeck.conf
adb shell 'sync && mount -o remount,ro / && supervisorctl update'
```

### Mac

```sh
swiftc -O mac/tiledeck.swift -o build/tiledeck
mkdir -p ~/Applications/TileDeck.app/Contents/MacOS
cp mac/Info.plist ~/Applications/TileDeck.app/Contents/
cp build/tiledeck ~/Applications/TileDeck.app/Contents/MacOS/
codesign --force -s - ~/Applications/TileDeck.app

mkdir -p ~/Library/Application\ Support/TileDeck
cp profiles.json ~/Library/Application\ Support/TileDeck/

# Start at login. Put your Car Thing's Bluetooth address in ADDR first.
ADDR=AA:BB:CC:DD:EE:FF
sed -e "s|__HOME__|$HOME|g" -e "s|__CAR_THING_ADDRESS__|$ADDR|" mac/com.deka1105.tiledeck.plist \
  > ~/Library/LaunchAgents/com.deka1105.tiledeck.plist
launchctl load ~/Library/LaunchAgents/com.deka1105.tiledeck.plist
```

To find the address, run `adb shell bluetoothctl show` (the `Controller` line) with the Car Thing on USB.
To run it by hand instead: `./build/tiledeck <car-thing-address> profiles.json`.

`profiles.json` here is a sample with three profiles (Desk, Coding, Browsing). Edit it to taste.

On first start macOS asks for Bluetooth access. The app waits silently until you click **Allow**.
Then add `TileDeck.app` under **System Settings → Privacy & Security → Accessibility**, which key,
text and paste tiles need.

> Every rebuild gives the app a new ad-hoc signature. macOS then asks for Bluetooth again and
> forgets the Accessibility permission. Remove TileDeck from the Accessibility list and add it back.

### Updating

- **Page or bridge only:** `adb push device/deck.html device/bridge.py /var/tiledeck/`, then
  `adb shell supervisorctl restart tiledeck`. The bridge reads `deck.html` on every request, so a page-only
  change needs no restart; the page reloads when the Car Thing leaves USB.
- **Mac app:** rebuild, copy, re-sign, then `launchctl kickstart -k gui/$(id -u)/com.deka1105.tiledeck`.
- **Protocol changes** (like the v0.5.0 heartbeat): deploy both sides together.

## Controls

| Control | Does |
|---|---|
| Tap a tile | Runs its action on the Mac; ✓ or ! and the round-trip time show in the status line |
| Tap the profile chip | Cycles Auto → each profile → Auto |
| Turn the knob | Cycles Tiles → GitHub → Snippets → Clipboard → Media. In the media viewer, steps through items |
| Press the knob | Starts or stops the screensaver |
| Back | Closes the viewer or screensaver, else returns to Tiles; on Tiles, opens the Clipboard |
| Top button 1 / 5 | Brightness down / up (kept across restarts) |
| Clipboard: tap | Pastes that clip into the frontmost Mac app |
| Clipboard: press and hold, then tap | Deletes that clip from the history |

## Profiles

`profiles.json` holds named profiles, each with up to 9 tiles and a list of `apps`. In Auto mode the
Mac picks the profile whose `apps` contains the frontmost app, else `default`. Tile ids must be
unique across profiles.

```json
{
  "default": "Desk",
  "profiles": [
    {
      "name": "Coding",
      "apps": ["Terminal", "Visual Studio Code", "Xcode"],
      "tiles": [
        { "id": "palette", "label": "Commands", "icon": "⌨️", "color": "#2563eb",
          "action": { "type": "keys", "combo": "cmd+shift+p" } },
        { "id": "gitstatus", "label": "git status", "icon": "🌿", "color": "#15803d",
          "action": { "type": "text", "text": "git status\n" } }
      ]
    }
  ]
}
```

| Action `type` | Field | Example |
|---|---|---|
| `app` | `target` | `"Safari"` |
| `url` | `target` (http/https only) | `"https://github.com"` |
| `keys` | `combo` | `"cmd+shift+4"`, `"ctrl+cmd+q"` |
| `text` | `text` (`\n` presses Return, max 2,000 characters) | `"git pull\n"` |
| `media` | `command` | `"mute"`, `"volup"`, `"voldown"` |

`keys`, `text` and clipboard paste need the Accessibility permission.

## Clipboard

The Mac watches the clipboard and keeps the last 9 text copies, newest first. Only a 240-character
preview goes to the Car Thing; the full text stays on the Mac until you paste it. Tapping a clip puts
it back on the clipboard and presses ⌘V in the frontmost app.

- **Private by default:** copies that password managers mark as concealed or transient are skipped, and so is anything over 20,000 characters.
- **Memory only:** the history lives in memory on both sides and clears when Tile Deck restarts.
- **Deleting** a clip removes it from the history but leaves the Mac's current clipboard as it is.

## Media and screensaver

Drop images, GIFs or videos into `~/Pictures/TileDeck Media`. Tile Deck converts them for the
800×480 screen (cache in `~/Library/Caches/TileDeck/media`) and syncs them over RFCOMM channel 23
into `/var/tiledeck/media`, up to 25 items and 200 MB. Bluetooth moves about 90 KB/s, so a 10 MB item
takes about two minutes, once. Removing a file on the Mac removes it from the Car Thing.

The Car Thing's Chromium can't play video, so videos (first 30 s) become a silent 15 fps flipbook
of JPEG frames. GIFs play natively. Open an item in the Media panel and tap **Set as screensaver** to
choose what plays. The screensaver starts after 5 idle minutes or a knob press, with a clock in the
Mac's time and time zone.

## Staying connected

The Mac pings the Car Thing every 15 s and the bridge answers. After 45 s with no answer the Mac
drops the link and reconnects; after 60 s without a ping the bridge drops its end. This catches
links that macOS keeps reporting as open after the Mac sleeps.

Moving the Car Thing between the Mac's USB and a charger restarts it. Expect "Waiting for Mac…"
for up to about two minutes while its Bluetooth comes back.

While the Car Thing is plugged into the Mac's USB, the bridge hands the screen back to
[DeskThing](https://github.com/ItsRiprod/DeskThing). On a charger it shows the deck.

## Troubleshooting

| Symptom | Fix |
|---|---|
| "Waiting for Mac…" for more than 2 minutes | Check `~/Library/Logs/TileDeck.log`. Restart with `launchctl kickstart -k gui/$(id -u)/com.deka1105.tiledeck` |
| App starts but logs nothing | It's waiting on the macOS Bluetooth prompt. Click **Allow** |
| Tap shows "Allow Tile Deck in … Accessibility" | Remove TileDeck from Accessibility and add it back (needed after every rebuild) |
| GitHub panel stays empty | Run `gh auth status`. The log line `github: …` gives the reason |
| Media never arrives | Large files are slow over Bluetooth. Look for `media:` lines in the Mac log |

Logs: `~/Library/Logs/TileDeck.log` on the Mac and `/var/tiledeck/bridge.log` on the Car Thing.

## Uninstall

On the Car Thing:

```sh
mount -o remount,rw / && rm /etc/supervisor.d/tiledeck.conf && sync && mount -o remount,ro /
supervisorctl update && rm -rf /var/tiledeck
```

On the Mac: `launchctl unload ~/Library/LaunchAgents/com.deka1105.tiledeck.plist`, then delete the
plist, `~/Applications/TileDeck.app` and `~/Library/Application Support/TileDeck`.

## Changelog

- **0.5.1:** Back on the Tiles panel opens the Clipboard.
- **0.5.0:** Clipboard panel (tap to paste, press and hold to delete), link heartbeat, clearer GitHub fetch errors.
- **0.4.x:** Media sync and screensaver, GitHub panel, snippets, brightness buttons, app-aware profiles.

## License

[MIT](LICENSE)

---

Not affiliated with Spotify or DeskThing. "Car Thing" names the hardware this runs on.

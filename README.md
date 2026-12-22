# DjayProHUD-essentials

Had enough of Djay Pro ignoring basic quality of life improvements so they can market things no one asked for? Well you are in luck, as this Repo is all about taking initiative and fixing the things they won't.

---

# DjayShiftHUD

A free deck + shift indicator HUD for djay Pro on macOS.

<!-- Optional: drop a screenshot of the pill here -->

## The problem

djay Pro never shows you two things on screen: which deck is currently selected, and whether your custom Shift (Modifier 1) is on or off. If your controller uses a toggle-shift setup, you can load a track to the wrong deck or fire the wrong function because the app gives you no visual state. This little HUD fixes that.

## What it does

A small floating pill sits at the top-center of the djay window:

**DECK 1** (bright blue) / **DECK 2** (red), plus **SHIFT OFF** / **SHIFT ON** (amber when on, with an amber outline around the whole pill).

It also puts the same state in your menu bar, auto-hides when djay is not the front app, and snaps back to the top of the djay window if you drag it away. It is a single Swift file. No installer, no account, no network access — it only listens to MIDI.

## What you need

- A Mac running djay Pro (built and tested with djay Pro 6.0.2)
- An Akai MPK mini IV, using the toggle-shift mapping described below (the HUD listens for that controller's CC numbers; other controllers would need the numbers changed in the source)
- `DjayShiftHUD.swift` from this repo
- Apple's Command Line Tools, so you can compile it (one-time, see below)

## Step 1 — The djay mapping (the important part)

The HUD does not guess. It listens to your controller, so your djay mapping has to work like this:

1. Pick a button for Shift — on the MPK mini IV the natural choice is Bank +. In djay's MIDI configuration for the MPK, set that button (it sends CC 81 on channel 1) to toggle Modifier 1: value 127 = on, value 0 = off. Remove any older shift assignment you had on other controls (for example a note-based toggle), so only this one button drives the modifier.
2. Pick a button for deck toggle (CC 80 on channel 1 on the MPK). Give it two assignments:
   - When Modifier 1 is OFF: djay's toggle-selected-deck action.
   - When Modifier 1 is ON: something harmless or useful of your choice (the reference setup uses Cue Point Page Toggle), so the button never changes decks while you are shifted.
3. Leave MIDI Out for the modifier unchecked. djay does not reliably report modifier state back; the HUD hears the button press directly from the controller instead.

## Step 2 — Optional: IAC mapping for auto-reset on restart

This step is optional, and here is the honest finding behind it: djay does not broadcast live deck or shift changes on its MIDI output. This was verified by capturing the bus during a full session — nothing is sent when you switch decks. The one thing djay does send is an initial all-zero burst when it launches. The HUD uses that burst as a "djay just restarted" signal and resets itself to Deck 1 / Shift Off, matching djay's launch state.

To enable it: enable the IAC Driver in macOS Audio MIDI Setup (check "Device is online"), then in djay create a MIDI mapping for IAC Driver Bus 1 on channel 16 with these outputs: CC 100 = Modifier 1 state, CC 101–104 = Deck 1–4 selected. Without this mapping everything still works; the pill just will not auto-reset when you restart djay (use the Reset menu item instead).

## Step 3 — Compile and run

Open Terminal. If you have never used it, install Apple's Command Line Tools first (one-time):

```
xcode-select --install
```

Then quit any old copy of the HUD:

```
pkill -x DjayShiftHUD
```

Compile the file (adjust the path to wherever you saved it). Silence means success:

```
swiftc -O -framework Cocoa -framework CoreMIDI ~/DjayShiftHUD.swift -o ~/DjayShiftHUD
```

Launch it in the background:

```
nohup ~/DjayShiftHUD >/tmp/djay-shift-hud.log 2>&1 &
```

Bring djay to the front and the pill appears at the top of its window.

## Step 4 — Using it

- The pill only changes state from real button presses on your controller. Clicking or double-clicking the pill does nothing, on purpose — a display that can disagree with the app is worse than no display.
- Menu bar item (D1 · shift) menu: Snap to Top of djay Pro, Only Show Over djay Pro, Toggle Floating Pill, Flip Shift (Resync), Flip Deck (Resync), Reset (Deck 1 / Shift Off), Quit.
- The Flip (Resync) items exist for one reason: if the pill ever disagrees with djay, flip it back from the menu instead of guessing.

## Bonus — Play a synth while Shift is on

When Shift is ON, the HUD forwards your MPK keys, mod wheel and sustain pedal to a virtual MIDI port called **DjayShiftHUD Synth Out**. Point Serum, Logic, or any synth app at that port as its input and you can play it while djay keeps focus. When you turn Shift off, it sends an all-notes-off so nothing hangs.

## Known limitations (straight up)

- djay offers no live feed of the selected deck, so the HUD infers it by counting your deck-toggle presses. If you change decks with a keyboard key instead of the controller button, the pill cannot see it and will be wrong until your next controller toggle or a Flip Deck (Resync). This is a djay limitation, not a HUD bug — the HUD exists because of it.
- The pill starts at Deck 1 / Shift Off every launch. If you start it mid-session while Deck 2 is selected, resync once from the menu.
- The mapping above is specific to the MPK mini IV. The source is short and the CC numbers are easy to find in it if your controller differs.

## Uninstall

Quit from the menu, delete `~/DjayShiftHUD` and the `.swift` file. That is everything it ever created.

---

Free. If it saves you one wrong-deck load, it did its job.

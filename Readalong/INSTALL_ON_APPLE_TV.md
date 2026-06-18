# Putting Readalong on your Apple TV — the free way (no $99)

This is the path we actually used: install **straight from this Mac to your Apple TV via
Xcode**, using a free **Personal Team** (just your Apple ID — no Apple Developer Program).
Good for testing it yourself. For TestFlight / the public App Store, see
[`TESTFLIGHT.md`](TESTFLIGHT.md) — that one needs the paid $99/yr program.

> **About the screenshots:** the images referenced below live in `./screenshots/`. They
> weren't auto-saved from our chat, so the inline images may show as broken until you drop
> the screenshots you took into that folder with the matching filenames. Every step is also
> described in words, so the pictures are optional.

## The one catch to remember: 7 days

A free Personal Team signs the app for **7 days**. After that the app stops launching until
you plug back into Xcode and **Run** it again (Step 6). That re-install keeps your books and
your reading position (it's an upgrade, not a wipe) — you just have to redo it weekly. No
computer is needed *between* refreshes; the app runs on its own.

---

## Prerequisites
- **Xcode 26** on the Mac (already installed).
- Your **Apple TV** (4th-gen HD or any 4K) powered on and on the **same Wi-Fi** as the Mac.
- An **Apple ID** (the free one is fine).

---

## Step 1 — Open the *right* project ⚠️ (this one got us)

There are two "Readalong" things on disk and it's easy to open the wrong one:

- ❌ **Wrong:** the `models` folder / `pyproject.toml` (the Python side). If the top of Xcode
  says **"No Scheme"** and the file list shows `.venv`, `hf_models`, `tests` — you're in the
  wrong place.
- ✅ **Right:** **`Readalong/Readalong.xcodeproj`** — the tvOS app. The file list shows a blue
  **Readalong** icon at top with Swift folders (`Views`, `Model`, `Audio`, `ReadalongApp.swift`),
  and the toolbar shows a real scheme named **Readalong**.

Open it from Terminal to be sure:
```bash
open "/Users/grantdehoog/Desktop/models/Readalong/Readalong.xcodeproj"
```

![Wrong window — pyproject.toml / No Scheme](screenshots/1-wrong-window.png)

## Step 2 — Sign Xcode into your Apple ID
1. **Xcode → Settings** (`⌘,`) → **Accounts** tab → **`+`** → **Apple ID** → sign in.
2. You'll now have a free team shown as **"Your Name (Personal Team)."**

## Step 3 — Pair the Apple TV with Xcode (one time)
1. **On the Apple TV:** **Settings → Remotes and Devices → Remote App and Devices.** Leave it
   open — this makes the TV discoverable.
2. **In Xcode:** **Window → Devices and Simulators** (`⇧⌘2`). Your Apple TV appears in the
   sidebar → **Pair** → type the **6-digit code** shown on the TV.
3. Once it says Connected, the TV (ours is named **"Bedroom"**) is a usable run destination.

## Step 4 — Set the signing team
1. Click the blue **Readalong** project (top of the left list) → under **TARGETS** click
   **Readalong** → open the **Signing & Capabilities** tab.
2. Check **Automatically manage signing**.
3. **Team →** pick **"Your Name (Personal Team)."**

![Signing & Capabilities, Team = None](screenshots/3-team-none.png)

You'll likely see a yellow warning: **"Your team has no devices from which to generate a
provisioning profile."** That's **normal** at this point — a free team can only make a profile
tied to a real device, and the simulator doesn't count. Step 5 fixes it.

![The "no devices" warning](screenshots/4-no-devices-warning.png)

> While you're here, make sure **only** **"Audio, AirPlay, and Picture in Picture"** is checked
> under **Background Modes**. If the others (Background Fetch, Remote Notifications, etc.) got
> checked by accident, uncheck them — the app doesn't use them.

## Step 5 — Point the destination at your Apple TV
At the top of Xcode, click the **destination selector** (it defaults to a *simulator*) and
choose your real Apple TV — **Bedroom**.

![Destination set to Bedroom](screenshots/5-bedroom-selected.png)

## Step 6 — Run it
1. Make sure the **Apple TV is awake** (on the home screen).
2. Press the **▶ Run** button (top-left) or **`⌘R`**.
3. Approve any **"codesign wants to use key…"** macOS popups with **Always Allow** (may appear
   twice).
4. This first device run is what **registers your Apple TV and generates the profile** — so it
   also clears the Step 4 warning automatically.
5. Xcode builds, installs, and **launches Readalong on your TV.** 🎉 Its icon now lives on the
   Apple TV home screen.

---

## Refreshing it (every ~7 days)
When the app stops opening, just reconnect (same Wi-Fi), open the project, make sure **Bedroom**
is selected, and press **▶ Run** again. ~2 minutes, and your library + place are preserved.

## Notes / cleanup from our session
- **Bundle id** `com.readalong.tv` registered fine under the free team — no conflict.
- The Apple TV runs **tvOS 27** while Xcode uses the **26.5 SDK**; deploying worked anyway.
- A stray target/folder named **"Readlong"** (missing an "a") got created by an accidental
  click. It doesn't affect running, but you can delete it: select **Readlong** under TARGETS →
  the **`–`** (minus) button under the target list → also delete its folder from the navigator.

## When you're ready to go public
Testing on your own TV is this doc. To share with others or list it on the App Store, you'll
need the **$99/yr Apple Developer Program** and the TestFlight/App Store flow in
[`TESTFLIGHT.md`](TESTFLIGHT.md) — and remember to swap the still-copyrighted *East of Eden*
demo for public-domain content first.

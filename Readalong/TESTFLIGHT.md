# Getting Readalong onto your Apple TV (TestFlight) — first-timer guide

Goal: run Readalong on your **real Apple TV** as fast as possible, then (later) submit
to the App Store. You're already enrolled in the Apple Developer Program, so the fast
path is **internal TestFlight**, which needs **no App Review and no waiting**.

The app is already proven to build, archive, and validate for a real Apple TV — see the
checklist at the bottom. Everything below is account/signing setup that only you can do.

---

## The 30-second mental model

```
Xcode (your Mac)  ──Archive──▶  App Store Connect (Apple's website)  ──▶  TestFlight app (your Apple TV)
   builds the app                stores the build, manages testers          installs & runs it
```

- **App Store Connect** = appstoreconnect.apple.com — the dashboard where builds and
  testers live. Different site from developer.apple.com (where you enrolled).
- **TestFlight** = Apple's beta app. There's a TestFlight app *on tvOS* too — that's how
  the build lands on your TV.
- **Internal testing** (you, up to 100 people on your team) = instant, no review.
  **External testing** (the public) = needs a quick Beta App Review first. You want internal.

---

## One-time setup

### 1. Sign Xcode into your developer account
Xcode ▸ **Settings** (`⌘,`) ▸ **Accounts** ▸ **+** ▸ Apple ID ▸ sign in with the Apple ID
that's enrolled in the Developer Program.

### 2. Find your Team ID
Go to **developer.apple.com/account** ▸ scroll to **Membership details** ▸ copy the
**Team ID** (10 characters, like `AB12CD34EF`).

> Tell me this Team ID and I'll bake it into `scaffold.py` so signing is pre-configured
> and survives re-running the scaffold. Otherwise just pick your team in step 4.

---

## Configure signing (in Xcode)

### 3. Open the project
Open `Readalong.xcodeproj` in Xcode 26.

### 4. Turn on automatic signing
Click the **Readalong** project (top of the left sidebar) ▸ the **Readalong** target ▸
**Signing & Capabilities** tab.
- Check **Automatically manage signing**.
- Set **Team** to your team in the dropdown.

Xcode now registers the bundle id `com.readalong.tv` to your account and creates a
provisioning profile for you — no manual certificate wrangling.

> **If you see "com.readalong.tv is not available"** it means another developer already
> claimed it. Change **Bundle Identifier** to something unique like
> `com.grantdehoog.readalong`. Also update `BUNDLE_ID` near the top of `scaffold.py` to
> match, so re-scaffolding keeps your choice.

---

## Create the app record in App Store Connect

### 5. New app
Go to **appstoreconnect.apple.com** ▸ **Apps** ▸ **+** ▸ **New App**.
- **Platforms:** tvOS
- **Name:** `Readalong` (this is the *store* name and must be unique across the whole App
  Store — if it's taken, use e.g. `Readalong Reader`; the name on your TV stays "Readalong")
- **Primary Language:** English
- **Bundle ID:** pick `com.readalong.tv` from the dropdown (it appears here because Xcode
  registered it in step 4)
- **SKU:** any private string, e.g. `readalong-tv-001`
- **User Access:** Full Access

Click **Create**. (You do *not* need to fill in screenshots/description for internal
TestFlight — those are only for public release.)

---

## Archive & upload

### 6. Pick a device destination
In Xcode's top bar, set the run destination to **Any tvOS Device (arm64)**.
(Archive is greyed out if a *Simulator* is selected — this trips up everyone once.)

### 7. Archive
Menu ▸ **Product** ▸ **Archive**. Wait for the build; the **Organizer** window opens with
your new archive.

### 8. Upload to App Store Connect
In the Organizer, with your archive selected:
- **Distribute App** ▸ **TestFlight (Internal Only)** (or "TestFlight & App Store") ▸ **Next**
- Keep the defaults (automatically manage signing) ▸ **Upload**
- Wait for **Upload Successful**.

---

## Turn on internal testing

### 9. Wait for processing
App Store Connect ▸ your app ▸ **TestFlight** tab. The build shows **Processing** for
~5–15 min. (You won't be asked the encryption/export question — the project already
declares it's exempt.)

### 10. Add yourself as a tester
- Under **Internal Testing**, click the **+** to create a group (or use the default).
- Add yourself (any teammate with a role on the account is eligible).
- Select the processed build and enable it for the group.

---

## Install on your Apple TV

### 11. Get TestFlight on the TV
On the Apple TV: **App Store** ▸ search **TestFlight** ▸ install. Make sure the Apple TV
is signed into the **same Apple ID** you added as a tester.

### 12. Run it
Open **TestFlight** ▸ sign in ▸ **Readalong** appears ▸ **Install** ▸ **Open**. 🎉

---

## Re-uploading after changes (important)

Every upload needs a **unique, higher build number**. Before re-archiving, bump it:
- In Xcode: target ▸ **General** ▸ **Build** (e.g. `1` → `2`), **or**
- Edit `CURRENT_PROJECT_VERSION` in `scaffold.py` and re-run it.

`MARKETING_VERSION` (the user-facing `1.0`) only changes when you ship a new version to
users. Builds expire after **90 days**.

---

## Later: before a PUBLIC App Store release

Internal TestFlight skips all of this, but the public store needs:

1. **Swap the demo content.** *East of Eden* (Steinbeck, 1952) is still under copyright —
   fine for your private testing, **not** for public distribution. Replace it with
   public-domain or licensed narration (the Moby-Dick / Pride & Prejudice samples are
   public domain). The `readalong-audiobook` skill documents authoring replacements.
2. **Store assets:** tvOS screenshots (1920×1080 or 3840×2160), description, keywords,
   support URL, an age rating, and a privacy "nutrition label" (Readalong collects no
   data and the Wi-Fi upload server stays on your LAN — declare **no data collected**).
3. **Submit for App Review** (typically 1–3 days).

---

## Why I can promise the build itself is ready

Verified on this machine (Xcode 26.5, tvOS 26.5 SDK):
- ✅ Release build for a real device (`-sdk appletvos`) — **BUILD SUCCEEDED**
- ✅ Archive + validation — **ARCHIVE SUCCEEDED**
- ✅ App icon + Top Shelf image compiled into `Assets.car`
- ✅ Info.plist: bundle id `com.readalong.tv`, tvOS 26.0 minimum, device family = TV,
  background-audio mode, local-network usage string, **encryption-exempt** flag set
  (skips the export-compliance prompt on every upload)

The only thing the build is missing is **your signature**, which steps 1–4 add.

# Readalong — Privacy Policy

_Your data stays yours._

> **Template notice — not legal advice.** This Privacy Policy is a template provided
> for the open-source Readalong project. It is **NOT legal advice**. It describes how
> the App is designed to handle data, but if you operate, host, distribute, or ship
> Readalong (or a fork of it), you are responsible for having a qualified attorney
> review and adapt this policy for your jurisdiction and circumstances — and for
> confirming it remains accurate for your build — before you make it public.
>
> **Last updated: June 18, 2026.**

This document is the canonical source for the Readalong Privacy Policy. The same full
text is mirrored in the app (`Readalong/Readalong/Views/LegalView.swift`); keep the
two in sync when either changes.

---

## The short version

Readalong is local-first and privacy-first. We operate no servers that receive your
data, and the App collects no personal information about you. There are no analytics,
no third-party trackers, no advertising, and no SDKs that phone home. Your reading
progress, bookmarks, and settings live on your own device, and only ever leave it
through services you control (your own iCloud account, or AI tools you run yourself
with your own API key). We never sell or share your data, because we never receive
it.

## Information we collect

On our side: essentially nothing. The App has no account or sign-in, no server-side
profile, and no telemetry. The App stores the following **only on your device**: your
per-book listening position, your bookmarks, your app settings (such as appearance,
reading size, reading font, interface language, and skip intervals), the read-along
book packages you import (their text, audio, and cover art), and any custom cover
artwork you add. The App does not collect your name, email, contacts, precise
location, advertising identifiers, or browsing history, and it does not access the
camera or microphone.

## How your data is stored and where it goes

Your progress, bookmarks, and settings are saved in the App's local storage on your
device. Imported books are saved to the App's local storage as well. This information
stays on your device unless you use one of the optional features described below. The
App does not transmit your reading data to the author(s) or to any analytics or
advertising service.

## Optional iCloud sync and backup

If iCloud is enabled on your device, the App can (a) mirror your listening progress
and bookmarks through Apple's iCloud key-value storage so your place follows you
across your own devices, and (b) save a backup of your progress, bookmarks, and
settings to your own iCloud Drive so you can restore it on another device signed in to
the same Apple ID. This data travels through and is stored in Apple's iCloud under
**your** account, governed by Apple's terms and privacy policy — never through any
server operated by the project, and we never see it. If iCloud is turned off or
unavailable, these features simply do nothing and your data stays on the device. You
can also create and restore a backup entirely on-device without iCloud.

## Adding books over your local network

To make it easy to add a book, the App can run a temporary web server on your local
network so a computer or phone on the **same** Wi-Fi can send book files directly to
your device. Those files travel only between your devices on your own network; they
are not uploaded to the project or to any third party. The local server runs only
while you are using the import screen.

## AI generation happens under your own provider account

Generating a read-along package (turning text into synced narration) is done outside
the App by tools you run yourself, using an AI service you choose and configure with
your own account and API key — for example Alibaba Cloud Model Studio (DashScope).
When you do this, the book's text and any reference voice you provide are sent to and
processed by that provider under your account and key, governed by that provider's
privacy policy and data practices. The App does not perform that processing, does not
receive or retain a copy of what you send, and is not a party to it. Note that such a
provider may process your data on servers outside your country (for example, an
international endpoint hosted in Singapore); review the provider's policies for
details.

## Children's privacy (COPPA / FERPA-aware)

Readalong is designed to be safe for children, including children with dyslexia and
other reading differences, and is suitable for use at home and in schools. Consistent
with this goal, the App does **not** knowingly collect any personal information from
anyone, including children under 13; it does not track behavior, build profiles,
serve advertising, or include third-party analytics, advertising, or social SDKs.
Because the App stores data only on the device and we operate no servers, we do not
receive personal information from children or anyone else. Schools and parents: the
App does not require an account or any personal information to use; an authorized
adult should still review this policy and provide any consent required by their
institution or by applicable law (such as COPPA in the United States, FERPA for
education records, or similar laws elsewhere) before a child uses the App, and should
supervise the import of books. If you believe a child has provided personal
information through a copy of the App in a way that requires action, contact the
operator using the Contact section below.

## No analytics, trackers, advertising, or sale of data

The App contains no third-party analytics, advertising, attribution, or social-media
SDKs, and no embedded trackers. We do not build a profile of you or your reading. We
do not sell, rent, trade, or share your personal information with anyone, and we have
no servers that receive your reading data — there is nothing for us to sell or share.

## Data retention and how to delete your data

Your data is retained on your device until you delete it. You are in control:

- You can remove an imported book from within the App (**Settings › Storage**) to
  delete its files from the device.
- You can delete bookmarks from within the App (**Settings › Bookmarks**).
- You can delete the App itself, which removes the content and local data it stored on
  that device.
- If you used iCloud sync or an iCloud backup, you can additionally remove that copy
  from your iCloud storage (for example, by deleting the App's data in your device's
  iCloud settings or by removing the backup file from iCloud Drive).
- Data you sent to a third-party AI provider is subject to that provider's own
  retention and deletion policies, which you control through your account with them.

## Security

Because your data stays on your device (and, if you choose, in your own iCloud and
with providers you control), its security depends primarily on the security of your
device and those accounts. The App relies on the operating system's protections for
app data and on the security of Apple's iCloud for any data you sync there. No method
of electronic storage or transmission is completely secure; while the App is designed
to minimize the data at risk by keeping it local and collecting nothing centrally, we
cannot guarantee absolute security.

## International processing

The App itself does not transfer your data internationally, because it has no servers.
However, if you enable iCloud, Apple may store and process your data in data centers
in various countries under Apple's policies; and if you use a third-party AI provider,
that provider may process your text and voice data on servers outside your country
(for example, an international DashScope endpoint hosted in Singapore). Those transfers
are governed by the respective providers' policies and your agreements with them.

## Your rights

Depending on where you live, you may have rights regarding personal information, such
as the rights to access, correct, delete, or restrict its processing, or to object to
it. Because the App does not collect or hold your personal information on any server we
operate, the most direct way to exercise these rights over App data is to view and
delete it on your device as described above. For data held by Apple (iCloud) or by a
third-party AI provider, please exercise your rights directly through your account with
those companies. If you have questions, contact the operator using the Contact section
below.

## Changes to this policy

This Privacy Policy may be updated from time to time. When it changes, the "Last
updated" date above will be revised, and the current version will be the one included
with the App. Material changes that affect how data is handled should be communicated
by an operator in a reasonable manner.

## Contact

Questions or requests about privacy should be directed to the operator that
distributed your copy of the App, or to the project maintainers via the source
repository's issue tracker. An operator publishing the App should insert a monitored
contact address here: **[contact email]**.

---

_Readalong is open-source software, provided as a labor of love. These documents are
a template for the open-source project, not legal advice — if you operate or
distribute a copy of Readalong, have a qualified attorney review and adapt them before
you publish or ship. Questions, takedown requests, and abuse reports: see the Contact
section above, or open an issue on the project's source repository._

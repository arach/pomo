# Managed Real-Browser Playback

Implementation spec for controlling a user-owned Chrome window from Pomo
without copying cookies, embedding a Google login, or requiring companion
automation products.

This replaces the original daemon-oriented Lattices draft. The original design
review remains traceable through Scout at `ref:c-wu85gy`, but the shipping
boundary is now one installed product and one permission identity.

## Product Contract

From the user's perspective there is only Pomo:

- Install `Pomo.app` once.
- Grant Accessibility to Pomo once.
- Choose the Chrome profile that should own browser playback.
- Open one dedicated Chrome app-mode companion from a media URL.
- Use Pomo's normal playback and presentation controls.

Lattices and Action describe internal capability boundaries, not products the
user must install, launch, configure, or grant permissions to.

Chrome remains the owner of:

- the user's Google and YouTube session
- Premium status
- cookies and credentials
- playlists, queue, autoplay, and extensions
- the actual YouTube page and media playback

Pomo never imports the Chrome session for this mode.
It reads only Chrome's `Local State` profile index to present profile names and
passes the selected stable directory as `--profile-directory`; it does not read
cookies, history, passwords, or any per-profile browser database.

## Internal Architecture

```text
Pomo BrowserPlaybackController
  ├─ PomoWindowing       companion creation, identity, placement
  └─ PomoComputerUse     bounded semantic AX actions
        ↓
  one explicitly created Chrome app-mode window
```

The first implementation links both private Swift targets into Pomo:

- `PomoWindowing` carries the small window-management substrate derived from
  the Lattices model.
- `PomoComputerUse` carries the small semantic-driving substrate derived from
  the Action model.
- `BrowserPlaybackController` is the only PomoShared surface consumed by UI.

There is no WebSocket, localhost daemon, separate app bundle, shell command, or
runtime lookup of a Lattices/Action installation.

This source-level extraction is intentional. Neither upstream repository is
currently packaged as a root-level Swift dependency that Pomo can consume while
remaining independently buildable. The internal targets preserve the boundary
and can be replaced by versioned shared products later without changing Pomo's
user-facing controller.

## Permission Model

Both private modules execute in Pomo's process. macOS therefore attributes
Accessibility access to Pomo's bundle identity.

Accessibility is used only to:

- enumerate Chrome's accessible windows
- identify the new app-mode window created by Pomo
- correlate its AX window with an exact Core Graphics window id
- move or resize that verified window
- park, restore, or close that verified window
- inspect the verified window's accessible subtree
- press a matching visible playback control

The managed-browser path does not require:

- Screen Recording
- Input Monitoring
- browser cookie access
- Keychain access
- CDP or a remote-debugging port
- JavaScript from Apple Events
- a Chrome extension

Pomo Amp is bundled inside Pomo but must not request a second Accessibility
grant. Browser automation remains owned by the main Pomo process; future Pomo
Amp controls must route to that owner rather than instantiate another permission
surface.

## Safe Targeting

Before launching Chrome, Pomo snapshots every existing Chrome window id. It
then launches Chrome with `--profile-directory=<selection>`,
`--app=<presentation-url>`, and the companion's intended relative size and
position. It accepts only a new window id that appears after that request.
Existing Chrome windows are never a fallback and are never resized.

The created companion is represented by all of:

```swift
ManagedWindowTarget(
    windowID: CGWindowID,
    processIdentifier: pid_t,
    bundleIdentifier: "com.google.Chrome",
    applicationName: "Google Chrome",
    title: "…",
    frame: CGRect
)
```

Every mutating operation re-verifies the exact `windowID + pid + bundleID`.
The current CG frame is then correlated with Chrome's AX window before any AX
mutation or semantic traversal occurs.

If the window closes, the process changes, or AX-to-CG correlation becomes
ambiguous, Pomo disconnects. It does not fall back to another Chrome window.

## First Slice

The current preview lives in Pomo Settings → Audio & Video:

1. The user grants Accessibility to Pomo.
2. The user pastes a YouTube or other media URL.
3. The user chooses a named Chrome profile; Pomo remembers the stable profile
   directory for later HUD and URL-command launches. The picker remains visible
   while connected; choosing another profile closes only the verified companion
   and reopens the same page with the new profile.
4. `Open Chrome Module` asks the user's installed Chrome to create a dedicated
   toolbar-free app-mode window from that profile. YouTube opens
   as the ordinary first-party watch or playlist page, never as a top-level
   `/embed/` player that lacks the enclosing-page Referer YouTube requires.
5. Chrome receives the intended relative frame at creation. Pomo captures only
   the newly-created window id, verifies it, and makes at most one settling
   correction after sizing. This prevents the window from appearing at an
   unrelated display location first.
6. A minimal Pomo-owned trim covers only Chrome's native app-mode title strip.
   YouTube's header, player, title, channel, metadata, and controls remain the
   live, normal Chrome window.
7. `Play / Pause` searches only that window's AX subtree and presses the best
   visible Play or Pause control.
8. Moving or resizing the HUD schedules one redock after the drag settles,
   instead of making Chrome chase every intermediate frame or flip sides at a
   display edge.
9. Hiding/showing Pomo parks the companion almost entirely beyond the active
   displays, covers Chrome's unavoidable 40-point edge handle, and restores the
   same window; it never uses the macOS minimized-window state.
10. `Close Module` closes only the Pomo-created companion; ordinary Chrome
   windows remain untouched.

This slice intentionally does not replace the WebKit audio engine yet. It proves
dedicated creation, identity, permission, semantic control, and compound-window
presentation before playback routing is changed.

## Next Slices

1. Add verified next/previous controls to the Pomo transport surface.
2. Route Pomo Amp browser commands through the main Pomo permission owner.
3. Add observable title/playback state where AX exposes it reliably.
4. Move YouTube playback routing from WebKit to the real-browser controller.
5. Retire YouTube cookie import after the browser path reaches parity; keep a
   separate decision for SoundCloud and direct-media playback.

## Non-Goals

- No embedded Google OAuth.
- No cookie copying in managed-browser mode.
- No remote debugging of the user's default Chrome profile.
- No ad skipping or ad-bypass behavior.
- No global media keys or unscoped keyboard events.
- No adopting or resizing a pre-existing Chrome window.
- No guessing when the companion window cannot be verified.
- No requirement that users know about Lattices or Action.

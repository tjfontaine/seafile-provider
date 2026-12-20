# Status-first UI: denser windows with more icons

Date: 2026-12-19. Status: draft for the owner's review.

## Intent

The app's windows say a lot in sentences. The person using this day to day may not be technical. When they open the menu
they should be able to tell three things at a glance:

1. that everything is synced;
2. what is in flight right now, and how far along it is;
3. how to get to Settings and account management.

Anything else can sit one click away. The look should come from SF Symbols and compact rows, in the style
of the iCloud Drive, Dropbox and Google Drive menu-bar panels, without breaking Apple's guidelines. We
iterate in Xcode previews (added in d5bf39c) rather than against a server, and we extend those previews to
cover more of each window's states and interactions.

## Goals

- **Menu panel.** Status-first: an overall header, one compact row per account, an in-flight section, and
  an icon footer.
- **Needs a Look and Settings.** The same visual language follows: status and kind icons, compact rows,
  secondary actions in a menu.
- **Previews.** They can open a view in its interesting states (a confirmation showing, a later
  onboarding step, a selected account, a library list failing to load), so each state can be judged
  without clicking through.
- **Accessibility.** Each window stays usable with VoiceOver, Full Keyboard Access, Increase Contrast and
  larger system text.

## Non-goals

- A list of each file in flight, with its own progress. The extension only reports counts
  (`StatusSnapshot.pendingUploads`, `activeTransfers`). A per-file list needs SeafileCore and extension
  work: a separate change to SeafileCore.
- Changing what the app does. This is layout, icons and wording on screen, nothing else.
- The Finder action sheet, Import and Diagnostics. They are small and rarely seen; they come later, if at
  all.
- A native drop-down menu (`MenuBarExtra` `.menu` style). We chose the panel (below).

## Anti-goals (it would be a failure even if it worked)

- **Icons alone carrying state.** Every status icon sits next to words, and colour never stands on its own:
  each state has its own symbol shape.
- **A problem hidden behind a click.** Signed out, can't reach the server and items needing a look stay on
  the panel's first view.
- **Broken automation.** UI tests and the Mac tooling address controls by accessibility identifier (see
  `Apple/Shared/AccessibilityIDs.swift`, `AccessibilityIDTests`). Every existing identifier stays on the
  control that performs that action, wherever it moves.
- **Lost keyboard shortcuts.** ⌘, ⌘Q ⌘R ⌘I ⌘N must keep working from the panel.
- **Lost VoiceOver phrasing.** What VoiceOver says is decided in `AccountSpeech` and the earlier findings
  (158, 159, 166); it must not regress.

## Constraints

- **macOS 26 minimum.** Use only SF Symbols and SwiftUI APIs available on 26.
- **Linux stubs.** CI type-checks `Apple/App` against `Apple/Stubs/SwiftUI.swift`. Any new SwiftUI API
  used (for example `symbolEffect`, `contextMenu`, `ProgressView` styles, `ControlGroup`) needs a
  signature stub added there in the same change.
- **Names wrap, never truncate** (finding 136). A long account name wraps onto a second line.
- **Words people read.** Status sentences and setup notices come from SeafileCore (`StatusSnapshot.line`,
  `Setup.notices`, `MenuBarState.title`). Short forms for the denser rows are added on the app side, keyed
  by state or `OnboardingStep`. The full sentence stays available as the tooltip (`.help`) and the
  accessibility value or hint. Changing SeafileCore's wording is a separate decision, so propose it,
  don't patch it.
- **Plain words** (finding 106): no "direct", "connected", route jargon.

## Approaches considered

| | Approach | Trade-off | Outcome |
|---|---|---|---|
| A | **Status-first panel**: header, compact account rows, in-flight section, icon footer with a "⋯" menu | Most work; matches the panels people know; room for progress | **Chosen** |
| B | Native drop-down menu | Densest and most native, but can't show progress bars or rich rows: fails "in-flight work and progress" | Rejected |
| C | Light touch: same layout, text buttons → icons, shorter lines | Cheapest, but every row keeps equal weight, so "is it synced?" still means reading | Rejected |

## The design (decided)

### Menu panel

```
 ✓  Up to date                          ← header: overall state
    Last synced 3 minutes ago
 ─────────────────────────────────
 ✓  Home                         📁
    Up to date
 ◐  Studio Shared Files     ◌    📁
    Syncing 6 items
 ⚠︎  Old Server            Sign In…
    Signed out
 ─────────────────────────────────
 ↑  Camera Roll 2026 → Photos     ⊗    ← in flight: imports
    ▓▓▓▓▓░░░░░░░  128 of 412
 ─────────────────────────────────
 ⚠︎ 10 Need a Look   ↻      ⚙︎    ⋯     ← footer
```

- **Counts and verbs.** Short states keep SeafileCore's verb, "Syncing N items", counted as
  `max(activeTransfers, pendingUploads)` (finding 261). `activeTransfers` doesn't say which direction a
  transfer is going, so "Uploading" would be wrong. The header's "what's moving" line adds up each syncing
  account's count. *(Settled: no new verbs; a direction-aware count is a SeafileCore proposal for the House
  agent, out of scope.)*
- **Header.** The `MenuBarState` symbol, coloured by meaning (green when up to date, the accent colour
  when syncing, orange for needs a look or can't sync, secondary for offline), next to
  `MenuBarState.title`. Under it is one secondary line: last synced, or what's moving. While syncing,
  the symbol may animate if Reduce Motion is off.
- **Account row.** A state symbol, the name (headline, wraps), and a short state in secondary text.
  The folder icon button for Open in Finder is always there, at the trailing edge. While syncing, a small
  indeterminate progress indicator (no total is known) sits before it. While signed out, a "Sign In…"
  text button sits before it. *(Builder's call, settled: Open in Finder never leaves the row.)*

  Open Website moves to the row's context menu and the footer "⋯" menu. A setup notice shrinks to one
  line (an icon plus a short label) with its button. The full notice text is its tooltip and its
  accessibility hint. "Signed out" appears once, not twice.
- **In flight.** Running imports get a compact row: an icon, "name → library", a bar, a count, and a stop
  icon button. A stopped import keeps its reason, Try Again and Remove. A finished import collapses to one
  line with Show in Finder and a close button. Uploads waiting appear on the account rows.
- **Problem banner.** Stays visible: an icon, the message, its action, and a close button. It is made
  compact but never hidden.
- **Footer.**
  - Needs a Look, as icon plus count, shown only when there is something to look at.
  - Sync Now (`arrow.clockwise`).
  - Settings (gear).
  - A "⋯" menu with Import Folder…, Add Account…, Open Website (one item per account), and Quit Seafile.

  Every icon button gets the old text as its accessibility label and its `.help`, and keeps its old
  identifier.
- **Identifiers for moved actions** *(settled)*:
  - An old identifier goes on the visible control that now performs the action. For `importFolder`,
    `addAccount`, `quit` and `accountBrowser(id)`, that is the item in the footer "⋯" menu.
  - The "⋯" button gets a new identifier, `seafile.menu.more`.
  - The row context menu's Open Website item gets none, so identifiers stay unique.
  - The ⌘I/⌘N/⌘Q shortcuts are carried by hidden, zero-size buttons that have no identifier and are left
    out of the accessibility tree.
  - The only tooling that presses these is the Mac validation tooling, which can learn "open ⋯, then
    press". `AccessibilityIDTests` gets the new identifier.
  - Full Keyboard Access reaches every action through the "⋯" button, so nothing depends on a context
    menu.
- **First launch** (no accounts). Unchanged in spirit: a short line and the Set Up button.

### Needs a Look

- Each row has a kind symbol (kept both, delete refused, upload failed, encrypted, read-only, and so on),
  the file name in bold, then the library and folder in secondary text, then a short reason.
- The primary action is a button; the other actions go in a "⋯" menu on the row.
- Destructive actions keep their confirmation (finding 123).
- Rows are grouped by account as now.

### Settings

- **Account list.** Each row carries the account's state symbol.
- **Library list.** Icons show whose library it is and its limits: owned, shared, group, encrypted,
  read-only (lock). Each keeps its words in the accessibility label, and the toggle behaviour stays as it
  is.
- **General.** Unchanged.

### Previews of more states

- A view whose interesting state lives in private `@State` gets an extra initializer parameter that only
  seeds that state, defaulting to today's starting value. Cases:
  - `NeedsALookRow`: confirming an action;
  - `AccountsSettings`: which account is selected;
  - `AccountDetail`: the load state, including failed and loading;
  - `OnboardingView`: the server checked, the password step, an error, done.
- Previews are added for each such state and for the new menu states: syncing with progress, every
  header state, an import running with an account syncing, and a name long enough to wrap.
- Use the canvas Variants control for dark mode and increased contrast.

## Left to the builder

- **Exact SF Symbol choices**, checked against each other for distinct shapes. Prefer the
  `MenuBarState.badgeSymbol` family for consistency with the menu bar glyph.
- **Button styles for icon buttons.** The current baseline is `.bordered`, so Increase Contrast draws
  outlines. Icon buttons may go `.borderless` only if the Increased Contrast preview variant still shows
  them clearly as buttons. Otherwise keep them bordered.
- **How the shortcuts keep working** for actions moved into the "⋯" menu (for example, hidden buttons
  carrying the shortcut).
- **Spacing, fonts and widths.** Within the HIG's macOS sizes; minimum width stays about 320.
- **Order of work.** The menu first, then Needs a Look, then Settings, then the extra preview states. Each
  is a separate commit, checked by rendering its previews, building, running both test suites, and the
  stub build.

# Components

Each component exists once per stage with the same geometry and states: SwiftUI in Stage 1 (`macOS/Sources/AuroraAppleInstallerApp/`), AppKit in Stage 2 (`macOS/Recovery/Sources/`). Both read `AuroraDesign` tokens. A component that exists in only one stage says so below. Names below are Stage 1's; Stage 2 may name its own freely.

## Page frame (`InstallerPageLayout`)

Masthead, content column, footer. Column 640 wide, centred, 40 minimum margin. Content sizes to fit: short pages (messages, done, waiting) centre vertically as one block with their buttons under the text; long pages top-align and scroll inside the column. The footer never scrolls and never leaves a blank band above it. Stage 2 today centres a fixed 510 x 292 box under a 400 x 84 wordmark (`Recovery/Sources/InstallerView.swift:87-104`); it moves to this frame.

## Masthead (`InstallerMasthead`)

One row: Aurora mark (32) + "Aurora Installer" (`mastheadTitle`) + channel label when not Stable (secondary, same baseline) · flexible space · Developer badge (when on) · Mac name and chip (Stage 1) or install-config `volumeName` (Stage 2). Under it, the step indicator.
- Nothing overlays the title. The badge sits in the row.
- At narrow widths only the trailing Mac or volume name truncates (middle truncation, full text in its help tag). Brand, channel and badge never truncate. Layout test: Developer badge + "Release Candidate" + a 40-character volume name at 800 wide.
- The mark is `accessibilityHidden` (the title says "Aurora").
- The Mac's glyph left of its name is one spec in both stages (`AuroraDesign.MachineGlyph`): SF Symbol `laptopcomputer` (MacBook), `macmini`, `macstudio` or `desktopcomputer`, 17 pt light, centred in a 30 x 30 box, 12 from the name. Never a drawn outline.
- Distro names and maintenance mode names are not in the masthead; the page title carries them.
- Stage 2 replaces the centred 60-pt "Aurora Linux" wordmark (`AuroraWordmark.swift`).

## Step indicator (both stages)

Four named steps: Choose · Space · Install · Finish, or the developer task's own four (the flow spec, section 5). Done = filled dot + check, current = filled accent dot + `heading` label, ahead = outlined dot + secondary label. VoiceOver reads "Step 2 of 4, Space". Hidden on the Developer home and in maintenance modes (Reset, Update, Erase, Repair, Remove macOS). On error pages it keeps the current step marked.

## Developer badge (`DeveloperModeBadge`)

Capsule in the masthead: `hammer.fill` + "Developer Mode", `developerTint` fill, `developer` text, then a "Leave" button (borderless, `developer` text). Help tag: "Leave Developer Mode". Leave is disabled while a disk operation runs. Stage 2 shows the badge without Leave when install-config marks a developer stub.

## Buttons

| Role | Stage 1 | Stage 2 | States |
|---|---|---|---|
| Primary (one per page) | `.borderedProminent`, `.controlSize(.large)`, `.tint(accent)`, `.keyboardShortcut(.defaultAction)`, label `.foregroundStyle(onAccent)` | `NSButton` `.rounded`, `.large`, `keyEquivalent = "\r"`, `bezelColor = accent`, `attributedTitle` in `onAccent` | Rest = accent fill. Hover/press = system. Focus = system ring. Disabled = system look plus a visible one-line reason beside the footer. Busy = keeps title and place, spinner in the reserved slot to its left (`RecoveryBusyAction`). |
| Secondary | `.bordered`, `.large` | `.rounded`, `.large`, no key equivalent | Same states, no fill. |
| Destructive | `.bordered`, `role: .destructive` | `.rounded`, `contentTintColor = danger` | Only in menus, sheets or the row of the thing it acts on; never in the footer; never the default. Opens a confirmation sheet whose default is Cancel. |
| Text / link | `.link` style | borderless, `accentForeground` | "Details", "Legal and Trademarks", "Show Completed Steps". Never grey plain text. |

Both stages pin the button height to `button.height` and check it with a parity snapshot. In Developer mode `developer` / `onDeveloper` replace `accent` / `onAccent`.

Label rules: Title Case, verb first. Ellipsis only when the action asks for more input before it completes ("Install…" opens the password sheet, "Erase…" opens a confirmation). No ellipsis for opening a window, a sheet that only shows information, or a web page ("Details", "Report Issues", "Installer Log").

Continue must look enabled when it is enabled. Cause in Ryan's 11-30 photo: the chooser's Continue had no default-button role, so it drew as a plain grey bezel. Fix = the primary recipe above.

Keys: Return = the page's enabled default button only. Escape = Cancel in sheets; nothing on pages. In a destructive confirmation, Return and Escape both choose Cancel. A unit test per stage presses each key once on each page type and asserts exactly one action.

## Selectable tile and card (`SelectableCard`, one style for every choice)

Distro tile: 148 wide, `tile.minHeight` 96, padding 12. Monogram or logo (28) centred at the top, 8 below it the `tileTitle` in `heading`, centred, up to two lines, then the optional subtitle in `caption`. A row takes its tallest tile's height. Never truncated: a name that needs a third line is a contract failure caught by the layout test. Desktop card 202 wide with a 16:10 preview. Option cards on Space use the same style.

States: rest = `surface` + 1-pt `separator` border · hover 8% layer · pressed 10% layer + 0.98 scale · selected = 2-pt `accent` border + check badge (top-trailing, `accentForeground`) · focus ring on the rounded shape · disabled = 38% content, not focusable, with the reason as visible text under the group (and in its help tag).

Keyboard: arrows move within the group, Space selects; Return stays with the page's default button. The group is a labelled radio group for VoiceOver ("Distribution", "Desktop").

VoiceOver: the label is the visible `tileTitle` (Voice Control users say what they see); `installTitle` goes in the value or hint.

Focus ring recipe:
- SwiftUI: `.focusable()` + `.focusEffectDisabled()` on the tile, `@FocusState` for it, and an overlay `RoundedRectangle(cornerRadius: radius.card + 3).strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3)` outset 3 pt while focused.
- AppKit: `focusRingType = .exterior`, override `drawFocusRingMask()` to fill the tile's rounded path and `focusRingMaskBounds` to return `bounds`; call `noteFocusRingMaskChanged()` when the shape changes; `canBecomeKeyView` true unless disabled.

## Message page (`InstallerMessage`): every error, refusal and notice

Centred block, in this order: 40-pt symbol (`xmark.octagon.fill` danger for failed, `exclamationmark.triangle.fill` caution for unsupported or refused, `info.circle` secondary for notices) · `pageTitle` headline in `text` (never red) · remedy line in `text` (what to do) · cause line in `secondaryText` (what happened and the disk state) · buttons right under the text. A snapshot or layout test asserts the order (remedy above cause).

Disk state is one of three lines: "The disk wasn’t changed." / "Some changes were made to the disk." (then what to do about them) / "The installer couldn’t check the disk." Offer Try Again only when the engine says the operation can be safely repeated; otherwise "Choose What to Install" or "Back" is the secondary. A "Details" link opens the technical sheet. No log paths in the body: the Details sheet says where the log is.

Password errors are not message pages: they show beside the field in the credential sheet so the person can correct them.

## Progress panel (`InstallPanel` / Stage 2 installing)

`pageTitle` ("Installing Fedora Remix" / "Installing startup software"), one bar, one status line under it ("3.1 GB of 5.0 GB · About 4 minutes left"), then the sub-step list (done check, current spinner, ahead dot). The bar is indeterminate while the engine reports no fraction and switches to determinate when a total exists. Shimmer only on a determinate bar while it moves. The footer carries the one instruction that matters in `text` with an icon ("Keep this Mac plugged in."). Cancel only when cancelling is safe.

## Sheets (`ConfirmationSheet`, `CredentialSheet`, `RecoverySheet`, Details)

One sheet at a time. `sheetTitle` in `text` (never accent), one line of message, then fields with visible labels above them (no placeholder-only fields), then buttons (Cancel left of the action; Escape = Cancel). Destructive variant: action in red, Cancel is the default. Details sheet: monospaced text in a scroll view (max 320 high, no line limit), Copy (shows "Copied" for 1.5 s), the log location as the last line. No forced appearance on sheets.

## About panel and Legal window (both stages)

About: a small fixed panel (`NSPanel`, 360 wide; a SwiftUI `Window` scene in Stage 1): mark 96 · "Aurora Installer" (`sheetTitle`) · "Version 0.2.0" with "Build 2611301059" in `caption` secondary and selectable, both read from the bundle's Info.plist · one line: "Installs Linux on your Apple silicon Mac." · links: Website · GitHub · Legal and Trademarks. The mark hosts the canary egg. It is a custom panel because the standard About panel cannot host the egg and its credits box is where today's crammed legal text came from.

Links in Recovery: try `NSWorkspace.open`; if it returns false, show the URL as selectable text in place.

Legal and Trademarks: its own window (Help > Legal and Trademarks, and the About link), notices and licences bundled in the app as separate spaced paragraphs (`TrademarkNotice.text`), scrollable, `detail` size. Works offline in both stages.

## Developer home and forms (Stage 1 only)

Same frame and components with `developer` as the tint. Cards for the three developer tasks; the proxy-stub form uses grouped rows (label left 160, control right), a pop-up button for the macOS stub, a text field for the Startup Options name and a size field with a stepper. See the flow spec, section 5.

## Toast (Easter eggs only)

Capsule, `surface` with 1-pt `separator`, `caption` text, appears near its trigger for 2 s, `accessibilityHidden`, never steals focus, never stacks. Opaque under Reduce Transparency.

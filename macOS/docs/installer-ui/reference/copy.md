# Copy

Every user-visible string lives in one place per stage: `AuroraInstallerUXCore/PlainLanguage.swift` (Stage 1), `RecoveryCopy.swift` (Stage 2, moved out of `InstallerView.swift`) and the shared `AuroraDesign.Copy` (step names, brand names, button names both stages use). Tests pin them.

## The rules (HIG Writing + our humaniser pass)

1. Count ideas, not lines. An idea is one sentence or one standalone fact (a caption under a control, a checkbox's help text, a disabled reason). A page has a title, at most three ideas, then controls; more goes behind Details. Text may wrap.
2. Not counted and never cut: required legal text, the target's name, and the consequence of a destructive action at the point of decision.
3. Lead with what the person should do or what happens next; the reason comes second, in secondary text.
4. Say it once. No repeated explanation across title, body and button. No recap line at the end.
5. Plain words. No jargon in the normal flow (Stage 1, Stage 2, ESP, kmutil, bputil, LocalPolicy, iSC, APFS group, boot-args, flags). Developer mode may use them.
6. Exact names: the word list below; distro names as each project spells them.
7. Verbs on buttons. No "OK" unless the message is purely informational.
8. Sentence case for page titles, sheet and alert titles, labels, section labels and body.
9. Title Case for buttons and menu items, Apple's rule: capitalise every word except articles (a, an, the), coordinating conjunctions (and, but, or, nor, for, so, yet) and prepositions of four or fewer letters (to, in, on, of, for, with, from, at, by, into). Always capitalise the first and last word and both parts of a phrasal verb ("Set Up"). Examples: "Set Up a Proxy Stub", "Erase a Stub or Installation", "Install with Options".
10. Ellipsis (…) only on a button or menu item whose action asks for more input before it completes ("Install…", "Erase…", "Shut Down…" when a confirmation follows). None for opening a window, an information sheet or a web page ("Details", "Legal and Trademarks", "Report Issues", "Installer Log").
11. Typographic apostrophes and quotes in UI strings (’ “ ”); straight quotes only in code and logs.
12. No exclamation marks, no "Oops", no "Please", no "simply/just/easy", no emoji.
13. Numbers as numerals with units: "5 GB", "About 4 minutes left".
14. Errors: what to do, then what happened. Never blame the person. Say the disk state: unchanged, partly changed, or unknown.
15. Never point by position ("above", "below", "on the left"). Name the thing.
16. The installer caveat is ONE generic line: "Experimental on this Mac." plus a "Report Issues" link.

## Slop to cut (our words for the patterns in blader/humanizer)

- Staged contrast that adds no fact ("This isn't just an installer, it's…"). State the fact.
- Closers that repeat the line before ("That's it.", "You're all set." after "Aurora is installed.").
- Announcing the point instead of making it ("Here's the thing:", "Importantly,", "Note that").
- Threes for rhythm ("fast, safe and simple"). Keep a list only when it has that many real items.
- Inflated or salesy words: seamless, effortless, powerful, robust (figurative), crucial, key (adjective), enhance, leverage, delve, showcase, vibrant, journey, unlock (figurative), elevate, ensure, utilize.
- Stacked hedges ("may possibly", "might potentially"). One qualifier, only when it is true.
- Long verbs for "is/has" ("serves as", "features", "boasts").
- Chat leftovers ("Let me…", "Great choice!", "Hope this helps").
- Bold or Title Case used for emphasis in body text.
- The same word twice in one short sentence ("Restart to start using it").

Keep: legal notices word for word (Fedora's notice is required), safety warnings, and real scope limits.

## Word list

| Use | Meaning | Not |
|---|---|---|
| Aurora | What this installer installs and has installed ("Aurora is installed", "Space for Aurora", "Reset Aurora…") | Aurora Linux (Stage 2 today), Linux (for our own install) |
| Aurora Installer | The app, in both stages ("About Aurora Installer" in both) | Aurora Recovery, the installation service |
| Aurora Silicon | The organisation: About, Legal, copyright only | |
| Linux | Installs this app did not make ("Other Linux") | |
| Fedora Remix, Arch Linux ARM, NixOS, Debian Testing | Distro tiles, "Also available" chips and their VoiceOver labels, exactly (Ryan 11-30; Debian Testing 12-16). Full names ("Aurora Fedora Remix") on the plan, Legal, logs and as the tile's VoiceOver value | "Aurora Alarm", "Aurora, based on Debian…" on tiles |
| KDE Plasma, GNOME, Minimal | Desktop cards ("Minimal" / "Command line only") | "Minimal (shell)" |
| the installer’s helper | The privileged helper, everywhere | installer helper, installation service, removal service |
| startup software | Aura Stage 1 + Aura Stage 2 as the person sees them ("Update Startup Software…", "Installing startup software") | boot loader (user text), boot object, stage 1/2 |
| Recovery | Apple’s recoveryOS where installer Stage 2 runs ("Finish in Recovery") | 1TR, paired Recovery, the stub (normal flow) |
| Startup Options | Apple’s hold-the-power-button screen | boot picker, startup manager |
| recovery account | The stub’s own owner account; defined once on first use: "A separate account that controls Aurora’s startup settings." | owner account, admin user |
| macOS stub | Developer mode only | the normal flow never says stub |
| Developer Mode (menu, badge) / Developer mode (in sentences) | The mode | Expert mode, dev mode |
| Erase | Delete an installation or stub and its space (Stage 1: Installation > Erase…, the Developer card) | Remove, wipe, delete for good |
| Reset | A fresh system in place, same space | Reinstall |
| Remove macOS | Stage 2 only: delete macOS and give Aurora the whole disk | Erase macOS |
| Aura Stage 1 / Aura Stage 2 | Developer mode only, for the boot stages; never bare "Stage 2" in UI | Stage 1, Stage 2 |
| channel names | Stable, Nightly, Release Candidate, Edge | RC in user text |

## Menus (both stages)

- Stage 1: Aurora Installer (About Aurora Installer, Quit) · Installation (Developer Mode ⌘D, Channel ▸, Reset Aurora…, Update Startup Software…, Erase…) · Window (Installer Log) · Help (Report Issues, Legal and Trademarks).
- Stage 2: Aurora Installer (About Aurora Installer, Quit) · Edit · Utilities (Terminal, Create Recovery Account…, Remove macOS…) · Developer (developer stubs only: Aura Proxy at Startup, Aura Debug at Startup, checked items) · Window (Installer Log) · Help (Report Issues, Legal and Trademarks).

## Rewrites (from the HIG audit copy table, plus Stage 2)

| Old | New |
|---|---|
| Support for this Mac is experimental and may be untested. Please report bugs or successes on GitHub Issues. | Experimental on this Mac. Report Issues |
| macOS stub 27.2 is not one this Mac's policy knows. Choose one of: macOS 13.5 (22G74). | This Mac can’t use the macOS 27.2 stub. It can use macOS 13.5. |
| Choose Qualified Default in Installation → macOS Stub, or start the installer without --stub-version. | Choose Qualified Default in Developer setup, or start the installer without --stub-version. |
| Release channel (menu) | Channel |
| The installation service is busy. The disk wasn't changed. Try again when it finishes. If it stays busy… | The installer’s helper is busy with another task. The disk wasn’t changed. |
| Kept: Stage 1, the startup name and icon, and partition sizes. Replaced: the EFI boot files… | Erases all accounts and files in this installation. Its startup disk entry and size stay. |
| Your Aurora password unlocks the disk. You create it the first time Aurora starts. There's no recovery key… | You set the password the first time Aurora starts. / There’s no recovery key. Keep the password safe. |
| Don't restart normally yet. Unfinished setup can cause a boot loop. | Restart with the power-button steps on this page. A normal restart won’t finish setup. |
| Something went wrong | The installer stopped unexpectedly |
| Preparing the installation… | Getting ready to change the disk… |
| Minimal (shell) / Lightweight shell | Minimal / Command line only |
| Linux is already on this Mac | Aurora is already on this Mac |
| (Stage 2) Finish setting up Aurora Linux on your Mac. / The final step installs the startup software for your selected Aurora volume. | Finish setting up Aurora. / This installs Aurora’s startup software. |
| (Stage 2) Create a separate recovery account for your Linux volume. Next, authorize it… | A separate account that controls Aurora’s startup settings. / It’s not your Aurora login. |
| (Stage 2) Setting up Aurora Linux | Installing startup software |
| (Stage 2) Aurora Linux is ready to start. / Restart to start using Aurora Linux. | Aurora is ready. / Restart to use it. |
| (Stage 2) Skip, Restart Now | Skip and Restart |
| (Stage 2) Enable Debug / Enable Proxy (repair screen) | Developer > Aura Proxy at Startup (a checked menu item; developer stubs only) |
| (Stage 2) Setup could not finish | Setup stopped (then the remedy line) |
| (Stage 2) Use your existing macOS owner’s password to set up Aurora. Your macOS security settings are unaffected. | Enter the password for “<owner>”. / It approves startup settings for Aurora only. |
| (About) Report Issues… / Legal… / Details… | Report Issues / Legal and Trademarks / Details |

## Checks for a PR (pass/fail, in `PlainLanguageTests` and the Stage 2 copy test)

- No string contains a banned word or phrase from the slop list or rule 12 (word-list grep).
- No page has more than three counted ideas (each page's strings are tagged with their page and kind in the copy file).
- No single non-legal string is over 100 characters.
- Every word-list "Not" term is absent from user strings.
- Title Case and ellipsis rules hold for every button and menu title.
- Both stages read step names and shared buttons from `AuroraDesign.Copy`.

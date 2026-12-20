# OpenSkyDrive UI Redesign Handoff (Overlay.works Aesthetic)

## Goal
Redo the entire OpenSkyDrive macOS UI (`app/Sources/SkydriftClient/UI/` and `app/Sources/SkydriftApp/`) to match **Overlay** (`https://overlay.works`) — neutral monochrome surfaces, crisp 1 px zinc hairlines, floating rounded panel cards, 3×3 dot working orb, O-ring-with-eyes brand mark, segmented pill switches, clean composer bar, and high-contrast monochrome CTA buttons.

---

## Reference Design System Extracted from `overlay.works`
From `https://overlay.works` and `https://overlay.works/home` CSS (`6bc8171defbeda0e.css`, `c63010e99a890da4.css`, `8a29bd7983b8f6cb.css`):

| Token / Role | Light Mode | Dark Mode |
|---|---|---|
| Page / Workspace Rail (`Sky.panel`, `--a-page`) | `#F5F5F5` | `#0C0C0E` |
| Elevated Panel / Card (`Sky.raised`, `--a-panel`) | `#FFFFFF` | `#121214` |
| Primary Text (`Sky.ink`, `--a-text`) | `#0A0A0A` | `#F5F5F5` |
| Secondary Label (`Sky.ink2`) | `#52525B` (meets >= 5.9:1 WCAG contrast on `#F5F5F5` / `#FFFFFF`) | `#A1A1AA` |
| Muted / Faint Metadata (`Sky.faint`, `--a-faint`) | `#71717A` | `#71717A` |
| Primary Action Fill (`Sky.live`, `--sl-btn`) | `#171717` | `#F4F4F5` |
| Text on Primary Fill (`Sky.onFill`) | `#FFFFFF` | `#0A0A0A` |
| Semantic Active / Completed (`Sky.running`, `--a-ok`) | `#15803D` | `#4ADE80` |
| Semantic Warning (`Sky.warning`) | `#D97706` | `#FBBF24` |
| Semantic Danger (`Sky.delete`) | `#B91C1C` | `#F87171` |
| Segmented Track (`Sky.quiet`, `--a-seg`) | `#17171C` @ 5.5% | `#F4F4F5` @ 8.5% |
| Active Segment Pill (`Sky.segActive`, `--a-seg-on`) | `#FFFFFF` + subtle shadow | `#2A2A2F` + subtle shadow |
| Active Row / Hover (`Sky.selected`, `--a-active`) | `#17171C` @ 7.5% | `#F4F4F5` @ 10% |
| Composer Surface (`Sky.composer`, `--a-comp`) | `#F5F5F5` | `#18181B` |
| Hairline Border (`Sky.hairline`) | `1px` (`#17171C` @ 12% ≈ `#E4E4E7`; 45% w/ Increase Contrast) | `1px` (`#F8FAFC` @ 12% ≈ `#27272A`; 45% w/ Increase Contrast) |
| Callout / Reply Dark Card (`Sky.captionPanel` / `Sky.captionInk`) | `#111113` / `#F5F5F5` | `#111113` / `#F5F5F5` |
| Note Slip (`Sky.notePanel` / `Sky.noteInk`) | `#FAFAFA` / `#0A0A0A` | `#FAFAFA` / `#0A0A0A` |

Key Overlay visual patterns:
- **Brand Mark (`OverlayMark`)**: Circular mark with two vertical pill eyes (`steady`, `blink`, `look` animations).
- **Working Orb (`WorkingOrbView`)**: 3×3 grid of dots (`12×12pt`) pulsing in a diagonal wave (`.orb` / `.working-orb`).
- **Workspace Shell (`.lapp`)**: `48pt` left icon rail on `#F5F5F5`/`#0C0C0E` + floating `#FFFFFF`/`#121214` rounded panels (`12pt` radius, `1px` border, `6pt` gaps) + `48pt` breadcrumb top bar (`.a-head`).
- **Composer (`.a-comp`)**: `16pt` rounded box, prompt `"What do you want to get done?"`, bottom control row with Speak/Stop pill, mode chip, and `28×28` circular Send (`arrow.up`) button.

---

## Completed So Far
1. **[Sky.swift](app/Sources/SkydriftClient/UI/Sky.swift)**:
   - Replaced the sky-blue palette with Overlay's monochrome light/dark tokens (`#F5F5F5`/`#0C0C0E`, `#FFFFFF`/`#121214`, `#171717`/`#F4F4F5`, `#15803D`/`#4ADE80`).
   - Updated `SkyButton` (supports `pill: true` for Overlay capsule CTAs, bordered raised secondary buttons), `SkySegments` (Overlay `.a-seg` track + elevated white/slate active pill with shadow), `SkyField` (crisp input border + ink focus ring), `SkyCard` (`12pt` rounded elevated panel with `1px` border), and `Sky.editorial` serif font.
2. **[OverlayBrand.swift](app/Sources/SkydriftClient/UI/OverlayBrand.swift)** *(new)*:
   - Implemented `OverlayMark` (circle + pill eyes with `.steady` / `.blink` / `.look`), `WorkingOrbView` (3×3 animated dot grid), `OverlayStatusBadge` (6pt semantic dot + status text), and `.overlayPanel()` modifier.
3. **[RequestField.swift](app/Sources/SkydriftApp/RequestField.swift)**:
   - Redesigned `CommandBar` after Overlay's `.a-comp` composer card: top text input (`"What do you want to get done?"`), bottom action row with `WorkingOrbView`/mic `Speak`/`Stop` capsule, active mode chip (`Drive` or app name), and `28×28` circular Send button (`RoundButton`).
4. **[PopoverView.swift](app/Sources/SkydriftApp/PopoverView.swift)**:
   - Redesigned into an Overlay workspace popover (`468pt` wide): top breadcrumb header (`OverlayMark` + `"OpenSkyDrive > Ready/Working"` + right-side icon buttons), `CommandBar` composer card, notice banner with pill CTA, compact footer with expandable routing/model strip card.

---

## Remaining Work
1. **Workspace Windows (`SkydriftApp`)**:
   - **[SettingsView.swift](app/Sources/SkydriftApp/SettingsView.swift)**: Replace the plain `.pickerStyle(.segmented)` top bar with Overlay's **48pt Left Icon Rail + Main Elevated Panel (`.a-panel`) + 48pt Breadcrumb Header (`.a-head`)** shell (keeping `SettingsView.Pane` cases and `state.settingsPane` binding intact). Style sections/rows cleanly after `.a-row` / `.a-sec`.
   - **[HistoryView.swift](app/Sources/SkydriftApp/HistoryView.swift)**: Redesign into Overlay's split workspace layout (search field + `.a-thread` grouped task list with status icon + main `.a-panel` task detail with `.a-head` breadcrumb, user prompt bubble `.a-me-msg`, agent response `.a-msg` with `OverlayMark`, and step timeline rows).
   - **[LogsPane.swift](app/Sources/SkydriftApp/LogsPane.swift)** & **[Components.swift](app/Sources/SkydriftApp/Components.swift)**: Style `TaskTrace` cards and `ModelCallRow` after `.a-panel` / `.a-row` / `WorkingOrbView`, and update `QuotaGauge` / `KeyField` / `CommandRow` to match Overlay's monochrome & `.a-ok` styling.
2. **Onboarding & Permission Helper (`SkydriftApp`)**:
   - **[OnboardingView.swift](app/Sources/SkydriftApp/OnboardingView.swift)**: Style after Overlay's crisp editorial onboarding (centered `OverlayMark`, tight-tracked title + subtle serif/muted subtitle, slim 2px monochrome progress bar, `.a-panel` permission/model cards, pill `"Continue →"` / `"Get started →"` CTAs).
   - **[PermissionArt.swift](app/Sources/SkydriftApp/PermissionArt.swift)** & **[PermissionHelper.swift](app/Sources/SkydriftApp/PermissionHelper.swift)**: Update animations (`ClickArt`, `SeeArt`, `HearArt`) and floating permission card from sky blue to Overlay's monochrome `#0A0A0A` / `#71717A` / `#15803D` palette.
3. **Floating Pill, Annotations, & Icons (`SkydriftClient` + `SkydriftApp` + `app/scripts/`)**:
   - **[BuddyViews.swift](app/Sources/SkydriftClient/UI/BuddyViews.swift)**: Style `PillView` and `ConfirmView` cleanly in Overlay's monochrome surface (using `WorkingOrbView` or monochrome `DotMarkView`, `SkyButton(..., pill: true)` in `ConfirmView`). Keep `PillState` dimensions/API compatible with `PillTests.swift`.
   - **[Callouts.swift](app/Sources/SkydriftClient/UI/Callouts.swift)**, **[Marks.swift](app/Sources/SkydriftClient/UI/Marks.swift)**, **[index.html](app/Sources/SkydriftClient/Resources/Annotations/index.html)**: Align caption/reply/note card colors and borders (`#111113`, `1px solid rgba(255,255,255,0.14)`, crisp typography).
   - **[StatusIcon.swift](app/Sources/SkydriftApp/StatusIcon.swift)** & **[make_icon.swift](app/scripts/make_icon.swift)**: Update the menu bar template icon and `AppIcon.icns` to the Overlay-inspired O-ring-with-eyes mark (remember to re-run `swift app/scripts/make_icon.swift`).
4. **Tests & Verification**:
   - **[SkyTests.swift](app/Tests/SkydriftClientTests/SkyTests.swift)**: Update `tokensMatchTheDesignSystemInBothAppearances()` expected hex table to the new Overlay hex values (keep contrast checks `>= 5.9` and `>= 4.5` passing!).
   - Run full Swift test suite and Python test suite, capture all screenshots (`--shots`), and rebuild `/Applications/OpenSkyDrive.app`.

---

## Build / Test / Screenshot Notes
- **Important path quirk**: The parent directory contains `:` (`open source MCP : apps`), which causes SwiftPM's default Xcode build driver to fail reading `.d` dependency files (`unexpected character in prerequisites`).
- **Workaround**: Pass `--build-system native` to `swift build` / `swift test` (or build with `-c release` / `app/scripts/bundle.sh`), e.g.:
  ```sh
  cd "/Users/jakemoshel/Desktop/Other/repos/other/open source MCP : apps/skydrift-openskydive/app"
  swift build --build-system native -c debug --product SkydriftApp
  .build/debug/SkydriftApp --shot popover --theme light --png ~/Desktop/popover-light.png
  .build/debug/SkydriftApp --shot popover --theme dark  --png ~/Desktop/popover-dark.png
  .build/debug/SkydriftApp --shots /tmp/skydrift-ui-shots
  ```
- See `app/scripts/test.sh` for `SDKROOT` / `CLT_FW` flags if running under Command Line Tools.

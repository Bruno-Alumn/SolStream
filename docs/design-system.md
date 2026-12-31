# Solar — SolStream's design system

One system for both programs. The Mac client (`macos/SolStreamClient/Sources/DesignSystem/DesignSystem.swift`) and the Windows host (`windows/SolStreamAgent/host_theme.h`) carry these exact values; if one changes, both change in the same commit.

It replaces Nocturne (navy ground, muted blurple accent). Nocturne was coherent but dim: every surface sat within a few steps of navy, the only accent was a desaturated purple, and monospace carried most labels, so nothing on screen had a clear first thing to look at.

## Idea

The chrome is a deep, neutral graphite — still the darkest thing on screen, so a streamed app stays the brightest — and there is **one accent, the logo's electric blue**, used for the single most important thing on each screen: the primary button, the selected row, the live dot, the focus ring. Everything else is neutral. Where the accent is text on the dark theme, it takes the logo's cyan instead, because the fill blue is too dark to read there.

State gets real hues now, but only two and only small: a green dot for live and a coral one for failed. Severity is still carried by the words; the colour just makes it findable.

## Colour

Every token is a role, with a dark and a light value. Drawing code never knows which theme it is in.

| Token | Dark | Light | Use |
| --- | --- | --- | --- |
| `ground` | `#0E0F12` | `#F7F6F3` | window background |
| `surface` | `#17191E` | `#FFFFFF` | cards, fields, list background |
| `raised` | `#20232A` | `#EFEDE8` | hovered row, secondary button, chips |
| `pressed` | `#2A2D35` | `#E4E1DA` | a secondary button or segment held down (Mac) |
| `disc`, `discPressed` | `#3A3E48`, `#5A5F6B` | `#CFCBC2`, `#9A9EA6` | behind a row's × under the pointer, and held down (Mac) |
| `hairline` | `#2A2D35` | `#E4E1DA` | separators, resting borders |
| `edge` | `#3A3E48` | `#CFCBC2` | hovered borders, floating panels |
| `text` | `#F2F2F4` | `#17181B` | primary text |
| `textSecondary` | `#A9ADB8` | `#4A4E57` | supporting text |
| `textMuted` | `#7C818D` | `#6A6F79` | labels, captions, on `ground` and `surface` |
| `textFaint` | `#5A5F6B` | `#9A9EA6` | placeholders, disabled |
| `accent` | `#2A64F5` | `#1652F0` | primary button fill, live mark, focus ring, caret |
| `accentHover` | `#336BF7` | `#2E66F5` | primary button hover |
| `accentPressed` | `#1F52D6` | `#0B3FC6` | primary button pressed |
| `onAccent` | `#FFFFFF` | `#FFFFFF` | text on a filled accent |
| `accentInk` | `#6CC4FF` | `#0B45D6` | accent used as text or a 1px line on `ground`/`surface` |
| `accentTint` | `#132242` | `#E4ECFF` | selected row, text selection, primary-tag ground |
| `accentTintInk` | `#A8C8FF` | `#0A2E91` | text on `accentTint` |
| `live` | `#4ADE80` | `#16A34A` | live / connected dot |
| `danger` | `#FF6B6B` | `#D02020` | failed dot, destructive text |

Contrast: `text` on `ground` and `surface` is ≥ 14:1 in both themes; `textSecondary` ≥ 7:1; `textMuted` ≥ 4.5:1 on those two, and never on `raised` or `accentTint`, where it falls short (`textSecondary` and `accentTintInk` go there); `danger` ≥ 4.5:1 on all of them; `onAccent` on `accent` ≥ 4.5:1 (5.0 dark, 6.0 light); `accentInk` on `ground` ≥ 4.5:1 (10.0 dark, 6.9 light). `textFaint` is for placeholders and disabled labels only, never for anything that must be read.

With Increase Contrast on, the Mac draws `hairline` and `edge` at ≥ 3:1, `textMuted` at ≥ 7:1 and `textFaint` at ≥ 4.5:1 on `ground` and `surface`: each takes the value one or two steps up.

## Type

- **Mac:** SF Pro (system font) for all UI text. SF Mono only for addresses, tokens and live numbers.
- **Windows:** Segoe UI Variable (Display ≥ 20 DIP, Text below). Cascadia Mono only for addresses, tokens and live numbers.

| Role | Size | Weight |
| --- | --- | --- |
| `display` | 26 | semibold |
| `title` | 20 | semibold |
| `headline` | 15 | semibold |
| `body` | 13 | regular |
| `caption` | 11 | medium |
| `note` | 11 | regular |
| `mono` | 12 | regular |

`caption` is for a word or two: a chip, a state, a link. A sentence that explains what is above it is a `note`, never heavier than the label it belongs to.

Labels, headings and links are sentence case, and so are buttons on Windows. Buttons and menus on the Mac are title case, as in the rest of macOS. No all-caps, no letter-spacing tricks.

## Space and shape

Spacing scale: 4, 8, 12, 16, 20, 24, 32, 48. Window content inset: 24.

| Thing | Radius | Height |
| --- | --- | --- |
| button | 8 | 32 |
| field | 8 | 36 |
| list row | 8 | 48 (two-line) / 36 (one-line) |
| card | 12 | — |
| chip | 6 | 20 |
| app icon tile | 8 | 32 |
| status dot | full | 8 |

## Components

- **Primary button** — `accent` fill, `onAccent` text, no border; `accentHover` / `accentPressed`. One per screen.
- **Secondary button** — `raised` fill, `hairline` border, `text` ink; hover lifts the border to `edge`.
- **Field** — `surface` fill, 1px `hairline` border; focused, the border becomes a 2px `accent` ring. Caret `accent`, selection `accentTint` / `text`.
- **Row** — transparent at rest; hover `raised`; selected `accentTint` with `accentTintInk` subtitle and a 3px `accent` bar on the leading edge.
- **Card** — `surface` fill, 1px `hairline` border, radius 12, inset 16.
- **Chip** — `raised` fill, `textSecondary` caption text, radius 6.
- **Status dot** — 8px: `live` connected, `accent` (pulsing) working or waiting, `danger` failed, `textFaint` idle. Reduce Motion stops the pulse.
- **Hairline** — 1px `hairline`, never a box.

## The mark

Unchanged in shape (a hairline frame for the host display, a solid rectangle for the application crossing its right edge). Recoloured: tile `surface`, tile edge `hairline`, frame `edge` (brightened at small sizes), application rectangle `accent`.

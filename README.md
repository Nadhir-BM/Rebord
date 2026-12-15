# Rebord

Sticky notes on the edge of your Mac screen. Notes sit as small coloured tabs on the side of the screen, above every app: touch the side, click a name, and the note slides out.

Des notes sur le bord de l'écran de votre Mac : de petits onglets de couleur sur le côté, au-dessus de toutes les apps. Touchez le bord, cliquez sur un nom, la note glisse hors du bord.

- Tasks with real checkboxes, reminders that make a tab glow when they're due
- Voice to text on the Mac, any side of the screen, English and French
- iPhone sync through Apple Notes and Reminders; notes tagged `#rebord` in Apple Notes show up on the side (read-only)
- Notes encrypted on the Mac, no account, no tracking
- Updates from this repository's releases, checked (origin + SHA-256 + code signature) before install

## Build

```bash
./build.sh          # builds Rebord.app (macOS 14+, Apple silicon)
open Rebord.app
```

`tools/i18n_check.py` checks that every interface string has its French translation.

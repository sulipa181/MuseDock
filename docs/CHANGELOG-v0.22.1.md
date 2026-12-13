# MuseDock v0.22.1 — 2026-12-13

## Duplicate warning
- Fix v1 false positive observed with 7 vs 2 sidebar samples, two shared generic labels.
- Invalidate obsolete v1 fingerprint metadata without altering account identifiers or WebKit stores.
- v2 recognizes only visible, same-origin links matching a narrow conversation route pattern, hashes identifiers locally, and stores no conversation titles. Requires at least five distinct hashes per side, five shared, and 80% overlap relative to the larger sample. Both accounts must have confirmed in-session UI observations. Unknown route formats yield no warning. This remains a heuristic, not verified identity.
- Change warning copy to suspected duplicate throughout account cards and menus.

## Login indicator
- Green: signed-in page detected. Orange: unconfirmed, including last-known signed-in. Red: signed-out page detected.
- Ambiguous UI signals do not overwrite a previously known status. Retry up to four observations with 3/5/10/15-second delays; recheck on activation, account switching, navigation, and periodic timer when key window is visible. Two consecutive signed-out observations required before changing previously signed-in state.
- Cancel obsolete callbacks by account ID and generation token.

## Verification
- Compiled on MacBook Air and signature checked.
- 9 Swift duplicate-policy fixtures pass, including reported case, distinct accounts, sparse evidence, and sufficient overlap.
- 10 synthetic login DOM fixtures and 2 fingerprint extraction fixtures pass.
- Isolated store conflict and malformed JSON checks pass.
- Isolated WebView draft protection, release, recreation, separate ephemeral stores, and window restoration pass.
- Actual Muse DOM route format has not been verified: unsupported routes suppress duplicate warnings. Live authentication detection remains a UI heuristic.
- Original account IDs and persistent WebKit stores are retained. Back up old app before replacement. Long-run monitor started under 0.22.0 spans versions, so report them separately.

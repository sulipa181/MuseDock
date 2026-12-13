# MuseDock v0.22.0 — 2026-12-13

## Changes
- Default idle threshold 180 seconds, configurable 0/60/180/300/600 or keep loaded. Preserve visible draft indicators, loading state, and detected work; do not unload external authentication pages. Hidden current views can be released and restored when reopened. Detection is heuristic, not a guarantee; choose performance mode for browser-dependent tasks or uploads.
- Main-process RSS and loaded WebView count under View; does not include WebKit subprocess RSS.
- Login status uses visible UI heuristics; unknown does not overwrite last-known state. No private API call in the normal login probe. Manual normal login preferred; legacy import was not exercised. Removed credential-prefix diagnostic; no startup browser-profile scan.
- Validate UUID uniqueness and slot uniqueness; preserve malformed and empty account files; refuse external overwrite conflicts; restrict account/log permissions.
- Guard delayed paste against account, focused window, and clipboard changes; use stable account identity for asynchronous callbacks. WebKit termination recovers once per minute, does not automatically resubmit anything.
- Foreground-only global hotkeys with actual ANSI key mapping. Physical keyboard still needs manual validation.

## Verification
Built on MacBook Air (Apple Silicon, macOS 27.2.1); ad-hoc signature verified.
Isolated tests: 200 repeated writes and external conflict refusal, malformed JSON preservation, empty-file preservation, local synthetic WebView draft protection, separate ephemeral data stores, release/recreation, hide/reopen.
No production account, Chrome cookie, or live authenticated Muse task used in tests.
Actual login, upload and shortcut behavior, full WebKit memory footprint, and persistence of real sessions remain to be verified.

## Build without installing
Run MUSE_SKIP_INSTALL=1 ./build.sh. The source checkout builds a separate app.
Back up the old app bundle before replacement; do not delete the existing account directory or WebKit stores.
For rollback quit MuseDock normally and restore the backed-up app bundle to /Applications/MuseDock.app.
Account metadata format is unchanged.

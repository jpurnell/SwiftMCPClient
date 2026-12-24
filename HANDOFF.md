# HANDOFF — resume point for the next session

**Rewritten:** 2026-12-21, at the 1.0.0 release. The 2026-09-01 version described 0.11.0 and a token-refresh
task that shipped months ago; it is in git history.

## Current phase

**1.0.0 released** (`v1.0.0`). The public API of the `MCPClient` product is frozen on purpose: the list is in
`project/plans/proposals/OneZeroOnePager.md`, and `Scripts/audit-public-api.sh` checks that no type from a 0.x
package appears in a public signature. A removed or changed public symbol is a major release from here.

## Where to start

1. `project/master_plan.md` (Last Updated says what was reconciled), then `CHANGELOG.md` `[Unreleased]`.
2. Owner-only items still open after 1.0.0: ~~one live Apollo run~~ (done 2026-12-23, all four pass; see CHANGELOG Unreleased), the
   stack-map overlay diff (G7), and whether SwiftKeychain goes to 1.0.0 so the Keychain hook can return in a
   1.1.0 (additive). See the one-pager.
3. Known gaps, unchanged: `WebSocketTransport` and `StdioTransport` have no message size limit
   (see CHANGELOG, Known limitations); MCPExplorer's tools pane does not scale to a 69-tool server.

## Working here

- `export PATH=$HOME/.swiftly/bin:$PATH` before any build (Swift 6.4.3).
- Linux runs go to Starscream; the procedure is in section 19, item 20 of
  `development-guidelines-project/plans/proposals/ShippedBarAndReleaseTrain.md`.
- The pre-commit hook runs the quality gate (about three minutes); the pre-push hook builds and gates.

# Issue tracker: Linear

Issues and specs for this repo live in Linear: workspace `dksun`, team **Dksun** (key `DKS`), project **mac_desktop** (`P-DKS-3`, https://linear.app/dksun/project/mac-desktop-f42613eba6e1). Use the Linear MCP connector's tools (`save_issue`, `get_issue`, `list_issues`, `save_comment`, `list_comments`, …) for every operation. There is no CLI fallback; if the Linear tools are unavailable, stop and tell the user.

The `DKS` team is shared with other repos (`platform-api-service`, `tk-boss`). Always scope reads and writes to the `mac_desktop` project so other repos' issues don't leak in.

## Conventions

- **Create an issue**: `save_issue` with `team: "DKS"`, `project: "mac_desktop"`, `title`, and a Markdown `description` (literal newlines, no escaping). Omit `id` when creating. Check `list_issues` (project `mac_desktop`, keyword `query`) for a matching issue first to avoid duplicates.
- **Read an issue**: `get_issue` with the identifier (e.g. `DKS-42`). It does not include the discussion, so also call `list_comments` with the same id.
- **List issues**: `list_issues` with `project: "mac_desktop"` plus `state` / `label` / `assignee` filters. Results are paginated: when `hasNextPage` is true, pass the returned `cursor` to fetch the rest.
- **Make an issue a sub-issue of a parent**: `save_issue` with `parentId: "DKS-<parent>"` (on create or update).
- **Blocking**: Linear's native relations. Set `blockedBy: ["DKS-<n>", …]` (or `blocks`) on `save_issue`; both are append-only, and `removeBlockedBy` removes one. A ticket is unblocked when every blocker is in a `completed` or `canceled` state.
- **Count open blockers**: `get_issue` on the ticket, read its blocked-by relations, and count those whose status type is not `completed` / `canceled`. Zero means startable.
- **Comment on an issue**: `save_comment` with the issue id and a Markdown body.
- **Apply / remove labels**: `save_issue` with `id` and `addLabels: [...]` / `removeLabels: [...]`. Never use `labels` for this: it replaces the whole set.
- **Statuses** (team `DKS`): `Backlog` (backlog), `Todo` (unstarted), `In Progress` / `In Review` (started), `Done` (completed), `Canceled` (canceled), `Duplicate` (duplicate). Set with `save_issue` `state`.
- **Close**: post the explanation with `save_comment`, then `save_issue` with `state: "Done"` (actioned) or `state: "Canceled"` (not actioned, e.g. `wontfix`). For duplicates, set `duplicateOf: "DKS-<n>"`.

File issues only into team `DKS`, project `mac_desktop`. Never file into any other team or project unless the user asks.

## Pull requests as a triage surface

**PRs as a request surface: no.** _(Set to `yes` if this repo treats external PRs as feature requests; `/triage` reads this flag.)_

Code lives on GitHub (`dkeepersun/mac_desktop`); Linear holds only issues. If this is switched to `yes`, read PRs with the `gh` CLI and file a linked Linear issue for each request.

## When a skill says "publish to the issue tracker"

Create a Linear issue in team `DKS`, project `mac_desktop`.

## When a skill says "fetch the relevant ticket"

Read it as in **Read an issue** above (`get_issue` + `list_comments`).

## Wayfinding operations

Used by `/wayfinder`. The **map** is a single issue with **child** issues as tickets.

- **Map**: a single issue in project `mac_desktop` labelled `wayfinder:map`, holding the Notes / Decisions-so-far / Fog body. The `wayfinder:*` labels don't exist in `DKS` yet; create one with `save_issue_label` (team `DKS`) the first time it's needed.
- **Child ticket**: an issue with `parentId` set to the map. Labels: `wayfinder:<type>` (`research`/`prototype`/`grilling`/`task`). Once claimed, the ticket is assigned to the driving dev.
- **Blocking**: see **Blocking** under Conventions.
- **Frontier query**: `list_issues` for the map's open children (project `mac_desktop`, parent = map), drop any with an open blocker (see **Count open blockers**) or an assignee; first in map order wins.
- **Claim**: `save_issue` with `id` and `assignee: "me"`, the session's first write.
- **Resolve**: `save_comment` with the answer, then `save_issue` with `state: "Done"`, then append a context pointer (gist + link) to the map's Decisions-so-far (`save_issue` on the map with `patch`).

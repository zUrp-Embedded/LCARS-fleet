# Fleet.ProjectBootstrap — domain card

**Date**: 2026-07-13
**Last revised**: 2026-08-05
**Status**: active — pod project-workspace provisioning
**Referenced by**: —

Pod-workspace provisioning (pod composition layer): make the project repo in the pod's
workspace, beside its pod dir (`Fleet.Layout.pod_workspace_path/1`), BEFORE spawn and again
between two tickets, so the agent boots on a vanilla workspace. Every Git gesture runs in the
sandbox of `Fleet.PodRepo.Workspace`, fed by the gesture's own copy of the forge. Pure
functions (File / Path / git), no process.

**This file is a map, not the contract.** Each module owns its contract in its own
`@moduledoc` — read those (`h Fleet.ProjectBootstrap.Phase.Clone` in IEx, or `lib/`).
Nothing here is restated, only pointed at.

## Modules
- `Fleet.ProjectBootstrap.Phase` — bootstrap namespace; carries the only WIRED phase, `Clone`
- `Fleet.ProjectBootstrap.Phase.Clone` — pure clone/reset primitives called directly by `Fleet.Spawner.Pod` (`clone_or_skip/3`, `reset_in_place/3`)

## Config & deps
- No app-env knob of its own (the scratch root and the script path are `Fleet.PodRepo`'s). The only calibration is the `:git_timeout_ms` opt of `clone_or_skip/3`, `reset_in_place/3` and `refresh_work_base/3`: one budget for the whole gesture, copy of the forge and sandboxed passes (default 300 s; `Fleet.Spawner.Pod` passes smaller ones under its call timeouts).
- Deps: the facade's `use Boundary` declaration (`lib/fleet/project_bootstrap.ex`).

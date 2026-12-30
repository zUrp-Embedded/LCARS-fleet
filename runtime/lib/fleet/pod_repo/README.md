# Fleet.PodRepo — domain card

**Date**: 2026-09-25
**Last revised**: 2026-12-06
**Status**: active — domain card
**Referenced by**: —

Pod primitives. Git on repositories a pod can write. Such a repository is untrusted: its
configuration, hooks, attributes, alternates, gitfile and links would act on the host with the
human's rights if the engine ran Git in it. Delivery (`Fleet.Workflow`), workspace provisioning
(`Fleet.ProjectBootstrap`), the workshop face's alignment, publication and onboarding gestures
(`Fleet.Project`, `Fleet.MCP`), its pinning as a pod's reference (`Fleet.Spawner`) and the
conflict ladder's quarantine (`Fleet.Pilot`) go through this domain.

**This file is a map, not the contract.** Each module owns its contract in its `@moduledoc`.

- `Fleet.PodRepo.Fetch` — engine-owned quarantines, one per gesture and removed after it: filled
  from the forge, and with a pod's commits through the sandboxed upload-pack
  (`bin/untrusted_upload_pack.sh`), never Git run inside the pod repository; one branch of the
  forge read without any transfer (`forge_branch_head/4`); and the one repository of the engine
  that outlives its gesture, a lasting copy per workshop face (`with_lasting_copy/3`), filled the
  same way, so that following the forge costs what is new, not the face's history.
- `Fleet.PodRepo.Workspace` — the engine's gestures on a pod workspace, Git never run in it: build
  the repository beside it from the gesture's copy of the forge then swap it in, move a live pod's
  base (a pack copied, a ref written), keep the original CLAUDE.md in the engine's own directory;
  each gesture in a sandbox that sees only what it needs (`bin/workspace_provision.sh`).
- `Fleet.PodRepo.Delivery` — a pod's delivery pinned in a quarantine filled from the forge then
  from the pod; what the forge already has, read there; the regular files the delivered commit
  tracks, listed there (`listing/4`); refusals split between the engine and the pod.
- `Fleet.PodRepo.FaceGit` — the engine's Git in a face a pod writes (the workshop face), run in a
  sandbox that sees only that face (`bin/face_git.sh`); the forge brought in from the engine's
  lasting copy for that face, never fetched there with the token.

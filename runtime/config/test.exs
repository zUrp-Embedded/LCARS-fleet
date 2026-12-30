import Config

# Leave api_control_socket absent; tests needing a listener start their own instance.

# Declare the test BEAM host-side so the MCP supervisor can start.
config :lcars_fleet, mcp_boot_environment: :host
# Isolate MCP's cold-boot socket sweep from live fleets and concurrent test VMs.
config :lcars_fleet,
  mcp_sock_base: Path.join(System.tmp_dir!(), "lcars-fleet-mcp-test-#{System.pid()}")

# Isolate the pods' tmux sockets: every launch reaps a live pod of the same id (`kill-server`, then
# `pkill -9`), and some tests launch under real ids (`permanent-starfleet`). At the default base,
# the account's own, the suite would kill the running fleet's pod.
config :lcars_fleet,
  spawner_tmux_sock_base: Path.join(System.tmp_dir!(), "lcars-tmux-test-#{System.pid()}")

# Isolate the completion outbox so tests cannot replay a live fleet's pending forge writes.
config :lcars_fleet,
  pilot_completion_outbox_root:
    Path.join(System.tmp_dir!(), "lcars-completion-outbox-test-#{System.pid()}")

# The completions in flight have their own registry here, started once by test_helper.exs: the step
# rail's name (`Fleet.Pilot.CompletionsInFlight`) stays free for the tests that stand in for its
# processes.
config :lcars_fleet, :pilot_completions_registry, Fleet.Test.CompletionsRegistry

# The SocketWarden would reclaim fixture sockets with no live spawner pod; start it explicitly in its tests.
config :lcars_fleet, mcp_start_socket_warden: false
# The contribution sas's send: its tests drive `ProjectContribute.Sas` directly.
config :lcars_fleet, mcp_start_sas_warden: false

# Keep the observation listener off; dedicated tests start isolated instances.
config :lcars_fleet, observation_start_listener: false
# Avoid a global Bus subscriber; tests start ReadModel with subscribe: false.
config :lcars_fleet, observation_start_readmodel: false
# Keep the projects' cost cache off: it reads the forge; its tests start isolated instances.
config :lcars_fleet, observation_start_costs: false

# The usage history reads the real pods and writes into the real ~/.lcars; its tests start their own.
config :lcars_fleet, observation_start_usage_history: false
# Keep the probe door off; its tests start isolated listeners and registries.
config :lcars_fleet, probe_start_listener: false

# Use the repository's avatars/favicon tree rather than requiring installed media.
config :lcars_fleet, :media_root, Path.expand("../../assets", __DIR__)

# An inert launch baseline prevents accidental real launches when tests restore global config.
config :lcars_fleet, spawner_launch_backend: Fleet.Spawner.LaunchBackend.StubBackend

# Stand in for the vendor binary: the suite must not require ~/.local/bin/claude of whoever runs
# it. `true` exits at once, so a launch that ever reached it would end instead of starting a vendor.
config :lcars_fleet,
  spawner_claude_bin:
    System.find_executable("true") ||
      raise("config/test.exs: no `true` executable on PATH to stand in for the claude binary")

# Explicit nil disables the spawn-time :catalogue default and its real skills tree.
config :lcars_fleet, spawner_skills_root: nil

# CanonProof tests invoke prove_all!/0 explicitly instead of checking all assets on every test boot.
config :lcars_fleet, spawner_prove_canon_at_boot: false

# The socket provisioner stub returns a path without binding real per-pod sockets.
config :lcars_fleet, spawner_mcp_socket_provisioner: Fleet.Spawner.MCPSocketStub

# Fix the test forge identity independently of the runner. Explicit catalogue injections
# still exercise normal identity resolution.
config :lcars_fleet,
  credentials_forge_identity_override: %{name: "Test Human", email: "human@lcars.local"},
  # Provide fixture role-token paths; absence tests override this directory.
  credentials_role_tokens_dir: Path.expand("../test/support/pilot/role_tokens", __DIR__),
  # Witnesses push to local bare repositories they create: every local path is an admitted origin
  # here. Production admits only the forge prefix; untrusted_repo_test narrows this list itself.
  credentials_repo_origin_prefixes: ["/"],
  # The sandboxed upload-pack of this checkout, not an installed one.
  pod_repo_upload_pack_path: Path.expand("../bin/untrusted_upload_pack.sh", __DIR__),
  # The workspace gestures of this checkout; quarantines under the gitignored tmp/, fed by the
  # local repositories the witnesses create as forges (production admits only http(s) forges).
  pod_repo_provision_path: Path.expand("../bin/workspace_provision.sh", __DIR__),
  # The sandboxed Git of this checkout for the faces a pod writes.
  pod_repo_face_git_path: Path.expand("../bin/face_git.sh", __DIR__),
  pod_repo_scratch_root: Path.expand("../tmp/pod-repo", __DIR__),
  pod_repo_forge_allow_file: true

# Keep global background consumers/orchestrators off; dedicated tests start isolated instances.
config :lcars_fleet, admiral_start_audit_consumer: false
config :lcars_fleet, admiral_start_boot_orchestrator: false

config :lcars_fleet, admiral_start_mcp_monitor: false
config :lcars_fleet, admiral_start_toolchain_reconciler: false

# Shutdown drain is global and needs an explicitly isolated test instance.
config :lcars_fleet, admiral_start_shutdown: false
config :lcars_fleet, spawner_start_publish_consumer: false

# Disable orphan reaping, which could kill processes outside a fixture.
config :lcars_fleet, spawner_start_pod_warden: false
# Dedicated PermanentWarden tests supply explicit seams.
config :lcars_fleet, spawner_start_permanent_warden: false

# Absent pilot_step_dispatch? leaves the Poller/StepRunConsumer rail off.

# Remove production forge-write spacing from tests.
config :lcars_fleet, pilot_forge_write_spacing_ms: 0

# Direct OpsObject fallback keeps logs in the calling test's capture_log process.
# OpsObjectSyncTest exercises serialization with a dedicated instance.
config :lcars_fleet, pilot_start_ops_object_sync: false

# The session cost writer pushes into real ops faces; its tests start isolated passes.
config :lcars_fleet, pilot_start_session_cost_writer: false

# The vendor contract probe would play against the stand-in binary (`true`) at each boot of the
# suite and report it red; its tests start isolated instances.
config :lcars_fleet, pilot_start_vendor_probe: false

# Fictional test repositories have no onboarded directory. PollerTest enables the
# production admission check explicitly; this is not an operator setting.
config :lcars_fleet, pilot_require_onboarded: false

# Pod teardown archives transcripts; a test run must never write into the real ~/.lcars.
config :lcars_fleet,
  spawner_transcript_archive_root: Path.join(System.tmp_dir!(), "lcars-test-transcripts")

# A project pod's session cost records are composed into a local outbox; never the real one.
config :lcars_fleet,
  spawner_session_cost_root: Path.join(System.tmp_dir!(), "lcars-test-session-costs")

# Leave event authorization registry loading off; validation tests populate it explicitly.
config :lcars_fleet, event_router_load_event_registry: false

# Test disk fallback by default; image tests publish explicitly from temporary roots.
config :lcars_fleet, cap_profile_publish_image: false
config :lcars_fleet, sp_builder_publish_image: false

import Config

# Jury roles come from the workflow card (Fleet.Project.Roles.jury/2), not engine config.
# reviewer_roles is a test injection seam.

if File.exists?(Path.join(__DIR__, "#{Mix.env()}.exs")) do
  import_config "#{Mix.env()}.exs"
end

# Tier-0 deterministic conflict diagnosis/resolution is admin opt-in via /etc/lcars/fleet.json
# at boot. The jury still evaluates the pushed head. This switch does not control the chief pass.
config :lcars_fleet, pilot_conflict_diagnosis?: false

# Tier-2 chief conflict pass: one outsider attempt after producer rework. Fleet design flag.
config :lcars_fleet, pilot_conflict_exception_pass?: true

# Conflicts one PR may resolve before the ladder escalates instead of opening another one. The
# card's rework budget and the chief's pass belong to each conflict; this bounds a PR that its
# siblings keep overtaking.
config :lcars_fleet, pilot_conflict_episode_ceiling: 6

# Tier-2 verdict arbitration for an approved jury verdict rejected by the card's findings curve.
# The gatekeeper's ruling is separate from jury votes. Fleet design flag.
config :lcars_fleet, pilot_verdict_exception_pass?: true

# Cadence of the CI reader of each project's `main` (`Fleet.Pilot.MainCiWatch`): one run listing
# per project per pass.
config :lcars_fleet, pilot_main_ci_watch_interval_ms: 15 * 60_000

# Cadence of the architects' mail watch (`Fleet.Pilot.ArchMail`), when an exchange folder is
# declared: one listing of `courrier/` per pass. Under a minute, the latency the benches are told.
config :lcars_fleet, pilot_arch_mail_interval_ms: 30_000

# Cadence of the projects' cost cache (`Fleet.Observation.Costs`, `/api/costs`): one pass reads each
# project's records from the forge's `ops` branch and sums them. At most 15 min, so that the deck's
# costs are never more than that behind the forge.
config :lcars_fleet, observation_costs_interval_ms: 10 * 60_000

# Cadence of the version check of the vendor binary (`Fleet.Pilot.VendorProbe`): one `--version`
# per pass; the contract probe is played again only when the binary changed.
config :lcars_fleet, pilot_vendor_probe_interval_ms: 15 * 60_000

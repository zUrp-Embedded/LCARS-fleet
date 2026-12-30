<!-- Date: 2026-07-18 — brief template, rendered VERBATIM to agents (BriefTemplate strips this header at render). Prose = calibration data (F-23): edit freely, tokens {{...}} are filled by the engine. The runtime appends its contract floor (envelope, effect of each decision, findings): do not restate it here. -->
# Deliverable eval — judge decision

⚠ YOUR ROLE IS TO **JUDGE**, NOT TO PRODUCE. Create NO file, commit
NOTHING, run NO build task. The deliverable already exists (it is quoted below). Your only output is a **decision** returned via `submit_result`.

## Context
- Pipeline: {{pipeline}}
- Judged step: {{step}}
- Gate: type {{gate_type}}
{{request_section}}
## Question to decide
The step `{{step}}` delivered its result. Given the deliverable below and the
gate rules, should the gate be crossed (`continue`) — or abandon /
send back / escalate?

## Deliverable to judge (step outputs — ALREADY produced, to evaluate)
```
{{subject_body}}
```

## Gate rules (reference)
```
{{gate_rules}}
```

{{probe_section}}

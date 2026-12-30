# Calibration certificate AN-001: heating of an office

English · [Français](certificate-heating.fr.md)

Bureau of Measures, zUrp Embedded. Certificate issued on 2026-12-30 at 01:28 UTC.

## 1. Subject

| Item | Value |
|---|---|
| Instrument | LCARS-fleet, commit `8dceb81ac` |
| Certified quantity | heating of a single-person office |
| Measurand | tokens consumed |
| Duration | 2 months |
| Operator | in a hammock |

## 2. Measurement

| Component | Sessions | Tokens | Uncertainty |
|---|---:|---:|---|
| Agents of the fleet, starust project | 1,922 | 21,846,471,767 | ± 1 token |
| Test benches | n.c. | 40,000,000,000 | not declared (1) |
| **Total** | | **61,846,471,767** | see (1) |

(1) Source: the operator, from memory.

## 3. Comparison with the standard

| | Value | Unit |
|---|---:|---|
| LCARS-fleet | 61.846471767 | Gt |
| Standard: one agent alone (2) | 12.060 | Gt |
| Ratio | 5.128 | |
| Temperature of the office | not measured | °C |

(2) 603 billion tokens for 100 agents in one month, according to
[Tom's Hardware](https://www.tomshardware.com/tech-industry/artificial-intelligence/openclaw-creator-burns-through-1-3-million-in-openai-api-tokens-in-a-single-month),
scaled to one agent and two months. Title of the article: "OpenClaw creator burned through $1.3 million
in OpenAI API tokens in a single month".

Gt: gigatoken, one billion tokens, cache reads included. Not to be confused with the gigatonne.

## 4. Conformity

The instrument is declared **compliant** for the heating of an office. It exceeds the standard by 412.8 %.

## 5. Reservations

- Most of the heat is dissipated in the data centre of the vendor.
- The instrument has no thermostat. It also works in summer.
- This certificate says nothing about the performance of LCARS-fleet.

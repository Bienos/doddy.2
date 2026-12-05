# Poland Pack by voice: `get_poland_info` runs at once, like the other public look-ups

- **Date:** 2026-12-05
- **Decided by:** owner ("ok do all", on the proposal to revive Poland Pack v2 from #337 on current `main`)
- **Status:** accepted; on the live agent only after the TestFlight build that answers it and the owner's word for the sync
- **Replaces:** #337 (closed draft, built before the tool groups); its yes-first card is dropped

## Why
Poland Pack's screen (#333) reads IMGW's weather and warnings, GIOŚ's air quality and NBP's rates, but Doddy couldn't answer "jaki jest smog w Krakowie?" or "są jakieś ostrzeżenia w Gdańsku?" by voice. #337 added a voice tool, but it asked for a yes before each read. Every other look-up that reads nothing of the person's and changes nothing runs at once (ADR-575), including `convert_currency`, which also fetches a public file on the iPhone.

## Decision
- One phone tool, `get_poland_info(topic, city)`: `weather` (the station's reading now), `warnings` (IMGW warnings that name the city's county), `air` (one GIOŚ station's index), `rates` (NBP's EUR, USD and GBP averages).
- Only Warszawa, Kraków, Gdańsk, Wrocław and Poznań. A local topic needs the city the person named, or the one `where_am_i` gave. No city, or another city, is refused with a reason that points to `web_search`; a city is never guessed or swapped.
- It runs at once (`AskFirst.publicLookups`, `voice_agent_spec.py` `PUBLIC_LOOKUPS`, `doddy_rules.yaml` `public_lookups_run_at_once`, `ASK_FIRST.md`). It is allowed while driving and while the iPhone is locked, because it touches nothing of the person's. "Pause all" stops it, because it reaches another service. It is in every build, like the screen.
- The answer is built in code (`PolandVoiceAnswer`) only from what the source returned: the source, the station and its time. A reading is not a forecast, one station is not the city, and NBP's rates are not a bank's. A missing value is left out, never read as zero. A warning list that doesn't name the county is never told as "no warnings". With no data, the agent is told to say so and not guess.
- The activity log keeps the source and the city, never what the source returned.

## Consequences
- One more tool for the agent to read (`tools.json`: `not_synced`). The prompt names it in one clause.
- The requests go from the iPhone to `danepubliczne.imgw.pl`, `api.gios.gov.pl` and `api.nbp.pl`, with only the chosen city's station or county in the address, as the screen already does.

## Evidence
Swift package tests for parsing, the policy tables and the wording ran on Linux (see the pull request). The app code (`PolandOpenDataClient.swift`, the voice dispatch) is compiled only by CI's `ios-build`. Nothing has been tried on a phone or against the live sources in this session.

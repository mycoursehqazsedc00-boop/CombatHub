# CombatHub

Shared combat event dispatcher, GUID/spell cache, and adapter coordinator for Vanilla WoW 1.12 / Turtle WoW addons.

## Client DLL Mods

| Mod | Role in CombatHub | Status |
|---|---|---|
| **Nampower** (`GetNampowerVersion`) | Primary structured combat events (`SPELL_DAMAGE_EVENT_*`, `AUTO_ATTACK_*`, `SPELL_HEAL_*`, `UNIT_PET_GUID`, etc.) and spell/GUID resolution | Optional |
| **SuperWoW** (`SUPERWOW_VERSION`) | `UNIT_CASTEVENT`, `SpellInfo`, and GUID fallback via `UnitExists` | Optional |
| **ClassicAPI** (`CLASSIC_API_VERSION`) | `COMBAT_LOG_EVENT_UNFILTERED` single-unpack cache (`GetCurrentCLEU`), `UnitNameFromGUID`, `UnitOwnerGUID`, zero-alloc `C_Spell.GetSpellInfo`, `INSTANCE_ENCOUNTER_ENGAGE_UNIT` boss tracker, and `/chub perf` (`C_AddOnProfiler` / `GetAddOnMemoryUsage`) | Optional |
| **WeirdUtils (`dpslog`)** (`GetWeirdUtilsVersion("dpslog")`) | `COMBAT_LOG_EVENT_UNFILTERED` support | Optional |

## Supported Addons

`CombatHub` coordinates combat event listening via non-invasive external adapters so upstream addon code remains untouched and easy to merge:

| Addon | Adapter File | Subscribed Events | Filter Policy | Purpose |
|---|---|---|---|---|
| **[KLHThreatMeter](https://github.com/mycoursehqazsedc00-boop/KLHThreatMeter)** | `Code\KTM_CombatHub.lua` | `COMBAT_LOG_EVENT_UNFILTERED` or Nampower `*_SELF` + `UNIT_CASTEVENT` | `"self"` | Feeds self threat events without duplicate listeners |
| **[GreedMeter](https://github.com/mycoursehqazsedc00-boop/GreedMeter)** | `Parser\Adapter_CombatHub.lua` | Nampower combat, heal, dispel, aura/CC, shield, environmental, `UNIT_DIED`, roster events | `nil` (raid-wide) | Shares single Nampower event stream across the raid |
| **[EavesDrop](https://github.com/mycoursehqazsedc00-boop/EavesDrop)** | `EavesDrop_CombatHub.lua` | `COMBAT_LOG_EVENT_UNFILTERED` or Nampower `*_SELF`/`*_OTHER`, `UNIT_DIED`, pet/world events | `"self_or_pet"` for `*_OTHER`; `nil` for `*_SELF` | Drops irrelevant raid-wide `*_OTHER` traffic before addon parsing |
| **[vampify](https://github.com/mycoursehqazsedc00-boop/vampify)** | `capture\combathub.lua` | `SPELL_DAMAGE_EVENT_SELF`, `AUTO_ATTACK_SELF`, `SPELL_GO_SELF` + dynamic incoming events | `"self"` | Routes damage and optional incoming watch/perhit through one hub |

> **Note:** `BigWigs` and `ChronicleCompanion` are intentionally left untouched and run independently without interference.

## Features

- **Single Reference-Counted Listener:** `CombatHubFrame` only registers a WoW/DLL event when at least one active subscriber requests it (core lifecycle/roster events remain protected).
- **Fault-Isolated Dispatch:** Subscriber callbacks run under `pcall` with throttled error reporting (at most once every 10s per subscriber) so a Lua error in one addon never interrupts downstream addons.
- **Filtered Dispatch:** Drops non-self/non-pet events (`*_OTHER`) at the hub before invoking consumer handlers (`EavesDrop`, `KLHThreatMeter`, `vampify`).
- **Shared Roster, Pet-Owner & Spell Caches:** Pre-populates `GUID -> name`, `GUID -> unitToken` (`GetUnitToken`), and `petGUID -> ownerGUID` (`GetOwnerGUID`, including temporary item/spell guardian fallback via `<guid>owner` with bounded negative caching) on roster changes (`PARTY_MEMBERS_CHANGED`, `RAID_ROSTER_UPDATE`, `PLAYER_ENTERING_WORLD`), alongside bounded GUID (`800`) and spell (`600`) caches (`ResolveUnitName`, `ResolveSpell`). Supports `"self"`, `"self_or_pet"`, and `"self_pet_or_guardian"` filter policies.
- **Zero-Touch Fallback:** If `CombatHub` is disabled or removed, all supported addons automatically run their original event listeners unchanged.
- **Single-Unpack CLEU Cache (`GetCurrentCLEU`) & `SPELL_SUMMON` Registry:** Calls `CombatLogGetCurrentEventInfo()` once per `COMBAT_LOG_EVENT_UNFILTERED` tick into a 24-slot buffer (auto-detecting 11-arg ClassicAPI vs 9-arg `dpslog` layouts) shared across subscribers, and immediately maps `destGUID -> sourceGUID` on `SPELL_SUMMON`.
- **Internal Topic Bus (`Publish` / `SubscribeTopic` / `UnsubscribeTopic`):** Fault-isolated pub/sub channel for cross-addon features (Vampirism healing bridge, shared TWT threat bus, encounter state).
- **Shared TWT Threat Bus (`SetTWTConsumer` & `"TWT_THREAT"` / `"TWT_TANK"` topics):** On Turtle WoW (build `> 6000`), coordinates `SendAddonMessage("TWT_UDTSv4"` / `"TWT_UDTSv4_TM"`, `"limit=N"`, channel) every `0.5s` across consumers (`KLHThreatMeter`, `GreedMeter`), parses `TWTv4=` and `#TMTv1=` once using pooled entry tables, and publishes structured tables to subscribers.
- **Boss Encounter Tracker (`GetEncounterState` & `"ENCOUNTER_STATE"` topic):** Uses ClassicAPI's `INSTANCE_ENCOUNTER_ENGAGE_UNIT` + `boss1..boss5` tokens (with 1-frame deferred `EndEncounter` so same-tick `UNIT_DIED` updates `isKill`) to publish exact `"START"` and `"END"` signals without requiring `damageMeterEnabled` or combat-log file writing.
- **Slash Commands:**
  - `/chub` or `/combathub` — Show detected mod versions, hub event count, dispatched/filtered/error counts, cache sizes (GUID, Roster, Spell), and connected subscribers.
  - `/chub perf` — Show Lua memory (KB) and always-on CPU metrics (`Avg`, `Enc`, `Peak`, `>5ms` via `C_AddOnProfiler`, or `GetAddOnCPUUsage` fallback) for `CombatHub` and supported addons (requires ClassicAPI).
  - `/chub trace` — Toggle debug trace logging.
  - `/chub clear` — Clear GUID, roster, and spell caches and refresh roster/self/pet GUIDs.

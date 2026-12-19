# Provider extension evaluation

Mavlo's Mac metadata matcher owns cached `Match` values, TMDB search and manual movie/show corrections. Subtitle lookup currently uses `OnlineSubtitleClient` in `Playback.swift`, with automatic and manual search, language ranking and subtitle file loading. Keep those app-owned responsibilities intact when adding another provider.

## Proposed boundaries

| Responsibility | Provider input and output | App-owned behavior |
| --- | --- | --- |
| Metadata search | Title, year, media kind, season/episode → candidates with namespaced IDs and attribution | Ranking, manual matching, edition identity, cache, artwork sizing |
| Metadata detail | Namespaced provider ID → normalized title, dates, artwork and ratings with provenance | Merge rules, locale, pinned overrides, offline browsing |
| Subtitle search | Stable external IDs, episode, language preferences → candidates with provider ID, format, language and forced status | Ranking, user selection, forced-track behavior |
| Subtitle download | Candidate ID → bounded subtitle data and format | File validation, sidecar caching, timing offsets and libmpv loading |

Start with internal Swift protocol conformances and dependency injection for the current providers. Use explicit provider IDs in cached results to avoid collisions. Keep provider-specific credentials in Keychain and attach them only to that provider's requests. Test cancellation, throttling, invalid responses, language/forced metadata and offline fallback with local fixtures. Consult each provider's API and artwork/attribution terms before enabling it.

An external plugin system would introduce executable-code, compatibility, and signed-distribution concerns. A later separately versioned out-of-process extension can be considered once these internal contracts and migration tests are stable. The Mac playback process already has responsibility for local media, credentials and the remote control. Avoid granting an extension unrestricted access to them. This evaluation defines the initial integration surface and leaves runtime plugin loading for a future explicit design.

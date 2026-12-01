---
"posthog-ios": patch
---

Keep `$geoip_disable` on minimal `$feature_flag_called` events, so apps that set `disableGeoIp` don't get GeoIP enrichment on them.

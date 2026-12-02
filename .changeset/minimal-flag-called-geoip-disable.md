---
"posthog-ios": patch
---

Keep ingestion inputs (`$geoip_disable`, `$ip`, `$raw_user_agent`, `$host`, `$timezone` and `$cookieless_extra`) and `$device_type` on minimal `$feature_flag_called` events. Apps that set `disableGeoIp` no longer get GeoIP enrichment on minimal events, and a minimal event that starts a session no longer blanks the session's initial device type.

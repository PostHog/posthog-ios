---
"posthog-ios": patch
---

Keep ingestion inputs (`$geoip_disable`, `$ip`, `$raw_user_agent`, `$host`, `$timezone` and `$cookieless_extra`) and session-initial properties (`$device_type`, `$browser`, `$browser_version`, `$os`, `$viewport_width`, `$viewport_height` and `$current_url`) on minimal `$feature_flag_called` events whenever the event carries them. Apps that set `disableGeoIp` no longer get GeoIP enrichment on minimal events, and a minimal event that starts a session no longer blanks the session's initial device properties.

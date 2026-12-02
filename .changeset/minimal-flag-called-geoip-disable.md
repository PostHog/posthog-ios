---
"posthog-ios": patch
---

Keep ingestion inputs (`$geoip_disable`, `$ip`, `$raw_user_agent`, `$host`, `$timezone` and `$cookieless_extra`) and session-initial properties (`$device_type`, `$browser`, `$browser_version`, `$os`, `$viewport_width`, `$viewport_height`, `$current_url` and `$pathname`) on minimal `$feature_flag_called` events whenever the event carries them. Apps that set `disableGeoIp` no longer get GeoIP enrichment on minimal events, and a minimal event that starts a session no longer blanks the session's initial device properties.

Minimal events also keep every campaign and click-id param that posthog-js keeps (`gclsrc`, `dclid`, `gbraid`, `wbraid`, `msclkid`, `twclid`, `li_fat_id`, `igshid`, `ttclid`, `rdt_cid`, `epik`, `qclid`, `sccid`, `oppref`, `bfcid`, `irclid` and `_kx`), plus `locally_evaluated`, `$is_server` and `$release_id`. A session that starts with a flag call keeps its attribution when the app registers those params.

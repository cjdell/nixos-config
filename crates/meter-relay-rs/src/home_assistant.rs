use serde_json::json;

/// The unit the energy-dashboard price entities carry: Home Assistant accepts
/// `<currency>/kWh` for `entity_energy_price` (validate.py: `endswith` over
/// `f"{currency}/kWh"`), and this installation's currency is GBP.
pub const PRICE_UNIT: &str = "GBP/kWh";

/// The `device_class` / `state_class` to declare for a given unit.
///
/// A price sensor is the one non-power sensor that must declare a state
/// class: without one the recorder keeps no long-term statistics, so the
/// dashboard can price new energy but cannot re-read what the tariff was for
/// any past interval. `money` is deliberately NOT used as the device class —
/// it only accepts a bare currency, and a mismatched device class is what
/// makes HA reject the state outright.
fn classes(unit: &str) -> (serde_json::Value, serde_json::Value) {
    match unit {
        "W" => (json!("power"), json!("measurement")),
        PRICE_UNIT => (serde_json::Value::Null, json!("measurement")),
        _ => (serde_json::Value::Null, serde_json::Value::Null),
    }
}

#[derive(Clone)]
pub struct HomeAssistant {
    client: reqwest::Client,
    api: String,
    token: String,
}

impl HomeAssistant {
    pub fn new(api: String, token: String) -> Self {
        Self {
            client: reqwest::Client::new(),
            api: api.trim_end_matches('/').to_string(),
            token,
        }
    }

    pub async fn send(&self, id: &str, name: &str, value: f64, unit: &str) {
        self.send_state(id, name, json!(value), unit).await;
    }

    pub async fn send_str(&self, id: &str, name: &str, value: &str, unit: &str) {
        self.send_state(id, name, json!(value), unit).await;
    }

    async fn send_state(&self, id: &str, name: &str, value: serde_json::Value, unit: &str) {
        let url = format!("{}/api/states/sensor.{}", self.api, id);

        let (device_class, state_class) = classes(unit);
        let body = json!({
            "state": value,
            "attributes": {
                "unit_of_measurement": if unit.is_empty() { serde_json::Value::Null } else { json!(unit) },
                "device_class": device_class,
                "state_class": state_class,
                "friendly_name": name,
            }
        });

        match self
            .client
            .post(&url)
            .bearer_auth(&self.token)
            .json(&body)
            .send()
            .await
        {
            Ok(res) if res.status().is_success() => {}
            Ok(res) => tracing::warn!(id, status = %res.status(), "Home Assistant rejected state"),
            Err(err) => tracing::warn!(id, "Home Assistant request failed: {err}"),
        }
    }

    /// Delete an entity this service published in an earlier build and has
    /// now retired. Home Assistant answers 404 when it is already gone,
    /// which counts as success — the call is safe to repeat.
    pub async fn forget(&self, id: &str) {
        let url = format!("{}/api/states/sensor.{}", self.api, id);
        match self
            .client
            .delete(&url)
            .bearer_auth(&self.token)
            .send()
            .await
        {
            Ok(res) if res.status().is_success() || res.status() == reqwest::StatusCode::NOT_FOUND => {}
            Ok(res) => tracing::warn!(id, status = %res.status(), "Home Assistant entity delete failed"),
            Err(err) => tracing::warn!(id, "Home Assistant delete request failed: {err}"),
        }
    }

    /// Fire one of Home Assistant's `notify` services — mobile push from
    /// here. Accepts `notify.mobile_app_x` or the bare `mobile_app_x`.
    pub async fn notify(&self, service: &str, title: &str, message: &str) {
        let trimmed = service.trim();
        let name = trimmed.strip_prefix("notify.").unwrap_or(trimmed);
        if name.is_empty() {
            return;
        }
        let url = format!("{}/api/services/notify/{name}", self.api);
        match self
            .client
            .post(&url)
            .bearer_auth(&self.token)
            .json(&json!({"title": title, "message": message}))
            .send()
            .await
        {
            Ok(res) if res.status().is_success() => {}
            Ok(res) => tracing::warn!(service, status = %res.status(), "Home Assistant notify rejected"),
            Err(err) => tracing::warn!(service, "Home Assistant notify failed: {err}"),
        }
    }

    pub async fn read_float(&self, id: &str) -> f64 {
        match self.read_state("sensor", id).await {
            Some(state) => state.parse().unwrap_or(0.0),
            None => 0.0,
        }
    }

    /// Read an `input_boolean` as a tri-state: `None` means "did not get an
    /// answer", which is NOT the same as `false`. Any caller that gates
    /// control on the result must HOLD its last confirmed value across
    /// `None` — an HA outage must never masquerade as the user flipping a
    /// switch. (The old bool-returning read stopped the Octopus Go charge for
    /// ~40 s during the 2026-12-03 HA core update: `charging` is
    /// `use_octopus_go && in window`, and every failed read flipped the gate
    /// off for the duration of the upgrade.)
    pub async fn read_boolean(&self, id: &str) -> Option<bool> {
        boolean_from_state(self.read_state("input_boolean", id).await.as_deref())
    }

    /// Home Assistant's astronomical sun times: `next_rising` and
    /// `next_setting` from the `sun.sun` entity, as UTC epoch ms — the PV
    /// unit's sleep window preferred source (the allocator's fallback ladder
    /// in `allocation.rs` is what keeps this optional). `None` on **any**
    /// trouble — unreachable, unauthenticated, missing entity, unexpected
    /// JSON — which is all the caller needs: an absent feed ages into the
    /// computed tier, so a Home Assistant outage can never decide when the
    /// harvest bridge sleeps.
    pub async fn read_sun_times(&self) -> Option<(u64, u64)> {
        let url = format!("{}/api/states/sun.sun", self.api);
        let response = match self
            .client
            .get(&url)
            .bearer_auth(&self.token)
            // A hung Home Assistant must not stall the sun pump: this read
            // exists to be skippable. (The shared client carries no default
            // timeout; this call is the one that needs it.)
            .timeout(std::time::Duration::from_secs(10))
            .send()
            .await
        {
            Ok(response) => response,
            Err(err) => {
                tracing::debug!("Home Assistant sun read failed: {err}");
                return None;
            }
        };
        if !response.status().is_success() {
            tracing::debug!(
                status = %response.status(),
                "Home Assistant sun read returned an error"
            );
            return None;
        }
        let json = match response.json::<serde_json::Value>().await {
            Ok(json) => json,
            Err(err) => {
                tracing::debug!("Home Assistant sun read returned invalid JSON: {err}");
                return None;
            }
        };
        let attributes = json.get("attributes")?;
        let rising = attributes
            .get("next_rising")
            .and_then(serde_json::Value::as_str)
            .and_then(parse_ha_timestamp_ms)?;
        let setting = attributes
            .get("next_setting")
            .and_then(serde_json::Value::as_str)
            .and_then(parse_ha_timestamp_ms)?;
        Some((rising, setting))
    }

    async fn read_state(&self, domain: &str, id: &str) -> Option<String> {
        let url = format!("{}/api/states/{}.{}", self.api, domain, id);

        let response = match self
            .client
            .get(&url)
            .bearer_auth(&self.token)
            .send()
            .await
        {
            Ok(response) => response,
            Err(err) => {
                tracing::warn!(id, "Home Assistant read failed: {err}");
                return None;
            }
        };

        if !response.status().is_success() {
            tracing::warn!(id, status = %response.status(), "Home Assistant read returned an error");
            return None;
        }

        match response.json::<serde_json::Value>().await {
            Ok(json) => json.get("state").and_then(|s| s.as_str()).map(str::to_string),
            Err(err) => {
                tracing::warn!(id, "Home Assistant returned invalid JSON: {err}");
                None
            }
        }
    }
}

/// Map an `input_boolean`'s raw state string to a confirmed answer.
/// Anything that is not exactly `on`/`off` — a failed request, or the
/// transient `unavailable`/`unknown` states HA shows for a helper whose
/// state is still being restored after its own restart — means "no
/// confirmed answer", never `false`.
fn boolean_from_state(state: Option<&str>) -> Option<bool> {
    match state {
        Some("on") => Some(true),
        Some("off") => Some(false),
        _ => None,
    }
}

/// Parse an ISO-8601 timestamp of the shape Home Assistant prints
/// (`2026-12-03T07:58:12+00:00`, optionally with fractional seconds and
/// with `Z` instead of a numeric offset) into UTC epoch ms. Hand-rolled
/// because the crate deliberately owns no date library: this is the only
/// timestamp the relay ever *parses*, and the day-count below is the
/// standard days-from-civil form — exact across leap years and centuries.
fn parse_ha_timestamp_ms(text: &str) -> Option<u64> {
    let (date, rest) = text.split_once('T')?;
    let mut date_parts = date.split('-');
    let year: i64 = date_parts.next()?.parse().ok()?;
    let month: i64 = date_parts.next()?.parse().ok()?;
    let day: i64 = date_parts.next()?.parse().ok()?;

    // Time, then split off the offset ("+HH:MM", "-HH:MM" or "Z").
    let (time, offset) = match rest.find(['+', 'Z']) {
        Some(plus) => rest.split_at(plus),
        None => match rest.rfind('-') {
            Some(minus) if minus > 0 => rest.split_at(minus),
            _ => (rest, "Z"),
        },
    };
    let time = time.split('.').next()?;
    let mut time_parts = time.split(':');
    let hour: i64 = time_parts.next()?.parse().ok()?;
    let minute: i64 = time_parts.next()?.parse().ok()?;
    let second: i64 = time_parts.next()?.parse().ok()?;

    let offset_seconds = if offset.is_empty() || offset == "Z" {
        0
    } else {
        let sign = if offset.starts_with('-') { -1 } else { 1 };
        let body = &offset[1..];
        let (oh, om) = body.split_once(':')?;
        sign * (oh.parse::<i64>().ok()? * 3600 + om.parse::<i64>().ok()? * 60)
    };

    let days = days_from_civil(year, month, day);
    let seconds = days * 86_400 + hour * 3_600 + minute * 60 + second - offset_seconds;
    u64::try_from(seconds).ok().map(|s| s * 1_000)
}

/// Days from 1970-01-01 to a proleptic-Gregorian date (Howard Hinnant's
/// `days_from_civil`), valid far outside any range this plant will see.
fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let year = if month <= 2 { year - 1 } else { year };
    let era = if year >= 0 { year } else { year - 399 } / 400;
    let year_of_era = year - era * 400;
    let month_shifted = if month > 2 { month - 3 } else { month + 9 };
    let day_of_year = (153 * month_shifted + 2) / 5 + day - 1;
    let day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    era * 146_097 + day_of_era - 719_468
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_unanswered_boolean_read_is_not_an_off() {
        // The two confirmed answers.
        assert_eq!(boolean_from_state(Some("on")), Some(true));
        assert_eq!(boolean_from_state(Some("off")), Some(false));
        // Every flavour of "no answer" — an HA update is exactly this, and it
        // must hold the gate, not open it: a failed request, the transient
        // states HA restores helpers through, and empty.
        for unanswered in [None, Some("unavailable"), Some("unknown"), Some("")] {
            assert_eq!(
                boolean_from_state(unanswered),
                None,
                "must not read {unanswered:?} as off"
            );
        }
    }

    #[test]
    fn ha_sun_timestamps_parse_to_epoch_ms() {
        // The epoch itself, and a leap day, both as HA prints them.
        assert_eq!(parse_ha_timestamp_ms("1970-01-01T00:00:00+00:00"), Some(0));
        assert_eq!(
            parse_ha_timestamp_ms("2026-12-03T07:58:12+00:00"),
            Some(1_796_284_692_000)
        );
        // 'Z' form, fractional seconds, and a non-UTC offset (which must
        // *subtract*, never be ignored).
        assert_eq!(
            parse_ha_timestamp_ms("2026-06-22T03:43:07.500000Z"),
            Some(1_782_099_787_000)
        );
        assert_eq!(
            parse_ha_timestamp_ms("2026-06-22T04:43:07+01:00"),
            Some(1_782_099_787_000)
        );
        assert_eq!(
            parse_ha_timestamp_ms("2026-12-03T07:58:12-05:00"),
            Some(1_796_302_692_000)
        );
        // Junk stays junk: None, never a wrong number.
        for bad in [
            "",
            "2026-12-03 07:58:12",
            "not a time",
            "2026-12-03Tgarbage",
            "2026-12-03T07:58",
        ] {
            assert_eq!(parse_ha_timestamp_ms(bad), None, "accepted junk: {bad:?}");
        }
    }
}

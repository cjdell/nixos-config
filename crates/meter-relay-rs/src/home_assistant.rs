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

    pub async fn read_boolean(&self, id: &str) -> bool {
        self.read_state("input_boolean", id).await.as_deref() == Some("on")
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

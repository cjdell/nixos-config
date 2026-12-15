//! Slack, the way Slack asks to be used now.
//!
//! There are two ways to put a picture in a channel and only one of them still works. The old
//! `files.upload` is deprecated — it answers `{"ok":false,"error":"method_deprecated"}` — and
//! `files.upload_v2` does not exist at all (measured from this box: 404). The current sequence is
//! three calls, and the middle one goes to a *different host*:
//!
//! 1. `POST https://slack.com/api/files.getUploadURLExternal` with `filename` and `length` → an
//!    `upload_url` on `files.slack.com` and a `file_id`.
//! 2. `POST` the raw bytes to that URL. `PUT` is redirected (`302` to `https://slack.com`, which
//!    is why a hand-rolled client that follows the redirect silently uploads nothing); `POST` with
//!    `Content-Type: application/octet-stream` answers `OK - <n>`.
//! 3. `POST https://slack.com/api/files.completeUploadExternal` with
//!    `{"files":[{"id":"…"}],"channel_id":"…","initial_comment":"…"}`.
//!
//! Two measured traps worth repeating, because both look like a bug in *this* code when they are not:
//!
//! * `files[0].filename` is **not** accepted by `completeUploadExternal` — the name is given in
//!   step 1 and the object in step 3 is only `{"id": …}`. Adding anything else returns
//!   `invalid_arguments`.
//! * The channel field in step 3 is `channel_id`, and the trap is worse than a rejected name:
//!   `{"channel": "cameras"}` returns `{"ok": true}` and posts **nothing** — `files.info` on the
//!   uploaded file afterwards shows `shared_in: null`. Slack accepted the bytes and never made a
//!   message, which is precisely the "everything green, nothing in the channel" failure this feed
//!   was written against. So the code only ever sends `channel_id`, and [`post_files`] refuses to
//!   start an upload before it has one.
//! * `completeUploadExternal` wants a `channel_id`, not a channel name: `cameras` is refused where
//!   `chat.postMessage` accepts it. Hence [`resolve_channel`], which reads the channel list once at
//!   start-up. A hardcoded `C09KCS3EGGN` in the flake would be a fact that silently rots the day
//!   somebody renames the channel, and rule 31 is about exactly this: ask the socket.
//!
//! Step 3's `files` is a **list**, which is how a detection gets both of its pictures — the full
//! frame and the close-up — in one message rather than two messages in the channel.
//!
//! Every Slack response is HTTP 200, success or not, so `ok` is the only status that means
//! anything here, and every failure path returns Slack's own `error` string rather than a guess.
//!
//! The token comes from the environment, injected by systemd's `EnvironmentFile`, and is never
//! printed: rule 13. The only place it appears in this file is as a header value.

use common_json as j;
use reqwest::blocking as rw;
use std::sync::{Arc, Mutex};
use std::time::Duration;

const SLACK_API: &str = "https://slack.com/api";

/// How many times a file upload is attempted before the detection is posted without it. See
/// [`Slack::upload_file`] for why the number is three and not one.
const UPLOAD_ATTEMPTS: u32 = 3;

/// A discovered channel id is worth keeping: the id is learned from a post (see [`post_text`]), so a
/// process that forgets it makes the *first* detection after every restart text-only. A file is the
/// whole of the persistence.
pub fn read_cached_channel_id(path: &str) -> Option<String> {
    match std::fs::read_to_string(path) {
        Ok(s) => {
            let id = s.trim().to_string();
            if id.is_empty() {
                None
            } else {
                Some(id)
            }
        }
        Err(_) => None,
    }
}

pub fn write_cached_channel_id(path: &str, id: &str) -> bool {
    if id.is_empty() {
        return false;
    }
    let dir = std::path::Path::new(path)
        .parent()
        .map(|p| p.to_path_buf())
        .unwrap_or_else(|| std::path::PathBuf::from("/"));
    if std::fs::create_dir_all(&dir).is_err() {
        return false;
    }
    std::fs::write(path, id).is_ok()
}

pub struct Slack {
    token: String,
    client: rw::Client,
    channel: String,
    /// The id, once known.  `Arc<Mutex<…>>` because the *poster* thread can learn it as a side
    /// effect of a successful text post (see [`post_text`]) and the upload path needs it afterwards.
    channel_id: Arc<Mutex<Option<String>>>,
}

impl Slack {
    pub fn new(token: &str, channel: &str) -> Slack {
        Slack {
            token: token.to_string(),
            // Rule 11: every wait is bounded. 5 s to connect, 20 s for the whole exchange — a hung
            // upload must be the answer, not a process that never returns.
            client: rw::Client::builder()
                .connect_timeout(Duration::from_secs(5))
                .timeout(Duration::from_secs(20))
                .build()
                .unwrap_or_default(),
            channel: channel.to_string(),
            channel_id: Arc::new(Mutex::new(None)),
        }
    }

    pub fn channel_id(&self) -> Option<String> {
        self.channel_id.lock().unwrap().clone()
    }

    /// A channel id supplied by configuration, which skips the lookup entirely.  Used when the
    /// bot's scopes do not include `channels:read` — the id is then a fact the operator knows and
    /// the flake declares, not something this process can ask.
    pub fn set_channel_id(&self, id: &str) {
        if !id.is_empty() {
            *self.channel_id.lock().unwrap() = Some(id.to_string());
        }
    }

    fn auth_header(&self) -> String {
        format!("Bearer {}", self.token)
    }

    fn post_form(&self, path: &str, fields: &[(&str, String)]) -> Result<j::Json, String> {
        let resp = self
            .client
            .post(format!("{SLACK_API}/{path}"))
            .header("Authorization", self.auth_header())
            .form(fields)
            .send()
            .map_err(|e| format!("{path}: {e}"))?;
        json_or_error(path, resp)
    }

    fn post_json(&self, path: &str, body: &str) -> Result<j::Json, String> {
        let resp = self
            .client
            .post(format!("{SLACK_API}/{path}"))
            .header("Authorization", self.auth_header())
            .header("Content-Type", "application/json")
            .body(body.to_string())
            .send()
            .map_err(|e| format!("{path}: {e}"))?;
        json_or_error(path, resp)
    }

    /// `auth.test` — the cheapest possible proof the token is alive and which bot it is.
    pub fn auth_test(&self) -> Result<String, String> {
        let v = self.post_form("auth.test", &[])?;
        Ok(v.get("user")
            .and_then(|u| u.as_str())
            .unwrap_or("unknown")
            .to_string())
    }

    /// Resolve the channel name to its id, once.
    ///
    /// The first page takes **no cursor at all**. `cursor=0` is a real measurement here, not a
    /// guess: it comes back `{"ok":false,"error":"invalid_cursor"}` from this workspace, which is
    /// the kind of thing that looks like a dead token and is not. Pagination is `next_cursor`, and
    /// the loop stops as soon as the name is found.
    pub fn resolve_channel(&self) -> Result<String, String> {
        let mut cursor = String::new();
        for _ in 0..10 {
            let v = self.post_form("conversations.list", &list_fields(&cursor))?;
            let channels = v
                .get("channels")
                .and_then(|c| c.as_array())
                .ok_or_else(|| "conversations.list returned no channels".to_string())?;
            for c in channels {
                if c.get("name").and_then(|n| n.as_str()) == Some(self.channel.as_str()) {
                    let id = c
                        .get("id")
                        .and_then(|i| i.as_str())
                        .ok_or_else(|| format!("channel {} has no id", self.channel))?
                        .to_string();
                    self.set_channel_id(&id);
                    return Ok(id);
                }
            }
            cursor = v
                .get("response_metadata")
                .and_then(|m| m.get("next_cursor"))
                .and_then(|c| c.as_str())
                .unwrap_or("")
                .to_string();
            if cursor.is_empty() {
                break;
            }
        }
        Err(format!(
            "channel {} was not in the workspace's channel list",
            self.channel
        ))
    }

    /// A text-only message.  Also the fallback when the upload fails: the alert reaching the
    /// channel without a picture is worth more than no alert at all, and the difference is in the
    /// text.
    pub fn post_text(&self, text: &str) -> Result<(), String> {
        let channel = self
            .channel_id()
            .unwrap_or_else(|| self.channel.clone());
        let body = j::emit(
            &j::object(vec![
                ("channel".into(), j::string(&channel)),
                ("text".into(), j::string(text)),
                ("unfurl_links".into(), j::boolean(false)),
            ]),
            0,
        );
        let v = self.post_json("chat.postMessage", &body)?;
        if v.get("ok").and_then(|o| o.as_bool()) == Some(true) {
            // `chat.postMessage` answers with the id it used. A bot whose scopes do not include
            // `channels:read` — the measured case for this workspace, where `conversations.list`
            // returned 47 channels and `cameras` was not among them — can still learn the id from a
            // post it was allowed to make, which is the socket-asking version of the same fact
            // (AGENTS.md rule 31). It is a *discovered* constant, not a hardcoded one.
            if self.channel_id().is_none() {
                if let Some(id) = v.get("channel").and_then(|c| c.as_str()) {
                    self.set_channel_id(id);
                }
            }
            return Ok(());
        }
        Err(format!(
            "chat.postMessage: {}",
            v.get("error")
                .and_then(|e| e.as_str())
                .unwrap_or("unknown error")
        ))
    }

    /// Upload one file and return its id. Split out because a detection is now two files in one
    /// message, and the step that can fail is this one, per file.
    ///
    /// Retried, with a short backoff. On 2026-12-14 a detection lost its full frame to one
    /// `error sending request` against `files.slack.com` — the CDN answered in 50 ms a minute
    /// later, so the loss was a blip and the feed had no way to ask again. Three attempts, 2 s and
    /// 4 s apart: bounded, so a Slack that is genuinely down fails in a few seconds rather than
    /// hanging the post thread. The `upload_url` is re-requested on every attempt because the one
    /// that failed is not guaranteed to be reusable.
    fn upload_file(&self, filename: &str, bytes: &[u8]) -> Result<String, String> {
        let mut last = String::new();
        for attempt in 0..UPLOAD_ATTEMPTS {
            match self.upload_once(filename, bytes) {
                Ok(id) => return Ok(id),
                Err(e) => {
                    if !is_transient(&e) {
                        return Err(e);
                    }
                    last = e;
                    if attempt + 1 < UPLOAD_ATTEMPTS {
                        println!(
                            "upload of {filename} failed (attempt {} of {UPLOAD_ATTEMPTS}): {last}; retrying",
                            attempt + 1
                        );
                        std::thread::sleep(Duration::from_secs(2 + 2 * attempt as u64));
                    }
                }
            }
        }
        Err(format!("{last} (after {UPLOAD_ATTEMPTS} attempts)"))
    }

    fn upload_once(&self, filename: &str, bytes: &[u8]) -> Result<String, String> {
        let u = self.post_form(
            "files.getUploadURLExternal",
            &[
                ("filename", filename.to_string()),
                ("length", bytes.len().to_string()),
            ],
        )?;
        let upload_url = u
            .get("upload_url")
            .and_then(|x| x.as_str())
            .ok_or_else(|| {
                format!(
                    "getUploadURLExternal returned no upload_url: {}",
                    slack_err(&u)
                )
            })?
            .to_string();
        let file_id = u
            .get("file_id")
            .and_then(|x| x.as_str())
            .ok_or_else(|| {
                format!(
                    "getUploadURLExternal returned no file_id: {}",
                    slack_err(&u)
                )
            })?
            .to_string();

        // Step 2 is a POST to files.slack.com with the raw bytes.  The `Content-Type` is not
        // decoration: without it the upload is accepted by the CDN and then rejected by Slack.
        let up = self
            .client
            .post(&upload_url)
            .header("Content-Type", "application/octet-stream")
            .body(bytes.to_vec())
            .send()
            .map_err(|e| format!("upload to files.slack.com: {e}"))?;
        if !up.status().is_success() {
            return Err(format!("upload to files.slack.com: HTTP {}", up.status()));
        }
        let echoed = up.text().unwrap_or_default();
        if !echoed.starts_with("OK") {
            return Err(format!("upload rejected by files.slack.com: {echoed}"));
        }

        Ok(file_id)
    }

    /// Attach one or more files to a single message in the channel.
    ///
    /// `completeUploadExternal` takes a *list* of ids, so a detection reaches the channel as one
    /// message carrying the full frame and the close-up: two pictures, one entry in the channel. A
    /// file that fails to upload is dropped and the rest still post — a message with one picture
    /// beats a message with none — and the count returned is what the health page shows.
    pub fn post_files(
        &self,
        text: &str,
        files: &[(String, Vec<u8>)],
    ) -> Result<Vec<String>, String> {
        let channel = self.channel_id().ok_or_else(|| {
            format!(
                "channel {} is unresolved, so an attachment cannot be posted",
                self.channel
            )
        })?;
        if files.is_empty() {
            return Err("no files to attach".to_string());
        }

        let mut ids = Vec::new();
        let mut landed = Vec::new();
        let mut failures = Vec::new();
        for (name, bytes) in files {
            match self.upload_file(name, bytes) {
                Ok(id) => {
                    ids.push(id);
                    landed.push(name.clone());
                }
                Err(e) => failures.push(format!("{name}: {e}")),
            }
        }
        if ids.is_empty() {
            return Err(format!("every upload failed: {}", failures.join("; ")));
        }

        let body = complete_body(&ids, &channel, text);
        let v = self.post_json("files.completeUploadExternal", &body)?;
        if v.get("ok").and_then(|o| o.as_bool()) == Some(true) {
            if !failures.is_empty() {
                println!("partial attachment: {}", failures.join("; "));
            }
            return Ok(landed);
        }
        Err(format!("files.completeUploadExternal: {}", slack_err(&v)))
    }

    /// A detection, as the feed wants it posted: the pictures if Slack accepts the uploads, the text
    /// if it does not. The returned list is the names that actually landed — the answer to the only
    /// question that matters after 2026-12-12, which is not "did something appear in the channel"
    /// but "which pictures arrived".
    pub fn post_detection(
        &self,
        text: &str,
        frames: &[(String, Vec<u8>)],
    ) -> Result<Vec<String>, String> {
        if frames.is_empty() {
            return self
                .post_text(text)
                .map(|()| Vec::new())
                .map_err(|e| format!("text post failed: {e}"));
        }
        match self.post_files(text, frames) {
            Ok(names) => Ok(names),
            Err(e) => self
                .post_text(&format!("{text} (attachment failed: {e})"))
                .map(|()| Vec::new())
                .map_err(|e2| format!("upload failed: {e}; text post failed: {e2}")),
        }
    }
}


/// The step-3 body: a list of `{"id": …}` objects, a `channel_id`, and the caption. Split out so the
/// shape is a test rather than a comment — `files[0].filename` is refused by Slack, and `channel`
/// instead of `channel_id` posts nothing while returning `ok`.
fn complete_body(ids: &[String], channel_id: &str, text: &str) -> String {
    j::emit(
        &j::object(vec![
            (
                "files".into(),
                j::array(
                    ids.iter()
                        .map(|id| j::object(vec![("id".into(), j::string(id))]))
                        .collect::<Vec<j::Json>>(),
                ),
            ),
            ("channel_id".into(), j::string(channel_id)),
            ("initial_comment".into(), j::string(text)),
        ]),
        0,
    )
}

/// The query for one page of `conversations.list`, split out so the rule "the first page carries no
/// cursor" is a test rather than a comment.
fn list_fields(cursor: &str) -> Vec<(&'static str, String)> {
    let mut fields = vec![("exclude_archived", "true".to_string()), ("limit", "200".to_string())];
    if !cursor.is_empty() {
        fields.push(("cursor", cursor.to_string()));
    }
    fields
}

fn slack_err(v: &j::Json) -> String {
    v.get("error")
        .and_then(|e| e.as_str())
        .unwrap_or("unknown error")
        .to_string()
}

fn json_or_error(path: &str, resp: rw::Response) -> Result<j::Json, String> {
    let status = resp.status();
    let body = resp
        .text()
        .map_err(|e| format!("{path}: reading response: {e}"))?;
    if status != reqwest::StatusCode::OK {
        return Err(format!("{path}: HTTP {status}"));
    }
    j::parse(&body).map_err(|e| format!("{path}: response was not JSON ({e})"))
}

/// A failure worth trying again is one where the request never got an answer: a transport error or
/// a 5xx from Slack or its CDN. `invalid_arguments`, `channel_not_found` and a 4xx are the feed
/// being wrong, and repeating them three times buys nothing but a slower feed and three orphaned
/// uploads.
fn is_transient(error: &str) -> bool {
    if error.contains("error sending request")
        || error.contains("connection reset")
        || error.contains("timed out")
        || error.contains("timeout")
    {
        return true;
    }
    // "upload to files.slack.com: HTTP 503" — a 5xx is the other side being briefly unavailable.
    match error.find("HTTP ") {
        Some(i) => {
            let code = &error[i + 5..];
            code.starts_with('5') || code.starts_with("429")
        }
        None => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_blip_is_worth_retrying_and_a_refusal_is_not() {
        // The 2026-12-14 lost frame was a transport error against files.slack.com; the failures
        // that must not be retried are Slack telling the feed it is wrong.
        assert!(is_transient("upload to files.slack.com: error sending request for url (https://files.slack.com/upload/v1/xyz)"));
        assert!(is_transient("files.slack.com: reading response: timed out"));
        assert!(is_transient("upload to files.slack.com: HTTP 503"));
        assert!(is_transient("upload to files.slack.com: HTTP 429"));
        assert!(!is_transient("getUploadURLExternal: invalid_arguments"));
        assert!(!is_transient("files.completeUploadExternal: channel_not_found"));
        assert!(!is_transient("upload to files.slack.com: HTTP 400"));
        assert!(!is_transient("upload rejected by files.slack.com: Bad Request"));
    }

    #[test]
    fn a_non_ok_slack_response_is_an_error_not_a_success() {
        // Slack answers 200 for failures, so `ok` is the only thing that can be trusted.
        let v = j::parse(r#"{"ok":false,"error":"method_deprecated"}"#).unwrap();
        assert_eq!(slack_err(&v), "method_deprecated");
        assert_ne!(v.get("ok").and_then(|o| o.as_bool()), Some(true));
    }

    #[test]
    fn the_upload_body_is_the_shape_slack_accepts() {
        let body = complete_body(&["F123".to_string()], "C09KCS3EGGN", "person on workshop");
        // `common-json`'s object is a BTreeMap, so the keys come out in sorted order; Slack does not
        // care about the order of a JSON object, and this asserts the shape rather than the bytes.
        assert_eq!(
            body,
            "{\"channel_id\":\"C09KCS3EGGN\",\"files\":[{\"id\":\"F123\"}],\"initial_comment\":\"person on workshop\"}"
        );
        // `filename` in step 3 is the mistake this crate measured: it is refused outright.
        assert!(!body.contains("filename"));
    }

    #[test]
    fn two_frames_post_as_one_message_with_both_ids() {
        // `completeUploadExternal` takes a list, which is how a detection gets its full frame and
        // its close-up in a single channel entry instead of two.
        let body = complete_body(
            &["F1".to_string(), "F2".to_string()],
            "C09KCS3EGGN",
            "person on woodwork",
        );
        assert!(body.contains("{\"id\":\"F1\"},{\"id\":\"F2\"}"), "{body}");
        assert!(!body.contains("\"channel\":"), "step 3 takes channel_id only");
    }

    #[test]
    fn the_first_page_of_conversations_list_has_no_cursor() {
        // `cursor=0` is not "the first page": this workspace answers it with `invalid_cursor`, so a
        // resolver that passes it sees a dead token where there is a perfectly good one.
        assert!(!list_fields("").iter().any(|(k, _)| *k == "cursor"));
        assert!(list_fields("abc").iter().any(|(k, _)| *k == "cursor"));
    }

    #[test]
    fn a_cached_channel_id_survives_a_restart_and_a_blank_file_is_not_an_id() {
        let dir = std::path::PathBuf::from(
            std::env::var("TMPDIR").unwrap_or_else(|_| "/tmp".to_string()),
        );
        let p = format!("camera-feed-channel-{}.id", common_ctime::now_unix());
        let full = dir.join(&p);
        let full = full.to_string_lossy().to_string();
        assert!(write_cached_channel_id(&full, "C09KCS3EGGN"));
        assert_eq!(read_cached_channel_id(&full).as_deref(), Some("C09KCS3EGGN"));
        std::fs::write(&full, "  \n").unwrap();
        assert_eq!(read_cached_channel_id(&full), None, "blank is not an id");
        let _ = std::fs::remove_file(&full);
    }

    #[test]
    fn a_known_channel_id_is_held_and_an_empty_configured_one_does_not_clear_it() {
        let s = Slack::new("xoxb-not-a-real-token", "cameras");
        assert_eq!(s.channel_id(), None);
        assert_eq!(s.channel.clone(), "cameras");
        s.set_channel_id("C09KCS3EGGN");
        assert_eq!(s.channel_id(), Some("C09KCS3EGGN".to_string()));
        // An empty configured id must not overwrite a discovered one.
        s.set_channel_id("");
        assert_eq!(s.channel_id(), Some("C09KCS3EGGN".to_string()));
    }
}

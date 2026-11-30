//! Telegram notifications. Every alert first goes to the `outbox` table, then
//! `flush` tries to send everything that is waiting. A failed send stays in the
//! table and is retried in the next cycle; monitoring itself never stops.
use crate::{config::Config, db, log::Log};
use anyhow::{bail, Result};
use rusqlite::Connection;
use std::{fmt, time::Duration};

/// Sends one text message. Tests replace it with a fake.
pub type Send<'a> = dyn FnMut(&str) -> Result<()> + 'a;

/// Telegram refuses text longer than 4096 characters, so a longer alert would wait forever.
const MAX_CHARS: usize = 4000;

/// A failure that hits every message (no network, wrong token, rate limit):
/// `flush` stops and the rest waits for the next cycle.
#[derive(Debug)]
pub struct Unavailable(pub String);

impl fmt::Display for Unavailable {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Unavailable {}

pub fn telegram(cfg: &Config) -> impl FnMut(&str) -> Result<()> {
    let agent = ureq::AgentBuilder::new()
        .timeout(Duration::from_secs(10))
        .build();
    let url = format!(
        "https://api.telegram.org/bot{}/sendMessage",
        cfg.telegram_bot_token
    );
    let chat_id = cfg.telegram_chat_id.clone();
    move |text| {
        let text: String = text.chars().take(MAX_CHARS).collect();
        let body = serde_json::json!({ "chat_id": chat_id, "text": text });
        // Errors are rebuilt by hand: ureq's own messages contain the URL, i.e. the token.
        match agent.post(&url).send_json(body) {
            Ok(_) => Ok(()),
            Err(ureq::Error::Status(code, response)) => {
                let reply: serde_json::Value = response.into_json().unwrap_or_default();
                let why = reply["description"].as_str().unwrap_or("no description");
                let error = format!("Telegram answered HTTP {code}: {why}");
                // 400 = this message was refused; 401/403/404/429 concern every message.
                if code == 400 {
                    bail!(error)
                }
                Err(Unavailable(error).into())
            }
            Err(ureq::Error::Transport(t)) => {
                Err(Unavailable(format!("Telegram unreachable: {}", t.kind())).into())
            }
        }
    }
}

/// Sends waiting alerts in order. A message Telegram refuses does not block the
/// others; when Telegram is unavailable, the rest waits for the next cycle.
pub fn flush(db: &Connection, log: &Log, send: &mut Send) -> Result<()> {
    let pending = db::pending_alerts(db)?;
    let waiting = pending.len();
    for (id, text, last_error) in pending {
        // "#7 FIM: INCIDENT MODIFIED style.css" - title, type and file of the message.
        let lines: Vec<&str> = text.lines().take(3).collect();
        let summary = format!("#{id} {}", lines.join(" "));
        match send(&text) {
            Ok(()) => {
                db::alert_sent(db, id)?;
                log.write("ALERT_SENT", &summary);
            }
            Err(e) => {
                let error = format!("{e:#}");
                db::alert_failed(db, id, &error)?;
                // The same error is logged once, not again in every cycle.
                if last_error.as_deref() != Some(error.as_str()) {
                    let why = format!("{summary}: {error} ({waiting} waiting, will retry)");
                    log.write("ALERT_FAILED", &why);
                }
                if e.is::<Unavailable>() {
                    break;
                }
            }
        }
    }
    Ok(())
}

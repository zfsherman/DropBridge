//! Translate between the macOS process protocol and the nearby transport.
//! Only public display fields cross stdout. Library metadata also contains
//! paths, text previews and addresses and must never be serialized wholesale.
use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};
use std::path::Path;
use std::time::{Duration, Instant};

use rqs_lib::channel::{ChannelAction, ChannelDirection, ChannelMessage, TransferType};
use rqs_lib::{
    EndpointInfo, OutboundPayload, SendInfo, SendRequest, State, TextPayloadType, TransferMetadata,
};
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::sync::{broadcast, mpsc, oneshot};
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "lowercase")]
pub enum Command {
    Send {
        id: String,
        peer: String,
        files: Vec<String>,
    },
    Accept {
        id: String,
    },
    Reject {
        id: String,
    },
    Cancel {
        id: String,
    },
    Announce,
    Quit,
}

struct Peer {
    id: String,
    name: String,
    addr: SocketAddr,
}

fn unsafe_label_char(c: char) -> bool {
    c.is_control()
        || matches!(c, '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
}

fn display_name(raw: &str) -> String {
    let name: String = raw
        .trim()
        .chars()
        .filter(|c| !unsafe_label_char(*c))
        .take(100)
        .collect();
    if name.is_empty() {
        "附近设备".into()
    } else {
        name
    }
}

struct Transfer {
    id: String,
    wire_id: String,
    name: String,
    direction: TransferType,
    kind: &'static str,
    pin: Option<String>,
    files: Vec<String>,
    total: u64,
    done: u64,
    consent: bool,
    cancel: Option<oneshot::Sender<()>>,
    last_activity: Instant,
}

fn valid_pin(meta: &TransferMetadata) -> Option<String> {
    meta.pin_code
        .clone()
        .filter(|s| s.len() == 4 && s.bytes().all(|c| c.is_ascii_digit()))
}

impl Transfer {
    fn offer(id: String, meta: TransferMetadata) -> Option<Self> {
        let pin = Some(valid_pin(&meta)?);
        let kind = match (&meta.text_type, &meta.files) {
            (Some(TextPayloadType::Text), None) => "text",
            (Some(TextPayloadType::Url), None) => "url",
            (None, Some(files)) if !files.is_empty() => "files",
            _ => return None,
        };
        Some(Self {
            wire_id: id.clone(),
            id,
            direction: TransferType::Inbound,
            name: display_name(meta.source.as_ref().map_or("", |s| s.name.as_str())),
            kind,
            pin,
            files: meta.files.unwrap_or_default(),
            total: meta.total_bytes,
            done: 0,
            consent: false,
            cancel: None,
            last_activity: Instant::now(),
        })
    }

    fn event(&self, status: &str) -> Value {
        json!({
            "type": status, "id": self.id,
            "direction": if self.direction == TransferType::Inbound { "in" } else { "out" },
            "kind": self.kind, "name": self.name, "pin": self.pin,
            "files": self.files, "total": self.total, "done": self.done,
        })
    }

    fn error(&self, message: &str) -> Value {
        let mut event = self.event("error");
        event["message"] = json!(message);
        event
    }
}

pub struct Bridge {
    peers: HashMap<String, Peer>,
    active: Option<Transfer>,
    transport: mpsc::Sender<SendRequest>,
    actions: broadcast::Sender<ChannelMessage>,
}

impl Bridge {
    pub fn new(
        transport: mpsc::Sender<SendRequest>,
        actions: broadcast::Sender<ChannelMessage>,
    ) -> Self {
        Self {
            transport,
            actions,
            active: None,
            peers: HashMap::new(),
        }
    }

    pub fn endpoint(&mut self, endpoint: EndpointInfo) -> Option<Value> {
        if endpoint.present == Some(true) {
            let ip: IpAddr = endpoint.ip?.parse().ok()?;
            let port = endpoint.port?.parse::<u16>().ok().filter(|p| *p != 0)?;
            let addr = SocketAddr::new(ip, port);
            let name = display_name(&endpoint.name.unwrap_or_default());
            if self
                .peers
                .get(&endpoint.id)
                .is_some_and(|p| p.addr == addr && p.name == name)
            {
                return None;
            }
            self.peers.insert(
                endpoint.id,
                Peer {
                    id: Uuid::new_v4().to_string(),
                    name,
                    addr,
                },
            );
        } else {
            self.peers.remove(&endpoint.id)?;
        }
        let mut peers: Vec<_> = self.peers.values().collect();
        peers.sort_by_key(|p| (&p.name, &p.id));
        Some(json!({"type":"peers", "peers": peers.iter().map(|p| json!({
            "id": p.id, "name": p.name
        })).collect::<Vec<_>>() }))
    }

    pub fn command(&mut self, command: Command) -> Option<Value> {
        match command {
            Command::Send { id, peer, files } => self
                .send(&id, &peer, files)
                .err()
                .map(|message| json!({"type":"error","direction":"out","id":id,"message":message})),
            Command::Accept { ref id } | Command::Reject { ref id } => {
                let active = self.active.as_mut().filter(|t| {
                    t.id == *id && !t.consent && t.direction == TransferType::Inbound
                })?;
                if matches!(command, Command::Accept { .. })
                    && active.last_activity.elapsed() < IDLE_TIMEOUT
                {
                    active.consent = true;
                    active.last_activity = Instant::now();
                    self.action(id.clone(), ChannelAction::AcceptTransfer);
                    None
                } else {
                    self.action(id.clone(), ChannelAction::RejectTransfer);
                    Some(self.active.take()?.event("rejected"))
                }
            }
            Command::Cancel { id } => {
                self.active.as_ref().filter(|t| t.id == id)?;
                Some(self.cancel()?.event("cancelled"))
            }
            Command::Announce => None,
            Command::Quit => {
                self.cancel();
                None
            }
        }
    }

    fn send(&mut self, id: &str, peer: &str, paths: Vec<String>) -> Result<(), &'static str> {
        if id.is_empty() {
            return Err("传输编号无效。");
        }
        if self.active.is_some() {
            return Err("请等待当前传输完成。");
        }
        let peer = self
            .peers
            .values()
            .find(|p| p.id == peer)
            .ok_or("设备已离线，请重新选择。")?;
        if paths.is_empty() || paths.len() > 100 {
            return Err("请一次选择 1 到 100 个文件。");
        }
        let mut total = 0u64;
        let mut files = Vec::new();
        for path in &paths {
            let path = Path::new(path);
            if !path.is_absolute() {
                return Err("请选择本地文件。");
            }
            let meta = path
                .symlink_metadata()
                .ok()
                .filter(|m| m.is_file())
                .ok_or("请检查文件是否存在，并选择普通文件。")?;
            total = total
                .checked_add(meta.len())
                .filter(|n| *n <= i64::MAX as u64)
                .ok_or("文件过大。")?;
            files.push(
                path.file_name()
                    .and_then(|n| n.to_str())
                    .filter(|name| {
                        !name.trim().is_empty()
                            && name.len() <= 255
                            && !name.starts_with('.')
                            && !name.contains(['\\', ':'])
                            && !name.chars().any(unsafe_label_char)
                    })
                    .ok_or("无法发送隐藏文件或含特殊字符的文件，请重命名后重试。")?
                    .to_owned(),
            );
        }
        let wire_id = Uuid::new_v4().to_string();
        let (cancel, rx) = oneshot::channel();
        self.transport
            .try_send((
                SendInfo {
                    id: wire_id.clone(),
                    name: peer.name.clone(),
                    addr: peer.addr.to_string(),
                    ob: OutboundPayload::Files(paths),
                },
                rx,
            ))
            .map_err(|_| "快速分享服务暂时不可用，请重新开启。")?;
        self.active = Some(Transfer {
            id: id.to_owned(),
            wire_id,
            name: peer.name.clone(),
            direction: TransferType::Outbound,
            kind: "files",
            pin: None,
            files,
            total,
            done: 0,
            consent: true,
            cancel: Some(cancel),
            last_activity: Instant::now(),
        });
        Ok(())
    }

    fn action(&self, id: String, action: ChannelAction) {
        let _ = self.actions.send(ChannelMessage {
            id,
            direction: ChannelDirection::FrontToLib,
            action: Some(action),
            ..Default::default()
        });
    }

    fn cancel(&mut self) -> Option<Transfer> {
        let mut transfer = self.active.take()?;
        if let Some(cancel) = transfer.cancel.take() {
            let _ = cancel.send(());
        } else {
            self.action(
                transfer.wire_id.clone(),
                if transfer.consent {
                    ChannelAction::CancelTransfer
                } else {
                    ChannelAction::RejectTransfer
                },
            );
        }
        Some(transfer)
    }

    // Keep a second deadline independent of the UI, including if its reader stalls.
    pub fn expire(&mut self) -> Option<Value> {
        self.active
            .as_ref()
            .filter(|t| t.last_activity.elapsed() >= IDLE_TIMEOUT)?;
        Some(self.cancel()?.error("传输超时，请重新发送。"))
    }

    pub fn message(&mut self, msg: ChannelMessage) -> Option<Value> {
        if msg.direction != ChannelDirection::LibToFront {
            return None;
        }
        let state = msg.state?;
        let direction = msg.rtype?;
        if state == State::WaitingForUserConsent && direction == TransferType::Inbound {
            let offer = msg
                .meta
                .and_then(|meta| Transfer::offer(msg.id.clone(), meta));
            if self.active.is_some() || offer.is_none() {
                self.action(msg.id, ChannelAction::RejectTransfer);
                return None;
            }
            self.active = offer;
            return Some(self.active.as_ref()?.event("offer"));
        }
        let active = self
            .active
            .as_mut()
            .filter(|t| t.wire_id == msg.id && t.direction == direction)?;
        active.last_activity = Instant::now();
        match state {
            State::SentIntroduction if direction == TransferType::Outbound => {
                let meta = msg.meta?;
                active.pin = valid_pin(&meta);
                if active.pin.is_none() {
                    return Some(self.cancel()?.error("无法核对验证码，传输已停止。"));
                }
                active.total = meta.total_bytes;
                Some(active.event("waiting"))
            }
            State::ReceivingFiles | State::SendingFiles | State::Finished => {
                if !active.consent || active.pin.is_none() {
                    return Some(self.cancel()?.error("尚未确认接收，传输已停止。"));
                }
                let meta = msg.meta?;
                active.done = meta.ack_bytes;
                if let Some(files) = meta.files {
                    active.files = files;
                }
                if state != State::Finished {
                    return Some(active.event("progress"));
                }
                let finished = self.active.take()?;
                if finished.done != finished.total {
                    return Some(finished.error("传输不完整，请重新发送。"));
                }
                let mut event = finished.event("finished");
                if direction == TransferType::Inbound && finished.kind != "files" {
                    let Some(text) = meta.text_payload else {
                        return Some(finished.error("未收到文本，请重新发送。"));
                    };
                    event["text"] = json!(text);
                }
                Some(event)
            }
            State::Rejected => Some(self.active.take()?.event("rejected")),
            State::Cancelled => Some(self.active.take()?.event("cancelled")),
            State::Disconnected => Some(
                self.active
                    .take()?
                    .error("连接中断，请检查双方网络后重试。"),
            ),
            _ => None,
        }
    }
}

const IDLE_TIMEOUT: Duration = Duration::from_secs(90);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expired_offer_rejects_even_if_accept_arrives_before_timer_tick() {
        for op in ["accept", "expire", "quit"] {
            let (tx, _rx) = mpsc::channel(1);
            let (actions, mut rx) = broadcast::channel(4);
            let mut bridge = Bridge::new(tx, actions);
            let meta = TransferMetadata {
                pin_code: Some("1234".into()),
                files: Some(vec!["image.jpg".into()]),
                ..Default::default()
            };
            let mut transfer = Transfer::offer("incoming".into(), meta).unwrap();
            if op != "quit" {
                transfer.last_activity -= IDLE_TIMEOUT;
            }
            bridge.active = Some(transfer);
            match op {
                "accept" => {
                    bridge.command(Command::Accept {
                        id: "incoming".into(),
                    });
                }
                "expire" => assert_eq!(bridge.expire().unwrap()["type"], "error"),
                _ => {
                    bridge.command(Command::Quit);
                }
            }
            let action = rx.try_recv().unwrap();
            assert_eq!(action.id, "incoming");
            assert_eq!(action.action, Some(ChannelAction::RejectTransfer));
            assert!(bridge.active.is_none());
        }
    }
}

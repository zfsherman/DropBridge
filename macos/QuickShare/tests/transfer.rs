use std::fs;
use std::net::SocketAddr;
use std::path::Path;
use std::time::Duration;

use dropbridge_quick_share::{Bridge, Command};
use rqs_lib::channel::{ChannelAction, ChannelDirection, ChannelMessage, TransferType};
use rqs_lib::{EndpointInfo, State, TextPayloadType, TransferMetadata, Visibility, RQS};
use serde_json::{json, Value};
use tokio::sync::{broadcast, mpsc};
use tokio::time::timeout;

fn endpoint(addr: SocketAddr) -> EndpointInfo {
    EndpointInfo {
        id: addr.to_string(),
        name: Some("测试手机".into()),
        ip: Some(addr.ip().to_string()),
        port: Some(addr.port().to_string()),
        present: Some(true),
        ..Default::default()
    }
}

struct LocalPeer {
    service: RQS,
    addr: SocketAddr,
    bridge: Bridge,
    events: broadcast::Receiver<ChannelMessage>,
}

impl LocalPeer {
    async fn new(directory: &Path) -> Self {
        let mut service = RQS::new(Visibility::Invisible, None, Some(directory.to_owned()));
        let events = service.message_sender.subscribe();
        let (tx, addr) = service.run_loopback().await.unwrap();
        let bridge = Bridge::new(tx, service.message_sender.clone());
        Self {
            service,
            addr,
            bridge,
            events,
        }
    }

    fn command(&mut self, json: Value) -> Option<Value> {
        self.bridge.command(serde_json::from_value(json).unwrap())
    }

    async fn next(&mut self, expected: &str) -> Value {
        timeout(Duration::from_secs(10), async {
            loop {
                if let Some(event) = self.bridge.message(self.events.recv().await.unwrap()) {
                    if event["type"] == "progress" && matches!(expected, "finished" | "error") {
                        assert!(
                            event["done"].as_u64().unwrap() <= event["total"].as_u64().unwrap()
                        );
                        continue;
                    }
                    assert_eq!(event["type"], expected, "unexpected event {event}");
                    return event;
                }
            }
        })
        .await
        .unwrap_or_else(|_| panic!("no {expected} event"))
    }
}

// No discovery service, LAN connection, real user file, or clipboard is used.
#[tokio::test]
async fn loopback_requires_consent_and_transfers_all_selected_files() {
    let source = tempfile::tempdir().unwrap();
    let target = tempfile::tempdir().unwrap();
    let file = source.path().join("测试 image.dat");
    let empty = source.path().join("empty.txt");
    let bytes = vec![17u8; 512 * 1024 + 29];
    fs::write(&file, &bytes).unwrap();
    fs::write(&empty, b"").unwrap();

    let mut sender = LocalPeer::new(target.path()).await;
    let mut receiver = LocalPeer::new(target.path()).await;
    let peers = sender.bridge.endpoint(endpoint(receiver.addr)).unwrap();
    assert!(!peers.to_string().contains("127.0.0.1"));
    let peer = &peers["peers"][0]["id"];
    let send = |id| json!({"op":"send","id":id,"peer":peer,"files":[file,empty]});

    for operation in ["reject", "cancel", "accept"] {
        assert!(sender.command(send(operation)).is_none());
        let waiting = sender.next("waiting").await;
        let offer = receiver.next("offer").await;
        assert_eq!(waiting["id"], operation);
        assert_eq!(waiting["pin"].as_str().unwrap().len(), 4);
        assert_eq!(waiting["pin"], offer["pin"]);
        assert_eq!(waiting["total"], bytes.len());
        assert_eq!(offer["files"], json!(["测试 image.dat", "empty.txt"]));
        assert_eq!(waiting["files"], offer["files"]);
        assert!(!waiting
            .to_string()
            .contains(source.path().to_str().unwrap()));
        assert_eq!(fs::read_dir(target.path()).unwrap().count(), 0);
        let id = &offer["id"];
        assert!(receiver
            .command(json!({"op":"accept","id":"stale-id"}))
            .is_none());

        match operation {
            "reject" => {
                let rejected = receiver.command(json!({"op":"reject","id":id})).unwrap();
                assert_eq!(rejected["type"], "rejected");
                assert!(receiver.command(json!({"op":"accept","id":id})).is_none());
                sender.next("rejected").await;
            }
            "cancel" => {
                let cancelled = sender
                    .command(json!({"op":"cancel","id":operation}))
                    .unwrap();
                assert_eq!(cancelled["type"], "cancelled");
                receiver.next("error").await;
            }
            _ => {
                assert!(receiver.command(json!({"op":"accept","id":id})).is_none());
                assert!(receiver.command(json!({"op":"accept","id":id})).is_none());
                sender.next("progress").await;
                receiver.next("progress").await;
                let finished = sender.next("finished").await;
                assert_eq!(finished["done"], bytes.len());
                let result = receiver.next("finished").await;
                assert_eq!(result["done"], bytes.len());
                assert_eq!(
                    fs::read(target.path().join("测试 image.dat")).unwrap(),
                    bytes
                );
                assert_eq!(
                    fs::metadata(target.path().join("empty.txt")).unwrap().len(),
                    0
                );
            }
        }
    }
    // Stop the receiver in the middle of a larger transfer. The service must
    // close its socket and remove uncommitted partial files before returning.
    let large = source.path().join("unfinished.bin");
    fs::File::create(&large)
        .unwrap()
        .set_len(32 * 1024 * 1024)
        .unwrap();
    assert!(sender
        .command(json!({
            "op": "send", "id":"interrupted", "peer":peer, "files":[large]
        }))
        .is_none());
    sender.next("waiting").await;
    let offer = receiver.next("offer").await;
    receiver.command(json!({"op":"accept", "id":offer["id"]}));
    sender.next("progress").await;
    receiver.next("progress").await;
    let partial = receiver.next("progress").await;
    assert!(partial["done"].as_u64().unwrap() > 0);
    receiver.service.stop().await;
    assert_eq!(fs::read_dir(target.path()).unwrap().count(), 2);
    assert!(!target.path().join("unfinished.bin").exists());
    sender.next("error").await;
    assert!(sender.command(send("offline")).is_none());
    assert_eq!(sender.next("error").await["id"], "offline");
    let removal = EndpointInfo {
        id: receiver.addr.to_string(),
        ..Default::default()
    };
    assert_eq!(sender.bridge.endpoint(removal).unwrap()["peers"], json!([]));
    let missing = sender.command(send("missing")).unwrap();
    assert_eq!(missing["type"], "error");
    assert!(!missing
        .to_string()
        .contains(source.path().to_str().unwrap()));
    sender.service.stop().await;
}

fn incoming(id: &str, state: State, kind: TextPayloadType, pin: &str) -> ChannelMessage {
    ChannelMessage {
        id: id.into(),
        direction: ChannelDirection::LibToFront,
        rtype: Some(TransferType::Inbound),
        state: Some(state),
        meta: Some(TransferMetadata {
            pin_code: Some(pin.into()),
            text_type: Some(kind),
            text_description: Some("sensitive preview".into()),
            text_payload: Some("hello".into()),
            total_bytes: 5,
            ack_bytes: 5,
            ..Default::default()
        }),
        ..Default::default()
    }
}

#[test]
fn only_confirmed_inbound_text_may_reach_stdout() {
    let (tx, _rx) = mpsc::channel(1);
    let (actions, mut log) = broadcast::channel(8);
    let mut bridge = Bridge::new(tx, actions);
    let offer = |id, pin| incoming(id, State::WaitingForUserConsent, TextPayloadType::Text, pin);
    assert!(bridge.message(offer("bad", "123")).is_none());
    assert_eq!(
        log.try_recv().unwrap().action,
        Some(ChannelAction::RejectTransfer)
    );
    let prompt = bridge.message(offer("first", "0001")).unwrap();
    assert!(!prompt.to_string().contains("hello"));
    assert!(!prompt.to_string().contains("sensitive"));
    assert!(bridge.message(offer("busy", "0002")).is_none());
    assert_eq!(log.try_recv().unwrap().id, "busy");
    let out_of_order = bridge
        .message(incoming(
            "first",
            State::Finished,
            TextPayloadType::Text,
            "0001",
        ))
        .unwrap();
    assert_eq!(out_of_order["type"], "error");
    assert!(out_of_order.get("text").is_none());
    assert_eq!(
        log.try_recv().unwrap().action,
        Some(ChannelAction::RejectTransfer)
    );
    for kind in [TextPayloadType::Text, TextPayloadType::Url] {
        let msg = |s| incoming("next", s, kind.clone(), "1234");
        bridge.message(msg(State::WaitingForUserConsent)).unwrap();
        bridge.command(Command::Accept { id: "next".into() });
        assert_eq!(
            log.try_recv().unwrap().action,
            Some(ChannelAction::AcceptTransfer)
        );
        let progress = bridge.message(msg(State::ReceivingFiles)).unwrap();
        assert!(progress.get("text").is_none());
        let finished = bridge.message(msg(State::Finished)).unwrap();
        assert_eq!(finished["text"], "hello");
        assert!(!finished.to_string().contains("sensitive"));
    }
}

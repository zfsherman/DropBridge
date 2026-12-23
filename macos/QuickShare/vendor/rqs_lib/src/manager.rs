use std::time::Duration;

use serde::{Deserialize, Serialize};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{broadcast::Sender, mpsc::Receiver, oneshot};
use tokio::task::JoinSet;
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;

use crate::channel::{ChannelDirection, ChannelMessage, TransferType};
use crate::errors::AppError;
use crate::hdl::{InboundRequest, OutboundPayload, OutboundRequest, State};
use crate::utils::RemoteDeviceInfo;

#[derive(Debug, Deserialize, Serialize)]
pub struct SendInfo {
    pub id: String,
    pub name: String,
    pub addr: String,
    pub ob: OutboundPayload,
}

// Queue cancellation with the request, so even a cancel before connect() is observed.
pub type SendRequest = (SendInfo, oneshot::Receiver<()>);

pub struct TcpServer {
    endpoint_id: [u8; 4],
    tcp_listener: TcpListener,
    sender: Sender<ChannelMessage>,
    connect_receiver: Receiver<SendRequest>,
}

impl TcpServer {
    pub fn new(
        endpoint_id: [u8; 4],
        tcp_listener: TcpListener,
        sender: Sender<ChannelMessage>,
        connect_receiver: Receiver<SendRequest>,
    ) -> Result<Self, anyhow::Error> {
        Ok(Self {
            endpoint_id,
            tcp_listener,
            sender,
            connect_receiver,
        })
    }

    pub async fn run(&mut self, ctk: CancellationToken) -> Result<(), anyhow::Error> {
        let mut clients = JoinSet::new();
        loop {
            tokio::select! {
                _ = ctk.cancelled() => break,
                Some(_) = clients.join_next(), if !clients.is_empty() => (),
                Some((info, cancel)) = self.connect_receiver.recv() => {
                    let sender = self.sender.clone();
                    let endpoint_id = self.endpoint_id;
                    clients.spawn(async move {
                        let id = info.id.clone();
                        let state = tokio::select! {
                            biased;
                            Ok(()) = cancel => State::Cancelled,
                            result = Self::connect(endpoint_id, sender.clone(), info) => {
                                if result.is_ok() { return; }
                                State::Disconnected
                            }
                        };
                        notify(&sender, id, TransferType::Outbound, state);
                    });
                }
                incoming = self.tcp_listener.accept() => {
                    let (socket, _) = incoming?;
                    // Bound partially-open handshakes; discovery probes also use this port.
                    if clients.len() < 16 {
                        clients.spawn(Self::receive(socket, self.sender.clone()));
                    }
                }
            }
        }
        // Drop incomplete receive transactions before reporting that shutdown is done.
        clients.shutdown().await;
        Ok(())
    }

    async fn receive(socket: TcpStream, sender: Sender<ChannelMessage>) {
        let id = uuid::Uuid::new_v4().to_string();
        let mut request = InboundRequest::new(socket, id.clone(), sender.clone());
        loop {
            match timeout(Duration::from_secs(90), request.handle()).await {
                Ok(Ok(())) => continue,
                Ok(Err(e)) if e.is::<AppError>() => break,
                _ => {
                    if !matches!(
                        request.state.state,
                        State::Initial | State::Finished | State::Rejected | State::Cancelled
                    ) {
                        notify(&sender, id, TransferType::Inbound, State::Disconnected);
                    }
                    break;
                }
            }
        }
    }

    async fn connect(
        endpoint_id: [u8; 4],
        sender: Sender<ChannelMessage>,
        info: SendInfo,
    ) -> Result<(), anyhow::Error> {
        let socket = timeout(Duration::from_secs(10), TcpStream::connect(info.addr)).await??;
        let mut request = OutboundRequest::new(
            endpoint_id,
            socket,
            info.id,
            sender,
            info.ob,
            RemoteDeviceInfo {
                device_type: crate::DeviceType::Unknown,
                name: info.name,
            },
        );
        request.send_connection_request().await?;
        request.send_ukey2_client_init().await?;

        loop {
            match request.handle().await {
                Ok(()) if request.state.state == State::Finished => return Ok(()),
                Ok(()) => (),
                Err(e) if e.is::<AppError>() => return Ok(()),
                Err(e) => return Err(e),
            }
        }
    }
}

fn notify(sender: &Sender<ChannelMessage>, id: String, rtype: TransferType, state: State) {
    let _ = sender.send(ChannelMessage {
        id,
        direction: ChannelDirection::LibToFront,
        rtype: Some(rtype),
        state: Some(state),
        ..Default::default()
    });
}

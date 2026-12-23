use std::time::{Duration, Instant};

use anyhow::{anyhow, ensure};
use bytes::Bytes;
use hmac::{Hmac, Mac};
use libaes::{Cipher, AES_256_KEY_LEN};
use p256::ecdh::diffie_hellman;
use p256::elliptic_curve::sec1::ToEncodedPoint;
use prost::Message;
use rand::Rng;
use sha2::{Digest, Sha256, Sha512};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::broadcast::{Receiver, Sender};

use super::{InnerState, State};
use crate::channel::{ChannelAction, ChannelDirection, ChannelMessage};
use crate::hdl::info::TransferMetadata;
use crate::hdl::{TextPayloadInfo, TextPayloadType};
use crate::location_nearby_connections::payload_transfer_frame::{
    control_message::EventType, payload_header, PacketType, PayloadChunk, PayloadHeader,
};
use crate::location_nearby_connections::{KeepAliveFrame, OfflineFrame, PayloadTransferFrame};
use crate::securegcm::ukey2_alert::AlertType;
use crate::securegcm::{
    ukey2_message, DeviceToDeviceMessage, GcmMetadata, Type, Ukey2Alert, Ukey2ClientFinished,
    Ukey2ClientInit, Ukey2HandshakeCipher, Ukey2Message, Ukey2ServerInit,
};
use crate::securemessage::{
    EcP256PublicKey, EncScheme, GenericPublicKey, Header, HeaderAndBody, PublicKeyType,
    SecureMessage, SigScheme,
};
use crate::sharing_nearby::{paired_key_result_frame, text_metadata};
use crate::utils::{
    encode_point, gen_ecdsa_keypair, gen_random, get_download_dir, hkdf_extract_expand,
    to_four_digit_string, DeviceType, RemoteDeviceInfo,
};
use crate::{location_nearby_connections, sharing_nearby};

#[path = "storage.rs"]
mod storage;
use storage::IncomingFiles;

type HmacSha256 = Hmac<Sha256>;

const SANE_FRAME_LENGTH: i32 = 5 * 1024 * 1024;
const MAX_TEXT_BYTES: i64 = 1024 * 1024;
const MAX_BUFFERED_PAYLOADS: usize = 4;
const PROGRESS_INTERVAL: Duration = Duration::from_millis(100);
const SANITY_DURATION: Duration = Duration::from_micros(10);

// Older peers only populate the legacy status field, where 0 means OK.
#[allow(deprecated)]
fn connection_accepted(frame: &location_nearby_connections::ConnectionResponseFrame) -> bool {
    use location_nearby_connections::connection_response_frame::ResponseStatus;
    match frame.response {
        None | Some(0) => frame.status == Some(0),
        Some(status) => status == ResponseStatus::Accept as i32,
    }
}

#[derive(Debug)]
pub struct InboundRequest {
    socket: TcpStream,
    pub state: InnerState,
    sender: Sender<ChannelMessage>,
    receiver: Receiver<ChannelMessage>,
    incoming_files: Option<IncomingFiles>,
    last_file_progress: Option<Instant>,
}

impl InboundRequest {
    pub fn new(socket: TcpStream, id: String, sender: Sender<ChannelMessage>) -> Self {
        let receiver = sender.subscribe();

        Self {
            socket,
            state: InnerState {
                id,
                server_seq: 0,
                client_seq: 0,
                state: State::Initial,
                encryption_done: true,
                ..Default::default()
            },
            sender,
            receiver,
            incoming_files: None,
            last_file_progress: None,
        }
    }

    pub async fn handle(&mut self) -> Result<(), anyhow::Error> {
        let mut length_buf = [0u8; 4];
        self.read_with_actions(&mut length_buf).await?;
        self._handle(length_buf).await
    }

    // A cancelled read_exact may already have consumed bytes. Preserve partial
    // reads and honor cancellation while waiting for both prefix and body.
    async fn read_with_actions(&mut self, mut remaining: &mut [u8]) -> Result<(), anyhow::Error> {
        while !remaining.is_empty() {
            tokio::select! {
                biased;
                message = self.receiver.recv() => {
                    let message = message?;
                    if message.direction != ChannelDirection::FrontToLib || message.id != self.state.id {
                        continue;
                    }
                    match message.action {
                        Some(ChannelAction::AcceptTransfer) => self.accept_transfer().await?,
                        Some(ChannelAction::RejectTransfer) => {
                            self.update_state(|e| e.state = State::Rejected, true).await;
                            self.reject_transfer(Some(sharing_nearby::connection_response_frame::Status::Reject)).await?;
                            return Err(anyhow!(crate::errors::AppError::NotAnError));
                        }
                        Some(ChannelAction::CancelTransfer) => {
                            self.update_state(|e| e.state = State::Cancelled, true).await;
                            self.disconnection().await?;
                            return Err(anyhow!(crate::errors::AppError::NotAnError));
                        }
                        None => (),
                    }
                }
                count = self.socket.read(remaining) => {
                    let count = count?;
                    ensure!(count != 0, "Peer disconnected");
                    remaining = &mut remaining[count..];
                }
            }
        }
        Ok(())
    }

    pub async fn _handle(&mut self, length_buf: [u8; 4]) -> Result<(), anyhow::Error> {
        let msg_length = u32::from_be_bytes(length_buf) as usize;
        // Ensure the message length is not unreasonably big to avoid allocation attacks
        ensure!(
            (1..=SANE_FRAME_LENGTH as usize).contains(&msg_length),
            "Invalid frame length"
        );

        // Allocate buffer for the actual message and read it
        let mut frame_data = vec![0u8; msg_length];
        self.read_with_actions(&mut frame_data).await?;

        let current_state = &self.state;
        // Now determine what will be the request type based on current state
        match current_state.state {
            State::Initial => {
                debug!("Handling State::Initial frame");
                let frame = location_nearby_connections::OfflineFrame::decode(&*frame_data)?;
                let rdi = self.process_connection_request(&frame)?;
                info!("RemoteDeviceInfo: {:?}", &rdi);

                // Advance current state
                self.update_state(
                    |e: &mut InnerState| {
                        e.state = State::ReceivedConnectionRequest;
                        e.remote_device_info = Some(rdi);
                    },
                    false,
                )
                .await;
            }
            State::ReceivedConnectionRequest => {
                debug!("Handling State::ReceivedConnectionRequest frame");
                let msg = Ukey2Message::decode(&*frame_data)?;
                self.process_ukey2_client_init(&msg).await?;

                self.update_state(
                    |e: &mut InnerState| {
                        e.state = State::SentUkeyServerInit;
                        e.client_init_msg_data = Some(frame_data);
                    },
                    false,
                )
                .await;
            }
            State::SentUkeyServerInit => {
                debug!("Handling State::SentUkeyServerInit frame");
                let msg = Ukey2Message::decode(&*frame_data)?;
                self.process_ukey2_client_finish(&msg, &frame_data).await?;

                self.update_state(
                    |e: &mut InnerState| {
                        e.state = State::ReceivedUkeyClientFinish;
                    },
                    false,
                )
                .await;
            }
            State::ReceivedUkeyClientFinish => {
                debug!("Handling State::ReceivedUkeyClientFinish frame");
                let frame = location_nearby_connections::OfflineFrame::decode(&*frame_data)?;
                self.process_connection_response(&frame).await?;

                self.update_state(
                    |e: &mut InnerState| {
                        e.state = State::SentConnectionResponse;
                    },
                    false,
                )
                .await;
            }
            _ => {
                debug!("Handling SecureMessage frame");
                let smsg = SecureMessage::decode(&*frame_data)?;
                self.decrypt_and_process_secure_message(&smsg).await?;
            }
        }

        Ok(())
    }

    fn process_connection_request(
        &self,
        frame: &location_nearby_connections::OfflineFrame,
    ) -> Result<RemoteDeviceInfo, anyhow::Error> {
        let v1_frame = frame
            .v1
            .as_ref()
            .ok_or_else(|| anyhow!("Missing required fields"))?;

        if v1_frame.r#type() != location_nearby_connections::v1_frame::FrameType::ConnectionRequest
        {
            return Err(anyhow!(format!(
                "Unexpected frame type: {:?}",
                v1_frame.r#type()
            )));
        }

        let connection_request = v1_frame
            .connection_request
            .as_ref()
            .ok_or_else(|| anyhow!("Missing required fields"))?;

        let endpoint_info = connection_request
            .endpoint_info
            .as_ref()
            .ok_or_else(|| anyhow!("Missing endpoint info"))?;

        // Check if endpoint info length is greater than 17
        if endpoint_info.len() <= 17 {
            return Err(anyhow!("Endpoint info too short"));
        }

        let device_name_length = endpoint_info[17] as usize;
        // Validate length including device name
        if endpoint_info.len() < device_name_length + 18 {
            return Err(anyhow!(
                "Endpoint info too short to contain the device name"
            ));
        }

        // Extract and validate device name based on length
        let device_name = std::str::from_utf8(&endpoint_info[18..(18 + device_name_length)])
            .map_err(|_| anyhow!("Device name is not valid UTF-8"))?;

        // Parsing the device type
        let raw_device_type = (endpoint_info[0] & 7) >> 1_usize;

        Ok(RemoteDeviceInfo {
            name: device_name.to_string(),
            device_type: DeviceType::from_raw_value(raw_device_type),
        })
    }

    async fn process_ukey2_client_init(&mut self, msg: &Ukey2Message) -> Result<(), anyhow::Error> {
        if msg.message_type() != ukey2_message::Type::ClientInit {
            self.send_ukey2_alert(AlertType::BadMessageType).await?;
            return Err(anyhow!(
                "UKey2: message_type({:?}) != ClientInit",
                msg.message_type
            ));
        }

        let client_init = match Ukey2ClientInit::decode(msg.message_data()) {
            Ok(uk2ci) => uk2ci,
            Err(e) => {
                self.send_ukey2_alert(AlertType::BadMessageData).await?;
                return Err(anyhow!("UKey2: Ukey2ClientInit::decode: {}", e));
            }
        };

        if client_init.version() != 1 {
            self.send_ukey2_alert(AlertType::BadVersion).await?;
            return Err(anyhow!("UKey2: client_init.version != 1"));
        }

        if client_init.random().len() != 32 {
            self.send_ukey2_alert(AlertType::BadRandom).await?;
            return Err(anyhow!("UKey2: client_init.random.len != 32"));
        }

        // Searching for preferred cipher commitment
        let mut found = false;
        for commitment in &client_init.cipher_commitments {
            trace!("CipherCommitment: {:?}", commitment.handshake_cipher());
            if Ukey2HandshakeCipher::P256Sha512 == commitment.handshake_cipher() {
                found = true;
                self.update_state(
                    |e| {
                        e.cipher_commitment = Some(commitment.clone());
                    },
                    false,
                )
                .await;
                break;
            }
        }

        if !found {
            self.send_ukey2_alert(AlertType::BadHandshakeCipher).await?;
            return Err(anyhow!("UKey2: badHandshakeCipher"));
        }

        if client_init.next_protocol() != "AES_256_CBC-HMAC_SHA256" {
            self.send_ukey2_alert(AlertType::BadNextProtocol).await?;
            return Err(anyhow!(
                "UKey2: badNextProtocol: {}",
                client_init.next_protocol()
            ));
        }

        let (secret_key, public_key) = gen_ecdsa_keypair();

        let encoded_point = public_key.to_encoded_point(false);
        let x = encoded_point.x().unwrap();
        let y = encoded_point.y().unwrap();

        let pkey = GenericPublicKey {
            r#type: PublicKeyType::EcP256.into(),
            ec_p256_public_key: Some(EcP256PublicKey {
                x: encode_point(Bytes::from(x.to_vec()))?,
                y: encode_point(Bytes::from(y.to_vec()))?,
            }),
            ..Default::default()
        };

        let server_init = Ukey2ServerInit {
            version: Some(1),
            random: Some(rand::rng().random::<[u8; 32]>().to_vec()),
            handshake_cipher: Some(Ukey2HandshakeCipher::P256Sha512.into()),
            public_key: Some(pkey.encode_to_vec()),
        };

        let server_init_msg = Ukey2Message {
            message_type: Some(ukey2_message::Type::ServerInit.into()),
            message_data: Some(server_init.encode_to_vec()),
        };

        let server_init_data = server_init_msg.encode_to_vec();
        self.update_state(
            |e| {
                e.private_key = Some(secret_key);
                e.public_key = Some(public_key);
                e.server_init_data = Some(server_init_data.clone());
            },
            false,
        )
        .await;

        self.send_frame(server_init_data).await?;

        Ok(())
    }

    async fn process_ukey2_client_finish(
        &mut self,
        msg: &Ukey2Message,
        frame_data: &Vec<u8>,
    ) -> Result<(), anyhow::Error> {
        if msg.message_type() != ukey2_message::Type::ClientFinish {
            self.send_ukey2_alert(AlertType::BadMessageType).await?;
            return Err(anyhow!(
                "UKey2: message_type({:?}) != ClientFinish",
                msg.message_type
            ));
        }

        let sha512 = Sha512::digest(frame_data);
        if self.state.cipher_commitment.as_ref().unwrap().commitment() != &sha512[..] {
            error!("cipher_commitment isn't equals to sha512(frame_data)");
            return Err(anyhow!("UKey2: cipher_commitment != sha512"));
        }

        let client_finish = match Ukey2ClientFinished::decode(msg.message_data()) {
            Ok(uk2cf) => uk2cf,
            Err(e) => {
                return Err(anyhow!("UKey2: Ukey2ClientFinished::decode: {}", e));
            }
        };

        if client_finish.public_key.is_none() {
            return Err(anyhow!("UKey2: client_finish.public_key None"));
        }

        let client_public_key = match GenericPublicKey::decode(client_finish.public_key()) {
            Ok(cpk) => cpk,
            Err(e) => {
                return Err(anyhow!("UKey2: GenericPublicKey::decode: {}", e));
            }
        };

        self.finalize_key_exchange(client_public_key).await?;

        Ok(())
    }

    async fn process_connection_response(
        &mut self,
        frame: &location_nearby_connections::OfflineFrame,
    ) -> Result<(), anyhow::Error> {
        let v1_frame = frame
            .v1
            .as_ref()
            .ok_or_else(|| anyhow!("Missing required fields"))?;

        if v1_frame.r#type() != location_nearby_connections::v1_frame::FrameType::ConnectionResponse
        {
            return Err(anyhow!(format!(
                "Unexpected frame type: {:?}",
                v1_frame.r#type()
            )));
        }

        let response = v1_frame
            .connection_response
            .as_ref()
            .ok_or_else(|| anyhow!("Missing connection response"))?;
        ensure!(connection_accepted(response), "Connection not accepted");

        let response = location_nearby_connections::OfflineFrame {
			version: Some(location_nearby_connections::offline_frame::Version::V1.into()),
			v1: Some(location_nearby_connections::V1Frame {
				r#type: Some(location_nearby_connections::v1_frame::FrameType::ConnectionResponse.into()),
				connection_response: Some(location_nearby_connections::ConnectionResponseFrame {
					response: Some(location_nearby_connections::connection_response_frame::ResponseStatus::Accept.into()),
					os_info: Some(location_nearby_connections::OsInfo {
						r#type: Some(location_nearby_connections::os_info::OsType::Apple.into())
					}),
					..Default::default()
				}),
				..Default::default()
			})
		};

        self.send_frame(response.encode_to_vec()).await?;

        let paired_encryption = sharing_nearby::Frame {
            version: Some(sharing_nearby::frame::Version::V1.into()),
            v1: Some(sharing_nearby::V1Frame {
                r#type: Some(sharing_nearby::v1_frame::FrameType::PairedKeyEncryption.into()),
                paired_key_encryption: Some(sharing_nearby::PairedKeyEncryptionFrame {
                    secret_id_hash: Some(gen_random(6)),
                    signed_data: Some(gen_random(72)),
                    ..Default::default()
                }),
                ..Default::default()
            }),
        };

        self.send_encrypted_frame(&paired_encryption).await?;

        Ok(())
    }

    async fn decrypt_and_process_secure_message(
        &mut self,
        smsg: &SecureMessage,
    ) -> Result<(), anyhow::Error> {
        let mut hmac = HmacSha256::new_from_slice(self.state.recv_hmac_key.as_ref().unwrap())?;
        hmac.update(&smsg.header_and_body);
        if hmac.finalize().into_bytes()[..] != smsg.signature[..] {
            return Err(anyhow!("hmac!=signature"));
        }

        let header_and_body = HeaderAndBody::decode(&*smsg.header_and_body)?;

        let msg_data = header_and_body.body;
        let key = self.state.decrypt_key.as_ref().unwrap();

        let mut cipher = Cipher::new_256(key[..AES_256_KEY_LEN].try_into()?);
        cipher.set_auto_padding(true);
        let decrypted = cipher.cbc_decrypt(header_and_body.header.iv(), &msg_data);

        let d2d_msg = DeviceToDeviceMessage::decode(&*decrypted)?;

        let seq = self.get_client_seq_inc().await;
        if d2d_msg.sequence_number() != seq {
            return Err(anyhow!(
                "Error d2d_msg.sequence_number invalid ({} vs {})",
                d2d_msg.sequence_number(),
                seq
            ));
        }

        let offline = location_nearby_connections::OfflineFrame::decode(d2d_msg.message())?;
        let v1_frame = offline
            .v1
            .as_ref()
            .ok_or_else(|| anyhow!("Missing required fields"))?;
        self.receive_offline_frame(v1_frame).await
    }

    async fn receive_offline_frame(
        &mut self,
        frame: &location_nearby_connections::V1Frame,
    ) -> Result<(), anyhow::Error> {
        use location_nearby_connections::v1_frame::FrameType;
        match frame.r#type() {
            FrameType::PayloadTransfer => {
                let packet = frame
                    .payload_transfer
                    .as_ref()
                    .ok_or_else(|| anyhow!("Missing payload transfer"))?;
                if packet.packet_type() == PacketType::Control {
                    ensure!(
                        packet.payload_chunk.is_none(),
                        "Control packet contains data"
                    );
                    let control = packet
                        .control_message
                        .as_ref()
                        .ok_or_else(|| anyhow!("Missing payload control message"))?;
                    let state = match control.event() {
                        EventType::PayloadReceivedAck => return Ok(()),
                        EventType::PayloadCanceled => State::Cancelled,
                        EventType::PayloadError => State::Disconnected,
                        EventType::UnknownEventType => {
                            return Err(anyhow!("Unknown payload control event"))
                        }
                    };
                    self.update_state(|e| e.state = state, true).await;
                    return Err(anyhow!(crate::errors::AppError::NotAnError));
                }
                ensure!(
                    packet.packet_type() == PacketType::Data && packet.control_message.is_none(),
                    "Invalid payload packet"
                );
                let header = packet
                    .payload_header
                    .as_ref()
                    .ok_or_else(|| anyhow!("Missing payload header"))?;
                let chunk = packet
                    .payload_chunk
                    .as_ref()
                    .ok_or_else(|| anyhow!("Missing payload chunk"))?;
                match header.r#type() {
                    payload_header::PayloadType::Bytes => self.receive_bytes(header, chunk).await?,
                    payload_header::PayloadType::File => self.receive_file(header, chunk).await?,
                    _ => return Err(anyhow!("Unsupported payload type")),
                }
            }
            FrameType::KeepAlive => {
                if !frame.keep_alive.as_ref().is_some_and(|ping| ping.ack()) {
                    self.send_keepalive(true).await?;
                }
            }
            FrameType::Disconnection => return Err(anyhow!("Peer disconnected")),
            _ => {
                error!("Unhandled offline frame type: {:?}", frame.r#type());
            }
        }

        Ok(())
    }

    async fn receive_bytes(
        &mut self,
        header: &PayloadHeader,
        chunk: &PayloadChunk,
    ) -> Result<(), anyhow::Error> {
        let id = header
            .id
            .ok_or_else(|| anyhow!("Missing byte payload ID"))?;
        let total = header
            .total_size
            .ok_or_else(|| anyhow!("Missing byte payload size"))?;
        let is_text = self
            .state
            .text_payload
            .as_ref()
            .is_some_and(|t| t.get_i64_value() == id);
        if is_text {
            ensure!(
                self.state.state == State::ReceivingFiles,
                "Unconfirmed text"
            );
            ensure!(
                self.state
                    .transfer_metadata
                    .as_ref()
                    .is_some_and(|m| m.total_bytes == total as u64),
                "Text size differs from offer"
            );
        }
        ensure!(
            (0..=i64::from(SANE_FRAME_LENGTH)).contains(&total),
            "Invalid byte payload size"
        );
        let buffers = &mut self.state.payload_buffers;
        ensure!(
            buffers.contains_key(&id) || buffers.len() < MAX_BUFFERED_PAYLOADS,
            "Too many pending payloads"
        );
        let buffer = buffers.entry(id).or_default();
        ensure!(
            chunk.offset() == buffer.len() as i64,
            "Invalid byte payload offset"
        );
        ensure!(
            buffer.len() + chunk.body().len() <= total as usize,
            "Oversized byte payload"
        );
        buffer.extend_from_slice(chunk.body());
        if chunk.flags() & 1 == 0 {
            return Ok(());
        }
        ensure!(buffer.len() == total as usize, "Incomplete byte payload");
        let buffer = buffers
            .remove(&id)
            .ok_or_else(|| anyhow!("Missing byte payload"))?;
        if is_text {
            let meta = self
                .state
                .transfer_metadata
                .as_mut()
                .ok_or_else(|| anyhow!("Missing text offer"))?;
            meta.text_payload = Some(String::from_utf8(buffer)?);
            meta.ack_bytes = meta.total_bytes;
            self.finish_transfer().await
        } else {
            self.process_transfer_setup(&sharing_nearby::Frame::decode(buffer.as_slice())?)
                .await
        }
    }

    async fn receive_file(
        &mut self,
        header: &PayloadHeader,
        chunk: &PayloadChunk,
    ) -> Result<(), anyhow::Error> {
        ensure!(
            self.state.state == State::ReceivingFiles,
            "Unconfirmed file"
        );
        let files = self
            .incoming_files
            .as_mut()
            .ok_or_else(|| anyhow!("Missing file offer"))?;
        let meta = self
            .state
            .transfer_metadata
            .as_mut()
            .ok_or_else(|| anyhow!("Missing file metadata"))?;
        let saved = files.receive(header, chunk)?;
        meta.ack_bytes += chunk.body().len() as u64;
        if let Some(names) = saved {
            ensure!(
                meta.ack_bytes == meta.total_bytes,
                "Incomplete file transfer"
            );
            meta.files = Some(names);
            self.finish_transfer().await
        } else {
            // Progress shares the broadcast queue with consent and cancellation.
            if !chunk.body().is_empty()
                && self
                    .last_file_progress
                    .is_none_or(|last| last.elapsed() >= PROGRESS_INTERVAL)
            {
                self.last_file_progress = Some(Instant::now());
                self.update_state(|_| {}, true).await;
            }
            Ok(())
        }
    }

    async fn finish_transfer(&mut self) -> Result<(), anyhow::Error> {
        self.update_state(|e| e.state = State::Finished, true).await;
        self.disconnection().await?;
        Err(anyhow!(crate::errors::AppError::NotAnError))
    }

    async fn process_transfer_setup(
        &mut self,
        frame: &sharing_nearby::Frame,
    ) -> Result<(), anyhow::Error> {
        let v1_frame = frame
            .v1
            .as_ref()
            .ok_or_else(|| anyhow!("Missing required fields"))?;

        if v1_frame.r#type() == sharing_nearby::v1_frame::FrameType::Cancel {
            info!("Transfer canceled");
            self.update_state(
                |e| {
                    e.state = State::Cancelled;
                },
                true,
            )
            .await;
            self.disconnection().await?;
            return Err(anyhow!(crate::errors::AppError::NotAnError));
        }

        match self.state.state {
            State::SentConnectionResponse => {
                debug!("Processing State::SentConnectionResponse");
                self.process_paired_key_encryption_frame(v1_frame).await?;
                self.update_state(
                    |e| {
                        e.state = State::SentPairedKeyResult;
                    },
                    false,
                )
                .await;
            }
            State::SentPairedKeyResult => {
                debug!("Processing State::SentPairedKeyResult");
                self.process_paired_key_result(v1_frame).await?;
                self.update_state(
                    |e| {
                        e.state = State::ReceivedPairedKeyResult;
                    },
                    false,
                )
                .await;
            }
            State::ReceivedPairedKeyResult => {
                debug!("Processing State::ReceivedPairedKeyResult");
                self.process_introduction(v1_frame).await?;
            }
            _ => {
                info!(
                    "Unhandled connection state in process_transfer_setup: {:?}",
                    self.state.state
                );
            }
        }

        Ok(())
    }

    async fn process_paired_key_encryption_frame(
        &mut self,
        v1_frame: &sharing_nearby::V1Frame,
    ) -> Result<(), anyhow::Error> {
        if v1_frame.paired_key_encryption.is_none() {
            return Err(anyhow!("Missing required fields"));
        }

        let paired_result = sharing_nearby::Frame {
            version: Some(sharing_nearby::frame::Version::V1.into()),
            v1: Some(sharing_nearby::V1Frame {
                r#type: Some(sharing_nearby::v1_frame::FrameType::PairedKeyResult.into()),
                paired_key_result: Some(sharing_nearby::PairedKeyResultFrame {
                    status: Some(paired_key_result_frame::Status::Unable.into()),
                }),
                ..Default::default()
            }),
        };

        self.send_encrypted_frame(&paired_result).await?;

        Ok(())
    }

    async fn process_paired_key_result(
        &self,
        v1_frame: &sharing_nearby::V1Frame,
    ) -> Result<(), anyhow::Error> {
        if v1_frame.paired_key_result.is_none() {
            return Err(anyhow!("Missing required fields"));
        }

        Ok(())
    }

    async fn process_introduction(
        &mut self,
        v1_frame: &sharing_nearby::V1Frame,
    ) -> Result<(), anyhow::Error> {
        let introduction = v1_frame
            .introduction
            .as_ref()
            .ok_or_else(|| anyhow!("Missing required fields"))?;

        let mut metadata = TransferMetadata {
            id: self.state.id.clone(),
            source: self.state.remote_device_info.clone(),
            pin_code: self.state.pin_code.clone(),
            ..Default::default()
        };
        match (
            introduction.file_metadata.as_slice(),
            introduction.text_metadata.as_slice(),
            introduction.wifi_credentials_metadata.as_slice(),
        ) {
            (files, [], []) if !files.is_empty() => {
                let dir = get_download_dir();
                let pending = IncomingFiles::new(&dir, files)?;
                metadata.destination = Some(
                    dir.into_os_string()
                        .into_string()
                        .map_err(|_| anyhow!("Invalid destination"))?,
                );
                metadata.total_bytes = pending.total_bytes();
                metadata.files = Some(files.iter().map(|f| f.name().to_owned()).collect());
                self.incoming_files = Some(pending);
            }
            ([], [text], []) => {
                let id = text
                    .payload_id
                    .ok_or_else(|| anyhow!("Missing text payload ID"))?;
                let size = text.size.ok_or_else(|| anyhow!("Missing text size"))?;
                ensure!((0..=MAX_TEXT_BYTES).contains(&size), "Invalid text size");
                ensure!(
                    !self.state.payload_buffers.contains_key(&id),
                    "Unconfirmed text"
                );
                let (payload, kind) = match text.r#type() {
                    text_metadata::Type::Url => (TextPayloadInfo::Url(id), TextPayloadType::Url),
                    text_metadata::Type::PhoneNumber
                    | text_metadata::Type::Address
                    | text_metadata::Type::Text => {
                        (TextPayloadInfo::Text(id), TextPayloadType::Text)
                    }
                    text_metadata::Type::Unknown => return self.reject_unsupported().await,
                };
                self.state.text_payload = Some(payload);
                metadata.text_type = Some(kind);
                metadata.text_description = text.text_title.clone();
                metadata.total_bytes = size as u64;
            }
            _ => return self.reject_unsupported().await,
        }

        self.update_state(
            |e| {
                e.state = State::WaitingForUserConsent;
                e.transfer_metadata = Some(metadata);
            },
            true,
        )
        .await;
        Ok(())
    }

    async fn reject_unsupported(&mut self) -> Result<(), anyhow::Error> {
        self.reject_transfer(Some(
            sharing_nearby::connection_response_frame::Status::UnsupportedAttachmentType,
        ))
        .await?;
        Err(anyhow!(crate::errors::AppError::NotAnError))
    }

    async fn disconnection(&mut self) -> Result<(), anyhow::Error> {
        let frame = location_nearby_connections::OfflineFrame {
            version: Some(location_nearby_connections::offline_frame::Version::V1.into()),
            v1: Some(location_nearby_connections::V1Frame {
                r#type: Some(
                    location_nearby_connections::v1_frame::FrameType::Disconnection.into(),
                ),
                disconnection: Some(location_nearby_connections::DisconnectionFrame {
                    ..Default::default()
                }),
                ..Default::default()
            }),
        };

        if self.state.encryption_done {
            self.encrypt_and_send(&frame).await
        } else {
            self.send_frame(frame.encode_to_vec()).await
        }
    }

    async fn accept_transfer(&mut self) -> Result<(), anyhow::Error> {
        if self.state.state != State::WaitingForUserConsent
            || self.state.transfer_metadata.is_none()
        {
            return Ok(());
        }

        let frame = sharing_nearby::Frame {
            version: Some(sharing_nearby::frame::Version::V1.into()),
            v1: Some(sharing_nearby::V1Frame {
                r#type: Some(sharing_nearby::v1_frame::FrameType::Response.into()),
                connection_response: Some(sharing_nearby::ConnectionResponseFrame {
                    status: Some(sharing_nearby::connection_response_frame::Status::Accept.into()),
                }),
                ..Default::default()
            }),
        };

        self.send_encrypted_frame(&frame).await?;

        self.update_state(
            |e| {
                e.state = State::ReceivingFiles;
            },
            true,
        )
        .await;

        Ok(())
    }

    async fn reject_transfer(
        &mut self,
        reason: Option<sharing_nearby::connection_response_frame::Status>,
    ) -> Result<(), anyhow::Error> {
        let sreason = if let Some(r) = reason {
            r
        } else {
            sharing_nearby::connection_response_frame::Status::Reject
        };

        let frame = sharing_nearby::Frame {
            version: Some(sharing_nearby::frame::Version::V1.into()),
            v1: Some(sharing_nearby::V1Frame {
                r#type: Some(sharing_nearby::v1_frame::FrameType::Response.into()),
                connection_response: Some(sharing_nearby::ConnectionResponseFrame {
                    status: Some(sreason.into()),
                }),
                ..Default::default()
            }),
        };

        self.send_encrypted_frame(&frame).await?;

        Ok(())
    }

    async fn finalize_key_exchange(
        &mut self,
        raw_peer_key: GenericPublicKey,
    ) -> Result<(), anyhow::Error> {
        let peer_p256_key = raw_peer_key
            .ec_p256_public_key
            .ok_or_else(|| anyhow!("Missing required fields"))?;

        let peer_key = crate::utils::decode_point(&peer_p256_key.x, &peer_p256_key.y)?;
        let priv_key = self.state.private_key.as_ref().unwrap();

        let dhs = diffie_hellman(priv_key.to_nonzero_scalar(), peer_key.as_affine());
        let derived_secret = Sha256::digest(dhs.raw_secret_bytes());

        let mut ukey_info: Vec<u8> = vec![];
        ukey_info.extend_from_slice(self.state.client_init_msg_data.as_ref().unwrap());
        ukey_info.extend_from_slice(self.state.server_init_data.as_ref().unwrap());

        let auth_label = "UKEY2 v1 auth".as_bytes();
        let next_label = "UKEY2 v1 next".as_bytes();

        let auth_string = hkdf_extract_expand(auth_label, &derived_secret, &ukey_info, 32)?;
        let next_secret = hkdf_extract_expand(next_label, &derived_secret, &ukey_info, 32)?;

        let salt_hex = "82AA55A0D397F88346CA1CEE8D3909B95F13FA7DEB1D4AB38376B8256DA85510";
        let salt =
            hex::decode(salt_hex).map_err(|e| anyhow!("Failed to decode salt_hex: {}", e))?;

        let d2d_client = hkdf_extract_expand(&salt, &next_secret, "client".as_bytes(), 32)?;
        let d2d_server = hkdf_extract_expand(&salt, &next_secret, "server".as_bytes(), 32)?;

        let key_salt_hex = "BF9D2A53C63616D75DB0A7165B91C1EF73E537F2427405FA23610A4BE657642E";
        let key_salt = hex::decode(key_salt_hex)
            .map_err(|e| anyhow!("Failed to decode key_salt_hex: {}", e))?;

        let client_key = hkdf_extract_expand(&key_salt, &d2d_client, "ENC:2".as_bytes(), 32)?;
        let client_hmac_key = hkdf_extract_expand(&key_salt, &d2d_client, "SIG:1".as_bytes(), 32)?;
        let server_key = hkdf_extract_expand(&key_salt, &d2d_server, "ENC:2".as_bytes(), 32)?;
        let server_hmac_key = hkdf_extract_expand(&key_salt, &d2d_server, "SIG:1".as_bytes(), 32)?;

        self.update_state(
            |e| {
                e.decrypt_key = Some(client_key);
                e.recv_hmac_key = Some(client_hmac_key);
                e.encrypt_key = Some(server_key);
                e.send_hmac_key = Some(server_hmac_key);
                e.pin_code = Some(to_four_digit_string(&auth_string));
                e.encryption_done = true;
            },
            false,
        )
        .await;

        info!("Pin code: {:?}", self.state.pin_code);

        Ok(())
    }

    async fn send_ukey2_alert(&mut self, atype: AlertType) -> Result<(), anyhow::Error> {
        let alert = Ukey2Alert {
            r#type: Some(atype.into()),
            error_message: None,
        };

        let data = Ukey2Message {
            message_type: Some(atype.into()),
            message_data: Some(alert.encode_to_vec()),
        };

        self.send_frame(data.encode_to_vec()).await
    }

    async fn send_encrypted_frame(
        &mut self,
        frame: &sharing_nearby::Frame,
    ) -> Result<(), anyhow::Error> {
        let frame_data = frame.encode_to_vec();
        let body_size = frame_data.len();

        let payload_header = PayloadHeader {
            id: Some(rand::rng().random_range(i64::MIN..i64::MAX)),
            r#type: Some(payload_header::PayloadType::Bytes.into()),
            total_size: Some(body_size as i64),
            is_sensitive: Some(false),
            ..Default::default()
        };

        let transfer = PayloadTransferFrame {
            packet_type: Some(PacketType::Data.into()),
            payload_chunk: Some(PayloadChunk {
                offset: Some(0),
                flags: Some(0),
                body: Some(frame_data),
            }),
            payload_header: Some(payload_header.clone()),
            ..Default::default()
        };

        let wrapper = location_nearby_connections::OfflineFrame {
            version: Some(location_nearby_connections::offline_frame::Version::V1.into()),
            v1: Some(location_nearby_connections::V1Frame {
                r#type: Some(
                    location_nearby_connections::v1_frame::FrameType::PayloadTransfer.into(),
                ),
                payload_transfer: Some(transfer),
                ..Default::default()
            }),
        };

        // Encrypt and send offline
        self.encrypt_and_send(&wrapper).await?;

        // Send lastChunk
        let transfer = PayloadTransferFrame {
            packet_type: Some(PacketType::Data.into()),
            payload_chunk: Some(PayloadChunk {
                offset: Some(body_size as i64),
                flags: Some(1), // lastChunk
                body: Some(vec![]),
            }),
            payload_header: Some(payload_header),
            ..Default::default()
        };

        let wrapper = location_nearby_connections::OfflineFrame {
            version: Some(location_nearby_connections::offline_frame::Version::V1.into()),
            v1: Some(location_nearby_connections::V1Frame {
                r#type: Some(
                    location_nearby_connections::v1_frame::FrameType::PayloadTransfer.into(),
                ),
                payload_transfer: Some(transfer),
                ..Default::default()
            }),
        };

        // Encrypt and send offline
        self.encrypt_and_send(&wrapper).await?;

        Ok(())
    }

    async fn encrypt_and_send(&mut self, frame: &OfflineFrame) -> Result<(), anyhow::Error> {
        let d2d_msg = DeviceToDeviceMessage {
            sequence_number: Some(self.get_server_seq_inc().await),
            message: Some(frame.encode_to_vec()),
        };

        let key = self.state.encrypt_key.as_ref().unwrap();
        let msg_data = d2d_msg.encode_to_vec();
        let iv = gen_random(16);

        let mut cipher = Cipher::new_256(&key[..AES_256_KEY_LEN].try_into().unwrap());
        cipher.set_auto_padding(true);
        let encrypted = cipher.cbc_encrypt(&iv, &msg_data);

        let hb = HeaderAndBody {
            body: encrypted,
            header: Header {
                encryption_scheme: EncScheme::Aes256Cbc.into(),
                signature_scheme: SigScheme::HmacSha256.into(),
                iv: Some(iv),
                public_metadata: Some(
                    GcmMetadata {
                        r#type: Type::DeviceToDeviceMessage.into(),
                        version: Some(1),
                    }
                    .encode_to_vec(),
                ),
                ..Default::default()
            },
        };

        let mut hmac = HmacSha256::new_from_slice(self.state.send_hmac_key.as_ref().unwrap())?;
        hmac.update(&hb.encode_to_vec());
        let result = hmac.finalize();

        let smsg = SecureMessage {
            header_and_body: hb.encode_to_vec(),
            signature: result.into_bytes().to_vec(),
        };

        self.send_frame(smsg.encode_to_vec()).await?;

        Ok(())
    }

    async fn send_keepalive(&mut self, ack: bool) -> Result<(), anyhow::Error> {
        let ack_frame = location_nearby_connections::OfflineFrame {
            version: Some(location_nearby_connections::offline_frame::Version::V1.into()),
            v1: Some(location_nearby_connections::V1Frame {
                r#type: Some(location_nearby_connections::v1_frame::FrameType::KeepAlive.into()),
                keep_alive: Some(KeepAliveFrame { ack: Some(ack) }),
                ..Default::default()
            }),
        };

        if self.state.encryption_done {
            self.encrypt_and_send(&ack_frame).await
        } else {
            self.send_frame(ack_frame.encode_to_vec()).await
        }
    }

    async fn send_frame(&mut self, data: Vec<u8>) -> Result<(), anyhow::Error> {
        let length = data.len();

        // Prepare length prefix in big-endian format
        let length_bytes = [
            (length >> 24) as u8,
            (length >> 16) as u8,
            (length >> 8) as u8,
            length as u8,
        ];

        let mut prefixed_length = Vec::with_capacity(length + 4);
        prefixed_length.extend_from_slice(&length_bytes);
        prefixed_length.extend_from_slice(&data);

        self.socket.write_all(&prefixed_length).await?;
        self.socket.flush().await?;

        Ok(())
    }

    async fn get_server_seq_inc(&mut self) -> i32 {
        self.update_state(
            |e| {
                e.server_seq += 1;
            },
            false,
        )
        .await;

        self.state.server_seq
    }

    async fn get_client_seq_inc(&mut self) -> i32 {
        self.update_state(
            |e| {
                e.client_seq += 1;
            },
            false,
        )
        .await;

        self.state.client_seq
    }

    async fn update_state<F>(&mut self, f: F, inform: bool)
    where
        F: FnOnce(&mut InnerState),
    {
        f(&mut self.state);
        if matches!(
            self.state.state,
            State::Cancelled | State::Rejected | State::Finished | State::Disconnected
        ) {
            self.incoming_files = None;
        }

        if !inform {
            return;
        }

        trace!("Sending msg into the channel");
        let _ = self.sender.send(ChannelMessage {
            id: self.state.id.clone(),
            direction: ChannelDirection::LibToFront,
            rtype: Some(crate::channel::TransferType::Inbound),
            state: Some(self.state.state.clone()),
            meta: self.state.transfer_metadata.clone(),
            ..Default::default()
        });
        // Add a small sleep timer to allow the Tokio runtime to have
        // some spare time to process channel's message. Otherwise it
        // get spammed by new requests. Currently set to 10 micro secs.
        tokio::time::sleep(SANITY_DURATION).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sharing_nearby::{FileMetadata, IntroductionFrame, TextMetadata, V1Frame};
    use tokio::net::TcpListener;

    async fn request() -> (InboundRequest, TcpStream) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let peer = TcpStream::connect(listener.local_addr().unwrap())
            .await
            .unwrap();
        let (socket, _) = listener.accept().await.unwrap();
        let (sender, _) = tokio::sync::broadcast::channel(8);
        (InboundRequest::new(socket, "test".into(), sender), peer)
    }

    #[test]
    #[allow(deprecated)]
    fn connection_acceptance_must_be_explicit() {
        use location_nearby_connections::connection_response_frame::ResponseStatus;
        let mut response = location_nearby_connections::ConnectionResponseFrame::default();
        assert!(!connection_accepted(&response));
        response.status = Some(0);
        assert!(connection_accepted(&response));
        response.response = Some(ResponseStatus::UnknownResponseStatus.into());
        assert!(connection_accepted(&response));
        response.response = Some(ResponseStatus::Reject.into());
        assert!(!connection_accepted(&response));
        response.status = None;
        response.response = Some(ResponseStatus::Accept.into());
        assert!(connection_accepted(&response));
    }

    #[tokio::test]
    async fn control_packets_do_not_require_a_chunk_and_keepalive_ack_needs_no_reply() {
        use location_nearby_connections::{
            payload_transfer_frame::ControlMessage, v1_frame::FrameType,
        };
        let control = |event: EventType| location_nearby_connections::V1Frame {
            r#type: Some(FrameType::PayloadTransfer.into()),
            payload_transfer: Some(PayloadTransferFrame {
                packet_type: Some(PacketType::Control.into()),
                control_message: Some(ControlMessage {
                    event: Some(event.into()),
                    ..Default::default()
                }),
                ..Default::default()
            }),
            ..Default::default()
        };
        let keepalive = location_nearby_connections::V1Frame {
            r#type: Some(FrameType::KeepAlive.into()),
            keep_alive: Some(KeepAliveFrame { ack: Some(true) }),
            ..Default::default()
        };
        for (event, state) in [
            (EventType::PayloadCanceled, State::Cancelled),
            (EventType::PayloadError, State::Disconnected),
        ] {
            let (mut request, _peer) = request().await;
            request.state.state = State::ReceivingFiles;
            request.receive_offline_frame(&keepalive).await.unwrap();
            request
                .receive_offline_frame(&control(EventType::PayloadReceivedAck))
                .await
                .unwrap();
            assert_eq!(request.state.state, State::ReceivingFiles);
            assert!(request
                .receive_offline_frame(&control(event))
                .await
                .is_err());
            assert_eq!(request.state.state, state);
            let response = request.receiver.try_recv().unwrap();
            assert_eq!(response.state, Some(state));
            assert!(request.receiver.try_recv().is_err());
        }
    }

    #[tokio::test]
    async fn unconfirmed_file_can_never_create_a_partial_file() {
        let (mut request, _peer) = request().await;
        let dir = tempfile::tempdir().unwrap();
        let file = FileMetadata {
            name: Some("test.txt".into()),
            payload_id: Some(1),
            size: Some(2),
            ..Default::default()
        };
        request.incoming_files = Some(IncomingFiles::new(dir.path(), &[file]).unwrap());
        request.state.state = State::WaitingForUserConsent;
        request.state.transfer_metadata = Some(TransferMetadata {
            total_bytes: 2,
            ..Default::default()
        });
        let header = PayloadHeader {
            id: Some(1),
            total_size: Some(2),
            ..Default::default()
        };
        let chunk = PayloadChunk {
            body: Some(vec![1]),
            ..Default::default()
        };
        assert!(request.receive_file(&header, &chunk).await.is_err());
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 0);

        request.state.state = State::ReceivingFiles;
        request.receive_file(&header, &chunk).await.unwrap();
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
        request
            .update_state(|e| e.state = State::Cancelled, true)
            .await;
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 0);
    }

    #[tokio::test]
    async fn text_offer_declares_type_and_size_but_requires_consent_before_the_first_byte() {
        let (mut request, _peer) = request().await;
        let frame = V1Frame {
            introduction: Some(IntroductionFrame {
                text_metadata: vec![TextMetadata {
                    payload_id: Some(2),
                    size: Some(3),
                    r#type: Some(text_metadata::Type::Url.into()),
                    ..Default::default()
                }],
                ..Default::default()
            }),
            ..Default::default()
        };
        request.process_introduction(&frame).await.unwrap();
        let meta = request.state.transfer_metadata.as_ref().unwrap();
        assert!(matches!(meta.text_type, Some(TextPayloadType::Url)));
        assert_eq!(meta.total_bytes, 3);
        let header = PayloadHeader {
            id: Some(2),
            total_size: Some(3),
            ..Default::default()
        };
        let chunk = PayloadChunk {
            body: Some(vec![1]),
            ..Default::default()
        };
        assert!(request.receive_bytes(&header, &chunk).await.is_err());
        assert!(request.state.payload_buffers.is_empty());
    }

    #[tokio::test]
    async fn unrelated_channel_messages_preserve_partial_frame_prefix() {
        let (mut request, mut peer) = request().await;
        let sender = request.sender.clone();
        let mut prefix = [0u8; 4];
        let write = async {
            peer.write_all(&[1, 2]).await.unwrap();
            tokio::task::yield_now().await;
            sender.send(ChannelMessage::default()).unwrap();
            peer.write_all(&[3, 4]).await.unwrap();
            peer.shutdown().await.unwrap();
        };
        let (read, ()) = tokio::join!(request.read_with_actions(&mut prefix), write);
        read.unwrap();
        assert_eq!(prefix, [1, 2, 3, 4]);
    }
}

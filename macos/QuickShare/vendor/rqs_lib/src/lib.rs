#[macro_use]
extern crate log;

use std::path::PathBuf;
use std::sync::{Arc, Mutex, RwLock};

use anyhow::anyhow;
use channel::ChannelMessage;
use hdl::MDnsDiscovery;
use mdns_sd::ServiceDaemon;
use once_cell::sync::Lazy;
use rand::distr::Alphanumeric;
use rand::Rng;
use tokio::net::TcpListener;
use tokio::sync::{broadcast, mpsc, watch};
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

use crate::hdl::{new_lan_mdns_daemon, MDnsServer};
use crate::manager::TcpServer;

pub mod channel;
mod errors;
mod hdl;
mod manager;
mod offset_write;
mod utils;

pub use hdl::info::TransferMetadata;
pub use hdl::{EndpointInfo, OutboundPayload, State, TextPayloadType, Visibility};
pub use manager::{SendInfo, SendRequest};
pub use utils::DeviceType;

pub mod sharing_nearby {
    include!(concat!(env!("OUT_DIR"), "/sharing.nearby.rs"));
}

pub mod securemessage {
    include!(concat!(env!("OUT_DIR"), "/securemessage.rs"));
}

pub mod securegcm {
    include!(concat!(env!("OUT_DIR"), "/securegcm.rs"));
}

pub mod location_nearby_connections {
    include!(concat!(env!("OUT_DIR"), "/location.nearby.connections.rs"));
}

static CUSTOM_DOWNLOAD: Lazy<RwLock<Option<PathBuf>>> = Lazy::new(|| RwLock::new(None));

pub struct RQS {
    tracker: Option<TaskTracker>,
    ctoken: Option<CancellationToken>,
    // Discovery token is different than ctoken because he is on his own
    // - can be cancelled while the ctoken is still active
    discovery_ctk: Option<CancellationToken>,
    mdns_daemon: Option<ServiceDaemon>,

    // Used to trigger a change in the mDNS visibility
    pub visibility_sender: Arc<Mutex<watch::Sender<Visibility>>>,
    visibility_receiver: watch::Receiver<Visibility>,
    reannounce_sender: watch::Sender<u64>,
    reannounce_receiver: watch::Receiver<u64>,

    port_number: Option<u32>,

    pub message_sender: broadcast::Sender<ChannelMessage>,
}

impl Default for RQS {
    fn default() -> Self {
        Self::new(Visibility::Visible, None, None)
    }
}

impl RQS {
    pub fn new(
        visibility: Visibility,
        port_number: Option<u32>,
        download_path: Option<PathBuf>,
    ) -> Self {
        let mut guard = CUSTOM_DOWNLOAD.write().unwrap();
        *guard = download_path;

        let (message_sender, _) = broadcast::channel(50);

        // Define default visibility as per the args inside the new()
        let (visibility_sender, visibility_receiver) = watch::channel(Visibility::Invisible);
        let _ = visibility_sender.send(visibility);
        let (reannounce_sender, reannounce_receiver) = watch::channel(0u64);

        Self {
            tracker: None,
            ctoken: None,
            discovery_ctk: None,
            mdns_daemon: None,
            visibility_sender: Arc::new(Mutex::new(visibility_sender)),
            visibility_receiver,
            reannounce_sender,
            reannounce_receiver,
            port_number,
            message_sender,
        }
    }

    pub async fn run(&mut self) -> Result<mpsc::Sender<SendRequest>, anyhow::Error> {
        let port = u16::try_from(self.port_number.unwrap_or(0))?;
        let listener = TcpListener::bind(("0.0.0.0", port)).await?;
        self.run_listener(listener, true).await
    }

    /// Exercise the real transport locally without advertising or discovering devices.
    pub async fn run_loopback(
        &mut self,
    ) -> Result<(mpsc::Sender<SendRequest>, std::net::SocketAddr), anyhow::Error> {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
        let addr = listener.local_addr()?;
        Ok((self.run_listener(listener, false).await?, addr))
    }

    async fn run_listener(
        &mut self,
        tcp_listener: TcpListener,
        advertise: bool,
    ) -> Result<mpsc::Sender<SendRequest>, anyhow::Error> {
        let tracker = TaskTracker::new();
        // A closed tracker still accepts new tasks, and stop() can safely
        // wait for it if service construction fails partway through.
        tracker.close();
        let ctoken = CancellationToken::new();
        self.tracker = Some(tracker.clone());
        self.ctoken = Some(ctoken.clone());

        let endpoint_id: Vec<u8> = rand::rng()
            .sample_iter(Alphanumeric)
            .take(4)
            .map(u8::from)
            .collect();
        let binded_addr = tcp_listener.local_addr()?;
        info!("TcpListener on: {}", binded_addr);

        // MPSC for the TcpServer
        let send_channel = mpsc::channel(10);
        // Start TcpServer in own "task"
        let mut server = TcpServer::new(
            endpoint_id[..4].try_into()?,
            tcp_listener,
            self.message_sender.clone(),
            send_channel.1,
        )?;
        let ctk = ctoken.clone();
        tracker.spawn(async move {
            let _guard = ctk.clone().drop_guard();
            server.run(ctk).await
        });
        if !advertise {
            return Ok(send_channel.0);
        }

        // Create one shared mDNS daemon restricted to real LAN IPv4 interfaces.
        let daemon = new_lan_mdns_daemon()?;
        self.mdns_daemon = Some(daemon.clone());

        // Start MDnsServer in own "task"
        let mut mdns = MDnsServer::new(
            daemon,
            endpoint_id[..4].try_into()?,
            binded_addr.port(),
            self.visibility_sender.clone(),
            self.visibility_receiver.clone(),
            self.reannounce_receiver.clone(),
        )?;
        let ctk = ctoken.clone();
        tracker.spawn(async move {
            let _guard = ctk.clone().drop_guard();
            mdns.run(ctk).await
        });

        Ok(send_channel.0)
    }

    pub fn discovery(
        &mut self,
        sender: broadcast::Sender<EndpointInfo>,
    ) -> Result<(), anyhow::Error> {
        let tracker = self
            .tracker
            .as_ref()
            .ok_or_else(|| anyhow!("The service wasn't first started"))?;
        let daemon = match &self.mdns_daemon {
            Some(daemon) => daemon.clone(),
            None => {
                let daemon = new_lan_mdns_daemon()?;
                self.mdns_daemon = Some(daemon.clone());
                daemon
            }
        };

        let ctk = CancellationToken::new();
        self.discovery_ctk = Some(ctk.clone());

        let discovery = MDnsDiscovery::new(daemon, sender)?;
        tracker.spawn(async move { discovery.run(ctk.clone()).await });

        Ok(())
    }

    /// Trigger an immediate unsolicited mDNS re-announcement on active LAN interfaces.
    pub fn reannounce(&self) {
        self.reannounce_sender
            .send_modify(|seq| *seq = seq.wrapping_add(1));
    }

    /// TCP or advertisement stopped, including an unexpected task failure.
    pub async fn stopped(&self) {
        if let Some(token) = &self.ctoken {
            token.cancelled().await;
        }
    }

    pub fn stop_discovery(&mut self) {
        if let Some(discovert_ctk) = &self.discovery_ctk {
            discovert_ctk.cancel();
            self.discovery_ctk = None;
        }
    }

    pub fn change_visibility(&mut self, nv: Visibility) {
        self.visibility_sender
            .lock()
            .unwrap()
            .send_modify(|state| *state = nv);
    }

    pub async fn stop(&mut self) {
        self.stop_discovery();

        if let Some(ctoken) = &self.ctoken {
            ctoken.cancel();
        }

        if let Some(tracker) = &self.tracker {
            tracker.wait().await;
        }

        self.ctoken = None;
        self.tracker = None;
        self.mdns_daemon = None;
    }

    // Setting None here will resume the default settings
    pub fn set_download_path(&self, p: Option<PathBuf>) {
        debug!("Setting the download path to {:?}", p);
        let mut guard = CUSTOM_DOWNLOAD.write().unwrap();
        *guard = p;
    }
}

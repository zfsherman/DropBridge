use std::collections::HashMap;

use mdns_sd::{ResolvedService, ServiceDaemon, ServiceEvent};
use serde::{Deserialize, Serialize};
use tokio::sync::broadcast;
use tokio_util::sync::CancellationToken;

use crate::utils::{is_benchmarking_ipv4, is_not_self_ip, parse_mdns_endpoint_info};
use crate::DeviceType;

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct EndpointInfo {
    pub fullname: String,
    pub id: String,
    pub name: Option<String>,
    pub ip: Option<String>,
    pub port: Option<String>,
    pub rtype: Option<DeviceType>,
    pub present: Option<bool>,
}

pub struct MDnsDiscovery {
    daemon: ServiceDaemon,
    sender: broadcast::Sender<EndpointInfo>,
}

impl MDnsDiscovery {
    pub fn new(
        daemon: ServiceDaemon,
        sender: broadcast::Sender<EndpointInfo>,
    ) -> Result<Self, anyhow::Error> {
        Ok(Self { daemon, sender })
    }

    pub async fn run(self, ctk: CancellationToken) -> Result<(), anyhow::Error> {
        info!("MDnsDiscovery: service starting");

        let service_type = "_FC9F5ED42C8A._tcp.local.";
        let receiver = self.daemon.browse(service_type)?;

        // Map with fullname as key and EndpointInfo as value
        let mut cache: HashMap<String, EndpointInfo> = HashMap::new();

        loop {
            let event = tokio::select! {
                _ = ctk.cancelled() => break,
                result = receiver.recv_async() => result?,
            };
            match event {
                ServiceEvent::ServiceResolved(info) => {
                    let Some(peer) = endpoint(&info) else {
                        continue;
                    };
                    if let Some(old) = cache.insert(peer.fullname.clone(), peer.clone()) {
                        if old.id != peer.id {
                            let _ = self.sender.send(EndpointInfo {
                                present: Some(false),
                                ..old
                            });
                        }
                    }
                    let _ = self.sender.send(peer);
                }
                ServiceEvent::ServiceRemoved(_, fullname) => {
                    if let Some(old) = cache.remove(&fullname) {
                        let _ = self.sender.send(EndpointInfo {
                            present: Some(false),
                            ..old
                        });
                    }
                }
                _ => {}
            }
        }

        let _ = self.daemon.stop_browse(service_type);
        Ok(())
    }
}

// Discovery only decodes the advertisement. Connect after the user chooses a peer.
fn endpoint(info: &ResolvedService) -> Option<EndpointInfo> {
    let port = info.get_port();
    if port == 0 {
        return None;
    }
    let (kind, name) = parse_mdns_endpoint_info(info.get_property("n")?.val_str()).ok()?;
    let ip = info
        .get_addresses_v4()
        .into_iter()
        .filter(|ip| {
            !ip.is_loopback()
                && !ip.is_unspecified()
                && !ip.is_link_local()
                && !ip.is_multicast()
                && !ip.is_broadcast()
                && !is_benchmarking_ipv4(ip)
                && is_not_self_ip(ip)
        })
        .min()?;
    Some(EndpointInfo {
        fullname: info.get_fullname().to_owned(),
        id: format!("{ip}:{port}"),
        name: Some(name),
        ip: Some(ip.to_string()),
        port: Some(port.to_string()),
        rtype: Some(kind),
        present: Some(true),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::utils::gen_mdns_endpoint_info;
    use mdns_sd::ServiceInfo;

    #[test]
    fn discovery_decodes_a_phone_without_probing_it() {
        let phone = gen_mdns_endpoint_info(DeviceType::Phone as u8, "测试手机");
        let service = |addr: &str, record: &str| {
            ServiceInfo::new(
                "_FC9F5ED42C8A._tcp.local.",
                "fixture",
                "phone.local.",
                addr,
                50123,
                &[("n", record)][..],
            )
            .unwrap()
            .as_resolved_service()
        };
        let peer = endpoint(&service("192.0.2.1", &phone)).unwrap();
        assert_eq!(peer.id, "192.0.2.1:50123");
        assert_eq!(peer.name.as_deref(), Some("测试手机"));
        assert_eq!(peer.rtype, Some(DeviceType::Phone));
        assert!(endpoint(&service("127.0.0.1", &phone)).is_none());
        assert!(endpoint(&service("169.254.1.2", &phone)).is_none());
        assert!(endpoint(&service("198.18.0.1", &phone)).is_none());
        assert!(endpoint(&service("192.0.2.1", "invalid")).is_none());
        // If a peer advertises both a proxy/link-local IP and a real LAN IP, pick the LAN IP.
        let mixed = endpoint(&service("169.254.1.2,198.18.0.1,192.168.1.17", &phone)).unwrap();
        assert_eq!(mixed.ip.as_deref(), Some("192.168.1.17"));
    }
}

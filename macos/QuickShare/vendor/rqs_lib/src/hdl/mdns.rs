use std::net::Ipv4Addr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use if_addrs::{IfAddr, Interface};
use mdns_sd::{IfKind, IfPredicate, ServiceDaemon, ServiceInfo};
use serde::{Deserialize, Serialize};
use tokio::sync::watch;
use tokio::time::{interval_at, Instant, MissedTickBehavior};
use tokio_util::sync::CancellationToken;

use crate::utils::{gen_mdns_endpoint_info, gen_mdns_name, is_benchmarking_ipv4, DeviceType};

const INNER_NAME: &str = "MDnsServer";
const TEMP_VISIBILITY_INTERVAL: Duration = Duration::from_secs(60);
const REANNOUNCE_INTERVAL: Duration = Duration::from_secs(8);

/// Virtual, tunnel, Apple P2P, and container/VM bridge prefixes that should never
/// advertise or browse Quick Share on the local LAN.
const EXCLUDED_INTF_PREFIXES: &[&str] = &[
    "lo",
    "utun",
    "tun",
    "tap",
    "ppp",
    "ipsec",
    "gif",
    "stf",
    "feth",
    "vmenet",
    "vmnet",
    "bridge",
    "awdl",
    "llw",
    "anpi",
    "anri",
    "nan",
    "ap",
    "docker",
    "br-",
    "virbr",
    "veth",
    "tailscale",
    "wg",
];

fn is_excluded_interface_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    EXCLUDED_INTF_PREFIXES
        .iter()
        .any(|prefix| lower.starts_with(prefix))
}

fn is_lan_ipv4_addr(ip: Ipv4Addr) -> bool {
    !ip.is_loopback()
        && !ip.is_unspecified()
        && !ip.is_link_local()
        && !ip.is_multicast()
        && !ip.is_broadcast()
        && !is_benchmarking_ipv4(&ip)
}

/// Allow only operational, broadcast-capable, non-P2P LAN IPv4 interfaces.
/// This keeps proxy TUNs (e.g. `utun4` / `198.18.0.1`), fake Ethernet pairs
/// (`feth*`), link-local adapters (`169.254.x.x`), and IPv6 out of Quick Share mDNS.
pub(crate) fn is_lan_ipv4_interface(intf: &Interface) -> bool {
    if !intf.is_oper_up() || intf.is_p2p() || intf.is_loopback() || intf.is_link_local() {
        return false;
    }
    if is_excluded_interface_name(&intf.name) {
        return false;
    }
    match &intf.addr {
        IfAddr::V4(v4) => v4.broadcast.is_some() && is_lan_ipv4_addr(v4.ip),
        IfAddr::V6(_) => false,
    }
}

/// Create a single shared `ServiceDaemon` restricted to real LAN IPv4 interfaces.
/// `mdns-sd` re-evaluates `IfKind::Predicate` on every interface-change poll (default 5s),
/// so Wi-Fi reconnects and IP renewals are picked up automatically without leaking TUNs.
pub(crate) fn new_lan_mdns_daemon() -> Result<ServiceDaemon, anyhow::Error> {
    let daemon = ServiceDaemon::new()?;
    daemon.set_ip_check_interval(3)?;
    daemon.disable_interface(IfKind::All)?;
    daemon.enable_interface(IfKind::Predicate(IfPredicate::new(is_lan_ipv4_interface)))?;
    Ok(daemon)
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub enum Visibility {
    Visible = 0,
    Invisible = 1,
    Temporarily = 2,
}

#[allow(dead_code)]
impl Visibility {
    pub fn from_raw_value(value: u64) -> Self {
        match value {
            0 => Visibility::Visible,
            1 => Visibility::Invisible,
            2 => Visibility::Temporarily,
            _ => unreachable!(),
        }
    }
}

pub struct MDnsServer {
    daemon: ServiceDaemon,
    service_info: ServiceInfo,
    visibility_sender: Arc<Mutex<watch::Sender<Visibility>>>,
    visibility_receiver: watch::Receiver<Visibility>,
    reannounce_receiver: watch::Receiver<u64>,
}

impl MDnsServer {
    pub fn new(
        daemon: ServiceDaemon,
        endpoint_id: [u8; 4],
        service_port: u16,
        visibility_sender: Arc<Mutex<watch::Sender<Visibility>>>,
        mut visibility_receiver: watch::Receiver<Visibility>,
        reannounce_receiver: watch::Receiver<u64>,
    ) -> Result<Self, anyhow::Error> {
        let service_info = Self::build_service(endpoint_id, service_port, DeviceType::Laptop)?;

        // Fail startup before the helper reports ready if registration is invalid.
        if *visibility_receiver.borrow_and_update() != Visibility::Invisible {
            daemon.register(service_info.clone())?;
        }
        Ok(Self {
            daemon,
            service_info,
            visibility_sender,
            visibility_receiver,
            reannounce_receiver,
        })
    }

    fn announce(&self) -> Result<(), anyhow::Error> {
        match self.daemon.register(self.service_info.clone()) {
            Ok(()) | Err(mdns_sd::Error::Again) => Ok(()),
            Err(err) => Err(err.into()),
        }
    }

    pub async fn run(&mut self, ctk: CancellationToken) -> Result<(), anyhow::Error> {
        info!("{INNER_NAME}: service starting");
        let monitor = self.daemon.monitor()?;
        let mut visibility = *self.visibility_receiver.borrow();
        let mut temp_interval = interval_at(
            Instant::now() + TEMP_VISIBILITY_INTERVAL,
            TEMP_VISIBILITY_INTERVAL,
        );
        temp_interval.set_missed_tick_behavior(MissedTickBehavior::Delay);

        // Periodically send an unsolicited announcement (without unregistering or
        // changing endpoint_id/port) so peers on Wi-Fi routers that drop phone->Mac
        // multicast queries still discover this Mac within seconds.
        let mut reannounce_interval =
            interval_at(Instant::now() + REANNOUNCE_INTERVAL, REANNOUNCE_INTERVAL);
        reannounce_interval.set_missed_tick_behavior(MissedTickBehavior::Delay);

        loop {
            tokio::select! {
                _ = ctk.cancelled() => {
                    info!("{INNER_NAME}: tracker cancelled, breaking");
                    break;
                }
                r = monitor.recv_async() => {
                    match r {
                        Ok(_) => continue,
                        Err(err) => return Err(err.into()),
                    }
                },
                _ = self.visibility_receiver.changed() => {
                    visibility = *self.visibility_receiver.borrow_and_update();

                    debug!("{INNER_NAME}: visibility changed: {visibility:?}");
                    if visibility == Visibility::Visible {
                        self.announce()?;
                        reannounce_interval.reset();
                    } else if visibility == Visibility::Invisible {
                        let receiver = self.daemon.unregister(self.service_info.get_fullname())?;
                        let _ = receiver.recv();
                    } else if visibility == Visibility::Temporarily {
                        self.announce()?;
                        temp_interval.reset();
                        reannounce_interval.reset();
                    }
                }
                changed = self.reannounce_receiver.changed() => {
                    if changed.is_ok() {
                        let _ = self.reannounce_receiver.borrow_and_update();
                        if visibility != Visibility::Invisible {
                            self.announce()?;
                            reannounce_interval.reset();
                        }
                    }
                }
                _ = reannounce_interval.tick() => {
                    if visibility != Visibility::Invisible {
                        self.announce()?;
                    }
                }
                _ = temp_interval.tick() => {
                    if visibility != Visibility::Temporarily {
                        continue;
                    }

                    let receiver = self.daemon.unregister(self.service_info.get_fullname())?;
                    let _ = receiver.recv();
                    let _ = self.visibility_sender.lock().unwrap().send(Visibility::Invisible);
                }
            }
        }

        // Unregister the mDNS service - we're shutting down
        let receiver = self.daemon.unregister(self.service_info.get_fullname())?;
        if let Ok(event) = receiver.recv() {
            info!("MDnsServer: service unregistered: {:?}", &event);
        }

        // Let mdns-sd send its second goodbye (scheduled after 120 ms) before exiting.
        tokio::time::sleep(Duration::from_millis(150)).await;
        if let Ok(shutdown) = self.daemon.shutdown() {
            let _ = shutdown.recv_timeout(Duration::from_secs(1));
        }
        Ok(())
    }

    fn build_service(
        endpoint_id: [u8; 4],
        service_port: u16,
        device_type: DeviceType,
    ) -> Result<ServiceInfo, anyhow::Error> {
        let name = gen_mdns_name(endpoint_id);
        let hostname = sys_metrics::host::get_hostname()?;
        info!("Broadcasting with: {hostname}");
        let endpoint_info = gen_mdns_endpoint_info(device_type as u8, &hostname);
        // Keep the service host distinct from macOS's own Bonjour hostname.
        let service_host = format!("dropbridge-{}.local.", hex::encode(endpoint_id));

        let properties = [("n", endpoint_info)];
        let mut si = ServiceInfo::new(
            "_FC9F5ED42C8A._tcp.local.",
            &name,
            &service_host,
            "",
            service_port,
            &properties[..],
        )?
        .enable_addr_auto();
        si.set_interfaces(vec![IfKind::Predicate(IfPredicate::new(
            is_lan_ipv4_interface,
        ))]);

        Ok(si)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use if_addrs::{IfOperStatus, Ifv4Addr, Ifv6Addr};
    use std::net::Ipv6Addr;

    fn make_v4(
        name: &str,
        ip: [u8; 4],
        broadcast: Option<[u8; 4]>,
        oper_up: bool,
        is_p2p: bool,
    ) -> Interface {
        Interface {
            name: name.to_string(),
            addr: IfAddr::V4(Ifv4Addr {
                ip: Ipv4Addr::from(ip),
                netmask: Ipv4Addr::new(255, 255, 255, 0),
                prefixlen: 24,
                broadcast: broadcast.map(Ipv4Addr::from),
            }),
            index: Some(11),
            oper_status: if oper_up {
                IfOperStatus::Up
            } else {
                IfOperStatus::Down
            },
            is_p2p,
        }
    }

    #[test]
    fn allows_only_real_lan_ipv4_interfaces() {
        let wifi = make_v4("en0", [192, 168, 1, 24], Some([192, 168, 1, 255]), true, false);
        let eth = make_v4("en7", [10, 0, 0, 5], Some([10, 0, 0, 255]), true, false);
        assert!(is_lan_ipv4_interface(&wifi));
        assert!(is_lan_ipv4_interface(&eth));

        // Surge / Clash TUN (both p2p, utun prefix, and 198.18.0.0/15)
        let surge_tun = make_v4("utun4", [198, 18, 0, 1], None, true, true);
        assert!(!is_lan_ipv4_interface(&surge_tun));

        // Even if a proxy TUN had a non-utun name and broadcast flag, 198.18.0.0/15 is rejected
        let fake_ip_en = make_v4("en9", [198, 18, 0, 1], Some([198, 19, 255, 255]), true, false);
        assert!(!is_lan_ipv4_interface(&fake_ip_en));

        // Link-local USB / iBridge interface (en12)
        let link_local = make_v4("en12", [169, 254, 153, 0], Some([169, 254, 255, 255]), true, false);
        assert!(!is_lan_ipv4_interface(&link_local));

        // Virtual / container / VM / Apple P2P interfaces
        for name in ["feth2947", "bridge100", "vmenet0", "awdl0", "llw0", "lo0", "anpi0"] {
            let iface = make_v4(name, [192, 168, 192, 101], Some([192, 168, 192, 255]), true, false);
            assert!(!is_lan_ipv4_interface(&iface), "expected {name} to be rejected");
        }

        // Loopback IP, down interface, P2P interface, no broadcast
        let loopback = make_v4("en0", [127, 0, 0, 1], Some([127, 255, 255, 255]), true, false);
        let down = make_v4("en0", [192, 168, 1, 24], Some([192, 168, 1, 255]), false, false);
        let p2p = make_v4("en0", [192, 168, 1, 24], Some([192, 168, 1, 255]), true, true);
        let no_bcast = make_v4("en0", [192, 168, 1, 24], None, true, false);
        assert!(!is_lan_ipv4_interface(&loopback));
        assert!(!is_lan_ipv4_interface(&down));
        assert!(!is_lan_ipv4_interface(&p2p));
        assert!(!is_lan_ipv4_interface(&no_bcast));

        // IPv6 is excluded
        let v6 = Interface {
            name: "en0".to_string(),
            addr: IfAddr::V6(Ifv6Addr {
                ip: Ipv6Addr::new(0xfe80, 0, 0, 0, 1, 2, 3, 4),
                netmask: Ipv6Addr::new(0xffff, 0xffff, 0xffff, 0xffff, 0, 0, 0, 0),
                prefixlen: 64,
                broadcast: None,
            }),
            index: Some(11),
            oper_status: IfOperStatus::Up,
            is_p2p: false,
        };
        assert!(!is_lan_ipv4_interface(&v6));
    }

    #[test]
    fn lan_mdns_daemon_excludes_virtual_and_ipv6_interfaces() {
        let daemon = new_lan_mdns_daemon().unwrap();
        let status = daemon
            .status()
            .unwrap()
            .recv_timeout(Duration::from_secs(2))
            .unwrap();
        match status {
            mdns_sd::DaemonStatus::Running(state) => {
                for intf in state.enabled_intfs() {
                    assert!(
                        !is_excluded_interface_name(intf.name()),
                        "excluded interface enabled: {}",
                        intf.name()
                    );
                    assert!(
                        intf.ipv6().is_none(),
                        "IPv6 should be disabled on {}",
                        intf.name()
                    );
                    if let Some(v4) = intf.ipv4() {
                        for addr in v4.addrs() {
                            match addr {
                                std::net::IpAddr::V4(ip) => assert!(
                                    is_lan_ipv4_addr(*ip),
                                    "non-LAN IPv4 enabled on {}: {}",
                                    intf.name(),
                                    ip
                                ),
                                std::net::IpAddr::V6(_) => {
                                    panic!("unexpected IPv6 in ipv4 membership")
                                }
                            }
                        }
                    }
                }
            }
            other => panic!("unexpected daemon status: {other:?}"),
        }
        let shutdown = daemon.shutdown().unwrap();
        let _ = shutdown.recv_timeout(Duration::from_secs(2));
    }
}

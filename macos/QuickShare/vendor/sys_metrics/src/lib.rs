pub mod host {
    use std::io;
    use std::sync::OnceLock;

    /// Use one short, consistent Mac name for both discovery and file offers.
    pub fn get_hostname() -> io::Result<String> {
        static NAME: OnceLock<String> = OnceLock::new();
        let name = NAME.get_or_init(|| {
            let hostname = std::env::var("HOSTNAME").ok().or_else(|| {
                let output = std::process::Command::new("/bin/hostname")
                    .arg("-s")
                    .output()
                    .ok()?;
                String::from_utf8(output.stdout).ok()
            });
            hostname
                .as_deref()
                .and_then(|h| h.split('.').next())
                .map(str::trim)
                .filter(|s| !s.is_empty() && s.len() <= 128)
                .unwrap_or("DropBridge Mac")
                .to_owned()
        });
        Ok(name.clone())
    }
}

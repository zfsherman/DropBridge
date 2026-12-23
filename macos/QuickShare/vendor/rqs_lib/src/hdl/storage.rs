use std::collections::HashMap;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, ensure, Result};
use tempfile::NamedTempFile;

use crate::location_nearby_connections::payload_transfer_frame::{PayloadChunk, PayloadHeader};
use crate::sharing_nearby::FileMetadata;
use crate::utils::write_all_at_offset;

const MAX_FILES: usize = 100;
const MAX_NAME_BYTES: usize = 255;

#[derive(Debug)]
struct PendingFile {
    index: usize,
    name: String,
    size: i64,
    received: i64,
    // Dropped on disconnect, cancellation, and all error paths.
    partial: Option<NamedTempFile>,
}

#[derive(Debug)]
pub(super) struct IncomingFiles {
    directory: PathBuf,
    pending: HashMap<i64, PendingFile>,
    saved: Vec<String>,
    total: u64,
}

impl IncomingFiles {
    /// Validate the entire offer before prompting. No files are opened here.
    pub(super) fn new(directory: &Path, files: &[FileMetadata]) -> Result<Self> {
        ensure!(
            directory.is_absolute() && directory.is_dir(),
            "Invalid download directory"
        );
        ensure!((1..=MAX_FILES).contains(&files.len()), "Invalid file count");
        let mut pending = HashMap::with_capacity(files.len());
        let mut total = 0_i64;
        for (index, file) in files.iter().enumerate() {
            let name = file.name();
            ensure!(
                !name.trim().is_empty()
                    && name.len() <= MAX_NAME_BYTES
                    && !name.starts_with('.')
                    && !name.contains(['/', '\\', ':'])
                    // Unicode bidi controls can disguise a file extension.
                    && !name.chars().any(|c| c.is_control() || matches!(c,
                        '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')),
                "Invalid file name"
            );
            let id = file
                .payload_id
                .ok_or_else(|| anyhow!("Missing payload ID"))?;
            let size = file.size.ok_or_else(|| anyhow!("Missing file size"))?;
            ensure!(size >= 0, "Invalid file size");
            total = total
                .checked_add(size)
                .ok_or_else(|| anyhow!("File sizes overflow"))?;
            let entry = PendingFile {
                index,
                name: name.to_owned(),
                size,
                received: 0,
                partial: None,
            };
            ensure!(
                pending.insert(id, entry).is_none(),
                "Duplicate file payload ID"
            );
        }

        Ok(Self {
            directory: directory.to_owned(),
            pending,
            saved: vec![String::new(); files.len()],
            total: total as u64,
        })
    }

    pub(super) fn total_bytes(&self) -> u64 {
        self.total
    }

    /// Called only in ReceivingFiles. Return actual names in offer order once
    /// every file has been persisted, even if chunks arrived out of order.
    pub(super) fn receive(
        &mut self,
        header: &PayloadHeader,
        chunk: &PayloadChunk,
    ) -> Result<Option<Vec<String>>> {
        let id = header
            .id
            .ok_or_else(|| anyhow!("Missing file payload ID"))?;
        let file = self
            .pending
            .get_mut(&id)
            .ok_or_else(|| anyhow!("Unknown file payload ID"))?;
        ensure!(
            header.total_size == Some(file.size),
            "File size differs from offer"
        );
        ensure!(chunk.offset() == file.received, "Invalid file offset");
        let length = chunk.body().len() as i64;
        ensure!(length <= file.size - file.received, "Oversized file");
        let last = chunk.flags() & 1 != 0;
        if last {
            ensure!(file.received + length == file.size, "Incomplete file");
        }
        let partial = match file.partial.take() {
            Some(partial) => partial,
            None => NamedTempFile::new_in(&self.directory)?,
        };
        write_all_at_offset(partial.as_file(), chunk.body(), file.received as u64)?;
        file.received += length;
        if !last {
            file.partial = Some(partial);
            return Ok(None);
        }
        partial.as_file().sync_all()?;
        ensure!(
            partial.as_file().metadata()?.len() == file.size as u64,
            "Incorrect saved size"
        );
        self.saved[file.index] = persist(&self.directory, &file.name, partial)?;
        self.pending.remove(&id);
        Ok(self
            .pending
            .is_empty()
            .then(|| std::mem::take(&mut self.saved)))
    }
}

// Never open the final path for writing, even if it appeared free at consent.
// A competing transfer, Finder, or a symlink may already occupy that name.
fn persist(directory: &Path, name: &str, mut partial: NamedTempFile) -> Result<String> {
    for n in 0..=9999 {
        let candidate = if n == 0 {
            name.to_owned()
        } else {
            let prefix = format!("{n}_");
            let mut suffix = name.chars();
            while prefix.len() + suffix.as_str().len() > MAX_NAME_BYTES {
                suffix.next();
            }
            format!("{prefix}{}", suffix.as_str())
        };
        match partial.persist_noclobber(directory.join(&candidate)) {
            Ok(_) => return Ok(candidate),
            Err(err) if err.error.kind() == ErrorKind::AlreadyExists => partial = err.file,
            Err(err) => return Err(err.error.into()),
        }
    }
    bail!("No unused file name available")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::symlink;
    use tempfile::tempdir;

    fn offer(id: i64, name: &str, size: i64) -> FileMetadata {
        FileMetadata {
            payload_id: Some(id),
            name: Some(name.into()),
            size: Some(size),
            ..Default::default()
        }
    }

    fn header(id: i64, size: i64) -> PayloadHeader {
        PayloadHeader {
            id: Some(id),
            total_size: Some(size),
            ..Default::default()
        }
    }

    fn chunk(offset: i64, data: &[u8], last: bool) -> PayloadChunk {
        PayloadChunk {
            offset: Some(offset),
            body: Some(data.to_owned()),
            flags: Some(i32::from(last)),
        }
    }

    #[test]
    fn offers_require_single_visible_names_and_consistent_sizes() {
        let dir = tempdir().unwrap();
        let root = dir.path();
        for name in [
            "",
            " ",
            ".",
            "..",
            ".hidden",
            "file\u{202e}txt.app",
            "file\u{2066}jpg",
            "one/two",
            "one\\two",
            "/absolute",
            "a:b",
            "a\0b",
            "a\nb",
            &"文".repeat(86),
        ] {
            assert!(IncomingFiles::new(root, &[offer(7, name, 2)]).is_err());
        }
        let duplicate = [offer(5, "a", 8), offer(5, "b", 4)];
        let overflow = [offer(5, "a", i64::MAX), offer(6, "b", 1)];
        let large = (0..=MAX_FILES)
            .map(|id| offer(id as i64, "a", 0))
            .collect::<Vec<_>>();
        assert!(IncomingFiles::new(root, &[]).is_err());
        assert!(IncomingFiles::new(root, &large).is_err());
        assert!(IncomingFiles::new(root, &duplicate).is_err());
        assert!(IncomingFiles::new(root, &overflow).is_err());
        assert!(IncomingFiles::new(root, &[offer(9, "a", -1)]).is_err());
        assert_eq!(fs::read_dir(root).unwrap().count(), 0);
    }

    #[test]
    fn pending_files_publish_in_offer_order_without_overwriting_names() {
        let dir = tempdir().unwrap();
        let root = dir.path();
        let name = "图像.png";
        let mut files = IncomingFiles::new(root, &[offer(4, name, 4), offer(5, name, 0)]).unwrap();
        assert_eq!(files.total_bytes(), 4);
        assert_eq!(fs::read_dir(root).unwrap().count(), 0);
        assert!(files
            .receive(&header(4, 4), &chunk(0, b"ab", false))
            .unwrap()
            .is_none());
        assert!(!root.join(name).exists());
        fs::write(root.join(name), b"existing").unwrap();
        assert!(files
            .receive(&header(5, 0), &chunk(0, b"", true))
            .unwrap()
            .is_none());
        let saved = files
            .receive(&header(4, 4), &chunk(2, b"cd", true))
            .unwrap()
            .unwrap();
        assert_eq!(saved, ["2_图像.png", "1_图像.png"]);
        assert_eq!(fs::read(root.join(name)).unwrap(), b"existing");
        assert_eq!(fs::read(root.join(&saved[0])).unwrap(), b"abcd");
        assert_eq!(fs::read(root.join(&saved[1])).unwrap(), b"");
        assert_eq!(fs::read_dir(root).unwrap().count(), 3);
    }

    #[test]
    fn destination_symlink_is_never_followed() {
        let dir = tempdir().unwrap();
        let root = dir.path();
        fs::write(root.join("original"), b"keep").unwrap();
        symlink(root.join("original"), root.join("share")).unwrap();
        let mut files = IncomingFiles::new(root, &[offer(4, "share", 1)]).unwrap();
        files
            .receive(&header(4, 1), &chunk(0, b"X", false))
            .unwrap();
        let saved = files
            .receive(&header(4, 1), &chunk(1, b"", true))
            .unwrap()
            .unwrap();
        assert_eq!(saved, ["1_share"]);
        assert!(root.join("share").is_symlink());
        assert_eq!(fs::read(root.join("original")).unwrap(), b"keep");
        assert_eq!(fs::read(root.join(&saved[0])).unwrap(), b"X");
    }

    #[test]
    fn interrupted_or_inconsistent_transfers_drop_partial_files() {
        let dir = tempdir().unwrap();
        let root = dir.path();
        for invalid in [
            None, // local cancellation or peer closes the connection
            Some((header(8, 2), chunk(1, b"b", true))),
            Some((header(7, 3), chunk(1, b"b", true))),
            Some((header(7, 2), chunk(0, b"b", true))),
            Some((header(7, 2), chunk(1, b"", true))),
            Some((header(7, 2), chunk(1, b"bc", true))),
        ] {
            let mut files = IncomingFiles::new(root, &[offer(7, "photo", 2)]).unwrap();
            files
                .receive(&header(7, 2), &chunk(0, b"a", false))
                .unwrap();
            if let Some((header, chunk)) = invalid {
                assert!(files.receive(&header, &chunk).is_err());
            }
            drop(files);
            assert_eq!(fs::read_dir(root).unwrap().count(), 0);
        }
    }
}

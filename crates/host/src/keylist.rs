//! The phone's SSH keys as it last listed them, so that ssh can be offered them
//! without waking the phone. These are public keys only. They outlive the
//! daemon in `keys.toml` in the config directory.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use base64::prelude::{Engine, BASE64_STANDARD};
use iroh::EndpointId;
use serde::{Deserialize, Serialize};
use tracing::warn;

use crate::config;
use crate::proto::{KeyInfo, KeyKind};
use crate::sshagent::{key_blob, spki_to_point};

/// How long to believe that the phone has no SSH keys: the first one may be
/// created any time.
const EMPTY_TTL: Duration = Duration::from_secs(60);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SshKey {
    pub id: String,
    pub label: String,
    /// As in the SSH protocol.
    pub blob: Vec<u8>,
}

pub fn ssh_keys(keys: &[KeyInfo]) -> Vec<SshKey> {
    keys.iter()
        .filter(|k| k.kind == KeyKind::Ssh)
        .filter_map(|k| match spki_to_point(&k.public_key) {
            Ok(point) => Some(SshKey { id: k.id.clone(), label: k.label.clone(), blob: key_blob(&point) }),
            Err(e) => {
                warn!(key = %k.id, "skipping key with unparsable public key: {e}");
                None
            }
        })
        .collect()
}

#[derive(Serialize, Deserialize)]
struct SavedList {
    /// Another phone's keys are useless.
    phone: String,
    keys: Vec<SavedKey>,
}

#[derive(Serialize, Deserialize)]
struct SavedKey {
    id: String,
    label: String,
    /// `SshKey::blob` in base64, as in `authorized_keys`.
    public_key: String,
}

struct Listed {
    keys: Arc<Vec<SshKey>>,
    /// `None` if read from the file.
    at: Option<Instant>,
}

/// In memory only, unless made by [`KeyList::load`].
#[derive(Default)]
pub struct KeyList {
    file: Option<(PathBuf, EndpointId)>,
    listed: Mutex<Option<Listed>>,
}

impl KeyList {
    /// Starts with the list saved in `path`, if it is from `phone`, and saves
    /// changes there.
    pub fn load(path: PathBuf, phone: EndpointId) -> Self {
        let saved = read(&path, phone).unwrap_or_else(|e| {
            warn!("not using the saved keys: {e:#}");
            None
        });
        let listed = saved.map(|keys| Listed { keys: Arc::new(keys), at: None });
        Self { file: Some((path, phone)), listed: Mutex::new(listed) }
    }

    /// The keys to offer, or `None` if the phone has to be asked.
    pub fn get(&self) -> Option<Arc<Vec<SshKey>>> {
        let listed = self.listed.lock().expect("not poisoned");
        let listed = listed.as_ref()?;
        let recent = listed.at.is_some_and(|at| at.elapsed() < EMPTY_TTL);
        (!listed.keys.is_empty() || recent).then(|| listed.keys.clone())
    }

    /// Takes the list the phone has just sent.
    pub fn set(&self, keys: &[KeyInfo]) {
        self.replace(&mut self.listed.lock().expect("not poisoned"), ssh_keys(keys));
    }

    /// The phone no longer has the key `id`.
    pub fn forget(&self, id: &str) {
        let mut listed = self.listed.lock().expect("not poisoned");
        let Some(l) = listed.as_ref().filter(|l| l.keys.iter().any(|k| k.id == id)) else { return };
        let keys = l.keys.iter().filter(|k| k.id != id).cloned().collect();
        self.replace(&mut listed, keys);
    }

    fn replace(&self, listed: &mut Option<Listed>, keys: Vec<SshKey>) {
        let changed = listed.as_ref().map_or(true, |l| *l.keys != keys);
        let keys = Arc::new(keys);
        *listed = Some(Listed { keys: keys.clone(), at: Some(Instant::now()) });
        if let (true, Some((path, phone))) = (changed, &self.file) {
            if let Err(e) = write(path, *phone, &keys) {
                warn!("saving the phone's keys: {e:#}");
            }
        }
    }
}

fn read(path: &Path, phone: EndpointId) -> Result<Option<Vec<SshKey>>> {
    let text = match std::fs::read_to_string(path) {
        Ok(text) => text,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e).with_context(|| format!("reading {}", path.display())),
    };
    let saved: SavedList = toml::from_str(&text).with_context(|| format!("parsing {}", path.display()))?;
    if saved.phone != phone.to_string() {
        return Ok(None);
    }
    let keys = saved.keys.into_iter().map(|k| {
        Ok(SshKey { blob: BASE64_STANDARD.decode(&k.public_key)?, id: k.id, label: k.label })
    });
    keys.collect::<Result<_>>().map(Some)
}

fn write(path: &Path, phone: EndpointId, keys: &[SshKey]) -> Result<()> {
    let keys = keys.iter().map(|k| SavedKey {
        id: k.id.clone(),
        label: k.label.clone(),
        public_key: BASE64_STANDARD.encode(&k.blob),
    });
    let saved = SavedList { phone: phone.to_string(), keys: keys.collect() };
    config::write_private(path, &toml::to_string(&saved)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use p256::pkcs8::EncodePublicKey;
    use std::os::unix::fs::PermissionsExt;

    fn key(id: &str) -> KeyInfo {
        let public = p256::SecretKey::random(&mut rand::rngs::OsRng).public_key();
        let public_key = public.to_public_key_der().unwrap().into_vec();
        KeyInfo { id: id.into(), label: format!("label \"{id}\"\n"), kind: KeyKind::Ssh, public_key }
    }

    fn phone() -> EndpointId {
        iroh::SecretKey::generate().public()
    }

    #[test]
    fn list_outlives_the_daemon() {
        let dir = std::env::temp_dir().join(format!("phonetpm-test-{:016x}", rand::random::<u64>()));
        let (path, phone_id) = (dir.join("keys.toml"), phone());
        let list = KeyList::load(path.clone(), phone_id);
        assert_eq!(list.get(), None);
        let keys = [key("a"), key("b"), KeyInfo { kind: KeyKind::Age, ..key("age") }];
        list.set(&keys);
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);

        let list = KeyList::load(path.clone(), phone_id);
        assert_eq!(*list.get().unwrap(), ssh_keys(&keys[..2]));
        list.forget("a");
        let list = KeyList::load(path.clone(), phone_id);
        assert_eq!(*list.get().unwrap(), ssh_keys(&keys[1..2]));

        // Paired with another phone since.
        assert_eq!(KeyList::load(path.clone(), phone()).get(), None);
        // No keys left: one may have been created by now, so ask.
        list.forget("b");
        assert_eq!(list.get().unwrap().len(), 0);
        assert_eq!(KeyList::load(path.clone(), phone_id).get(), None);
        std::fs::write(&path, "garbage").unwrap();
        assert_eq!(KeyList::load(path, phone_id).get(), None);
        std::fs::remove_dir_all(dir).unwrap();
    }
}

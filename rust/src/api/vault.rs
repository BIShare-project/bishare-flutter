//! Vault (BIShare Drive) keys, envelopes and signatures —
//! `bishare_protocol::vault`, the canonical implementation of VAULT-SPEC.md,
//! exposed to Dart. Every call is synchronous and small; the file bytes
//! themselves go through the BSE2 functions in `bse2.rs` with the file key
//! these functions hand out.
//!
//! Nonces are always random here. The Rust tests pin the sealed bytes with
//! fixed nonces; Dart proves the bridge by opening those vectors and by
//! round-tripping what it seals.

use bishare_protocol::vault as v;

fn key32(bytes: &[u8], what: &str) -> Result<[u8; 32], String> {
    bytes
        .try_into()
        .map_err(|_| format!("{what} must be 32 bytes"))
}

fn err(e: v::VaultError) -> String {
    e.to_string()
}

/// What is sealed about one file or folder. `kind` is "file" or "dir"; the
/// last five fields apply to files only. `compression` is "deflate" when the
/// blob holds the bytes compressed (inflate them with `vault_inflate_raw`).
pub struct VaultMeta {
    pub kind: String,
    pub name: String,
    pub parent: Option<String>,
    pub mtime_ms: i64,
    pub size: Option<i64>,
    pub mime: Option<String>,
    pub file_key: Option<Vec<u8>>,
    pub hash: Option<Vec<u8>>,
    pub compression: Option<String>,
    /// The two halves of one Live Photo carry the same group.
    pub live_group: Option<String>,
}

impl VaultMeta {
    fn into_meta(self) -> Result<v::ObjectMeta, String> {
        let kind = match self.kind.as_str() {
            "file" => v::ObjectKind::File,
            "dir" => v::ObjectKind::Dir,
            other => return Err(format!("unknown kind {other:?}")),
        };
        let size = match self.size {
            Some(s) if s < 0 => return Err("size must not be negative".into()),
            Some(s) => Some(s as u64),
            None => None,
        };
        let compression = match self.compression.as_deref() {
            None => None,
            Some("deflate") => Some(v::Compression::Deflate),
            Some(other) => return Err(format!("unknown compression {other:?}")),
        };
        Ok(v::ObjectMeta {
            kind,
            name: self.name,
            parent: self.parent,
            mtime_ms: self.mtime_ms,
            size,
            mime: self.mime,
            file_key: self.file_key.as_deref().map(|k| key32(k, "file key")).transpose()?,
            hash: self.hash.as_deref().map(|h| key32(h, "hash")).transpose()?,
            compression,
            live_group: self.live_group,
        })
    }

    fn from_meta(m: v::ObjectMeta) -> Self {
        Self {
            kind: match m.kind {
                v::ObjectKind::File => "file".into(),
                v::ObjectKind::Dir => "dir".into(),
            },
            name: m.name,
            parent: m.parent,
            mtime_ms: m.mtime_ms,
            size: m.size.map(|s| s as i64),
            mime: m.mime,
            file_key: m.file_key.map(|k| k.to_vec()),
            hash: m.hash.map(|h| h.to_vec()),
            compression: m.compression.map(|c| match c {
                v::Compression::Deflate => "deflate".to_string(),
            }),
            live_group: m.live_group,
        }
    }
}

// ── ids and keys ────────────────────────────────────────────────────────────

#[flutter_rust_bridge::frb(sync)]
pub fn vault_generate_key() -> Vec<u8> {
    v::generate_vault_key().to_vec()
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_generate_file_key() -> Vec<u8> {
    v::generate_file_key().to_vec()
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_generate_object_id() -> String {
    v::generate_object_id()
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_is_vault_id(id: String) -> bool {
    v::is_vault_id(&id)
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_is_object_id(id: String) -> bool {
    v::is_object_id(&id)
}

/// The key check the server keeps; a received vault key is compared to it.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_key_check(vault_key: Vec<u8>) -> Result<String, String> {
    Ok(v::key_check(&key32(&vault_key, "vault key")?))
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_meta_key(vault_key: Vec<u8>) -> Result<Vec<u8>, String> {
    Ok(v::meta_key(&key32(&vault_key, "vault key")?).to_vec())
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_thumb_key(file_key: Vec<u8>) -> Result<Vec<u8>, String> {
    Ok(v::thumb_key(&key32(&file_key, "file key")?).to_vec())
}

/// `K_dedupe` of a vault; it stays on the device.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_dedupe_key(vault_key: Vec<u8>) -> Result<Vec<u8>, String> {
    Ok(v::dedupe_key(&key32(&vault_key, "vault key")?).to_vec())
}

/// The tag sent with an upload: same content in the same vault, same tag.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_dedupe_tag(dedupe_key: Vec<u8>, plaintext_hash: Vec<u8>) -> Result<String, String> {
    Ok(v::dedupe_tag(&key32(&dedupe_key, "dedupe key")?, &key32(&plaintext_hash, "hash")?))
}

/// Raw DEFLATE of a whole buffer (for files small enough to hold in memory).
#[flutter_rust_bridge::frb(sync)]
pub fn vault_deflate_raw(data: Vec<u8>) -> Vec<u8> {
    v::deflate_raw(&data)
}

/// Inflate raw DEFLATE to exactly `expected_len` bytes, the sealed size.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_inflate_raw(data: Vec<u8>, expected_len: u64) -> Result<Vec<u8>, String> {
    let len = usize::try_from(expected_len).map_err(|_| "size too large".to_string())?;
    v::inflate_raw(&data, len).map_err(err)
}

/// The 24-word recovery phrase of a vault key.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_phrase_from_key(vault_key: Vec<u8>) -> Result<String, String> {
    Ok(v::phrase_from_key(&key32(&vault_key, "vault key")?))
}

/// The vault key from a phrase as typed; case and spacing are forgiven, a
/// wrong word or checksum is not.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_key_from_phrase(phrase: String) -> Result<Vec<u8>, String> {
    v::key_from_phrase(&phrase).map(|k| k.to_vec()).map_err(err)
}

// ── key copy ────────────────────────────────────────────────────────────────

/// The 65-byte copy of the vault key kept in the person's own account.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_seal_key_copy(
    server_half: Vec<u8>,
    vault_id: String,
    vault_key: Vec<u8>,
) -> Result<Vec<u8>, String> {
    v::seal_key_copy(
        &key32(&server_half, "server half")?,
        &vault_id,
        &key32(&vault_key, "vault key")?,
        None,
    )
    .map_err(err)
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_open_key_copy(
    server_half: Vec<u8>,
    vault_id: String,
    key_copy: Vec<u8>,
) -> Result<Vec<u8>, String> {
    v::open_key_copy(&key32(&server_half, "server half")?, &vault_id, &key_copy)
        .map(|k| k.to_vec())
        .map_err(err)
}

// ── metadata and thumbnails ─────────────────────────────────────────────────

#[flutter_rust_bridge::frb(sync)]
pub fn vault_seal_meta(
    meta_key: Vec<u8>,
    vault_id: String,
    object_id: String,
    meta: VaultMeta,
) -> Result<String, String> {
    v::seal_meta(
        &key32(&meta_key, "meta key")?,
        &vault_id,
        &object_id,
        &meta.into_meta()?,
        None,
    )
    .map_err(err)
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_open_meta(
    meta_key: Vec<u8>,
    vault_id: String,
    object_id: String,
    enc_meta: String,
) -> Result<VaultMeta, String> {
    v::open_meta(&key32(&meta_key, "meta key")?, &vault_id, &object_id, &enc_meta)
        .map(VaultMeta::from_meta)
        .map_err(err)
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_seal_thumbnail(
    file_key: Vec<u8>,
    vault_id: String,
    object_id: String,
    jpeg: Vec<u8>,
) -> Result<Vec<u8>, String> {
    v::seal_thumbnail(&key32(&file_key, "file key")?, &vault_id, &object_id, &jpeg, None)
        .map_err(err)
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_open_thumbnail(
    file_key: Vec<u8>,
    vault_id: String,
    object_id: String,
    sealed: Vec<u8>,
) -> Result<Vec<u8>, String> {
    v::open_thumbnail(&key32(&file_key, "file key")?, &vault_id, &object_id, &sealed)
        .map_err(err)
}

// ── device names ────────────────────────────────────────────────────────────

/// `enc_name` for one device of the vault (VAULT-SPEC "Device names").
#[flutter_rust_bridge::frb(sync)]
pub fn vault_seal_device_name(
    meta_key: Vec<u8>,
    vault_id: String,
    device_id: String,
    name: String,
) -> Result<String, String> {
    v::seal_device_name(&key32(&meta_key, "meta key")?, &vault_id, &device_id, &name, None)
        .map_err(err)
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_open_device_name(
    meta_key: Vec<u8>,
    vault_id: String,
    device_id: String,
    enc_name: String,
) -> Result<String, String> {
    v::open_device_name(&key32(&meta_key, "meta key")?, &vault_id, &device_id, &enc_name)
        .map_err(err)
}

// ── the grant ───────────────────────────────────────────────────────────────

/// A one-off X25519 key pair for handing the vault key to another device.
pub struct VaultGrantKey {
    pub secret: Vec<u8>,
    pub public: Vec<u8>,
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_grant_key_generate() -> VaultGrantKey {
    let k = v::GrantKey::generate();
    VaultGrantKey {
        secret: k.secret_bytes().to_vec(),
        public: k.public_bytes().to_vec(),
    }
}

/// Seal the vault key for the device whose public key was read from its QR
/// code. The caller sends the box together with `mine`'s public key.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_grant(
    vault_key: Vec<u8>,
    vault_id: String,
    mine_secret: Vec<u8>,
    new_pub: Vec<u8>,
) -> Result<Vec<u8>, String> {
    let mine = v::GrantKey::from_bytes(&key32(&mine_secret, "grant secret")?);
    v::grant(
        &key32(&vault_key, "vault key")?,
        &vault_id,
        &mine,
        &key32(&new_pub, "public key")?,
        None,
    )
    .map_err(err)
}

/// Open a grant and keep the vault key only if it matches the server's key
/// check.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_accept_grant(
    vault_id: String,
    mine_secret: Vec<u8>,
    granter_pub: Vec<u8>,
    boxed: Vec<u8>,
    expected_key_check: String,
) -> Result<Vec<u8>, String> {
    let mine = v::GrantKey::from_bytes(&key32(&mine_secret, "grant secret")?);
    v::accept_grant(
        &vault_id,
        &mine,
        &key32(&granter_pub, "public key")?,
        &boxed,
        &expected_key_check,
    )
    .map(|k| k.to_vec())
    .map_err(err)
}

// ── device key and signed requests ──────────────────────────────────────────

/// A new device key: the 32-byte seed to keep in secure storage.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_device_key_generate() -> Vec<u8> {
    v::DeviceKey::generate().seed().to_vec()
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_device_public_key(seed: Vec<u8>) -> Result<Vec<u8>, String> {
    Ok(v::DeviceKey::from_seed(&key32(&seed, "device seed")?).public_bytes().to_vec())
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_device_id(public_key: Vec<u8>) -> Result<String, String> {
    Ok(v::device_id_of(&key32(&public_key, "public key")?))
}

/// The nonce to put into the Apple or Google sign-in request.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_signin_nonce(public_key: Vec<u8>) -> Result<String, String> {
    Ok(v::signin_nonce(&key32(&public_key, "public key")?))
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_request_message(
    method: String,
    path_and_query: String,
    ts: i64,
    body: Vec<u8>,
) -> String {
    v::request_message(&method, &path_and_query, ts, &body)
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_sign_request(
    seed: Vec<u8>,
    method: String,
    path_and_query: String,
    ts: i64,
    body: Vec<u8>,
) -> Result<String, String> {
    Ok(v::DeviceKey::from_seed(&key32(&seed, "device seed")?)
        .sign_request(&method, &path_and_query, ts, &body))
}

/// The `Authorization` header of this device while it waits in pairing slot
/// [slot] (VAULT-SPEC "Opening the Drive in a browser"; Windows and Linux use
/// it too), before it belongs to any vault.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_pair_authorization(
    seed: Vec<u8>,
    slot: String,
    method: String,
    path_and_query: String,
    ts: i64,
    body: Vec<u8>,
) -> Result<String, String> {
    Ok(v::DeviceKey::from_seed(&key32(&seed, "device seed")?)
        .pair_authorization(&slot, &method, &path_and_query, ts, &body))
}

/// The complete `Authorization` header value for one request.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_authorization(
    seed: Vec<u8>,
    vault_id: String,
    method: String,
    path_and_query: String,
    ts: i64,
    body: Vec<u8>,
) -> Result<String, String> {
    v::DeviceKey::from_seed(&key32(&seed, "device seed")?)
        .authorization(&vault_id, &method, &path_and_query, ts, &body)
        .map_err(err)
}

/// What the server does with a request; here so a test can prove the bridge
/// signs the same bytes.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_verify_request(
    public_key: Vec<u8>,
    method: String,
    path_and_query: String,
    ts: i64,
    body: Vec<u8>,
    signature: String,
) -> Result<(), String> {
    v::verify_request(
        &key32(&public_key, "public key")?,
        &method,
        &path_and_query,
        ts,
        &body,
        &signature,
    )
    .map_err(err)
}

// ── links from Drive (VAULT-SPEC "Links from Drive") ────────────────────────

/// One file a link opens. `path` is where it sits under the shared folder
/// (`/`-separated, ending with its name); for a file link, the file's name.
pub struct VaultLinkFile {
    pub object_id: String,
    pub path: String,
    pub size: i64,
    pub mime: String,
    pub mtime_ms: i64,
    pub file_key: Vec<u8>,
    pub compression: Option<String>,
    pub has_thumb: bool,
}

/// The key a link carries after `#`.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_generate_link_key() -> Vec<u8> {
    v::generate_link_key().to_vec()
}

/// The sealed manifest the server keeps for a link. `kind` is "file" or "dir".
#[flutter_rust_bridge::frb(sync)]
pub fn vault_seal_link(
    link_key: Vec<u8>,
    link_id: String,
    kind: String,
    name: String,
    vault_id: String,
    files: Vec<VaultLinkFile>,
) -> Result<String, String> {
    let kind = match kind.as_str() {
        "file" => v::ObjectKind::File,
        "dir" => v::ObjectKind::Dir,
        other => return Err(format!("unknown kind {other:?}")),
    };
    let files = files
        .into_iter()
        .map(|f| {
            let compression = match f.compression.as_deref() {
                None => None,
                Some("deflate") => Some(v::Compression::Deflate),
                Some(other) => return Err(format!("unknown compression {other:?}")),
            };
            if f.size < 0 {
                return Err("size must not be negative".to_string());
            }
            Ok(v::LinkFile {
                object_id: f.object_id,
                path: f.path,
                size: f.size as u64,
                mime: f.mime,
                mtime_ms: f.mtime_ms,
                file_key: key32(&f.file_key, "file key")?,
                compression,
                has_thumb: f.has_thumb,
            })
        })
        .collect::<Result<Vec<_>, String>>()?;
    let manifest = v::LinkManifest { kind, name, vault_id, files };
    v::seal_link(&key32(&link_key, "link key")?, &link_id, &manifest, None).map_err(err)
}

/// Opens a sealed manifest and gives its canonical JSON (the tests compare it
/// with the vectors; the browser is the side that reads links).
#[flutter_rust_bridge::frb(sync)]
pub fn vault_open_link_json(link_key: Vec<u8>, link_id: String, sealed: String) -> Result<String, String> {
    v::open_link(&key32(&link_key, "link key")?, &link_id, &sealed)
        .and_then(|m| m.to_json())
        .map_err(err)
}

/// The link key sealed with the metadata key, kept by the server with the link.
#[flutter_rust_bridge::frb(sync)]
pub fn vault_seal_link_key(meta_key: Vec<u8>, vault_id: String, link_id: String, link_key: Vec<u8>) -> Result<String, String> {
    v::seal_link_key(&key32(&meta_key, "meta key")?, &vault_id, &link_id, &key32(&link_key, "link key")?, None).map_err(err)
}

#[flutter_rust_bridge::frb(sync)]
pub fn vault_open_link_key(meta_key: Vec<u8>, vault_id: String, link_id: String, sealed: String) -> Result<Vec<u8>, String> {
    v::open_link_key(&key32(&meta_key, "meta key")?, &vault_id, &link_id, &sealed)
        .map(|k| k.to_vec())
        .map_err(err)
}

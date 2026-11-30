//! Warpstack's native vault core (sealed). The Swift layer calls these functions through
//! uniffi; JavaScript never does. Inputs are typed fields and byte buffers, outputs are
//! signatures: no function takes a hash to sign. The only key material any function returns
//! is public: the app key's public key and, at sign-in, the addresses of the typed phrase's
//! accounts (`custody_addresses`). The one exception is the checked phrase, returned once at
//! sign-in for the platform layer to hold behind Face ID (`hold_phrase`).

mod app_key;
mod custody;
mod gasless;
mod message;
mod phrase;
mod sheet;

use std::sync::Arc;

use zeroize::Zeroizing;

pub use phrase::{PhraseBuffer, Typed, WordStatus};

uniffi::setup_scaffolding!();

#[derive(Debug, uniffi::Error)]
pub enum VaultError {
    /// The request broke the policy; `reason` is for the person.
    Refused {
        reason: String,
    },
    InvalidPhrase,
    NoMatchingAccount,
}

impl std::fmt::Display for VaultError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            VaultError::Refused { reason } => f.write_str(reason),
            VaultError::InvalidPhrase => f.write_str("That isn't a valid recovery phrase."),
            VaultError::NoMatchingAccount => {
                f.write_str("This phrase doesn't hold the account's custody address.")
            }
        }
    }
}

impl std::error::Error for VaultError {}

fn array<const N: usize>(v: &[u8]) -> Result<[u8; N], VaultError> {
    v.try_into().map_err(|_| VaultError::Refused {
        reason: format!("expected {N} bytes"),
    })
}

fn address(v: &[u8]) -> Result<alloy_primitives::Address, VaultError> {
    Ok(alloy_primitives::Address::new(array::<20>(v)?))
}

/// The seed, copied into a buffer that is wiped on drop. The caller's copy is the platform's.
fn seed(v: &[u8]) -> Result<Zeroizing<[u8; 32]>, VaultError> {
    Ok(Zeroizing::new(array::<32>(v)?))
}

/// A typed phrase, checked, to keep behind Face ID: the phrase normalized (lowercase words,
/// single spaces) and the index of its account that is the FID's custody address. The platform
/// layer stores both and passes them back to `approve_custody`; it wipes its copy after use.
#[derive(uniffi::Record)]
pub struct HeldPhrase {
    pub phrase: Vec<u8>,
    pub account_index: u32,
}

/// What the vault is asked to sign: one gasless key operation, with every field the signature
/// covers. The native sheet shows `describe(op)` and the vault signs the same `op`.
#[derive(Debug, Clone, uniffi::Enum)]
pub enum CustodyOp {
    /// This phone's own app key (`key`, its public key) for `fid`. `renewal` says it replaces
    /// the key this phone already has; it changes the sheet's words, not what's signed.
    AddAppKey {
        fid: u64,
        key: Vec<u8>,
        custody: Vec<u8>,
        nonce: u32,
        deadline: u32,
        renewal: bool,
    },
    /// The removal of another of `fid`'s keys.
    RemoveKey {
        fid: u64,
        key: Vec<u8>,
        custody: Vec<u8>,
        nonce: u32,
        deadline: u32,
    },
}

/// The vault's signature for a `CustodyOp`.
#[derive(Debug, uniffi::Enum)]
pub enum CustodyApproval {
    /// The custody signature and the `SignedKeyRequest` metadata for the app key's `KEY_ADD`,
    /// with the scopes and TTL the vault fixed, which the `KEY_ADD` must carry.
    KeyAdd {
        custody_signature: Vec<u8>,
        metadata: Vec<u8>,
        scopes: Vec<u32>,
        ttl: u32,
    },
    KeyRemove {
        signature: Vec<u8>,
    },
}

/// The native sheet's words for an operation: what it does, in plain words, from Rust.
#[derive(Debug, uniffi::Record)]
pub struct SheetText {
    pub heading: String,
    pub body: String,
    pub action: String,
}

#[derive(uniffi::Record)]
pub struct SignedMessage {
    pub hash: Vec<u8>,
    pub signature: Vec<u8>,
}

#[derive(uniffi::Enum)]
pub enum SignPurpose {
    Posting { fid: u64 },
    OwnKeyAdd { fid: u64 },
    SelfRemove { fid: u64 },
    CustodyRemove { fid: u64 },
}

impl CustodyOp {
    fn request(&self) -> Result<custody::KeyRequest, VaultError> {
        let (CustodyOp::AddAppKey {
            fid,
            key,
            custody,
            nonce,
            deadline,
            ..
        }
        | CustodyOp::RemoveKey {
            fid,
            key,
            custody,
            nonce,
            deadline,
        }) = self;
        Ok(custody::KeyRequest {
            fid: *fid,
            key: array(key)?,
            custody: address(custody)?,
            nonce: *nonce,
            deadline: *deadline,
        })
    }
}

/// The addresses of the first ten accounts (m/44'/60'/0'/0/0..9) of the phrase typed into the
/// sheet, in index order, 20 bytes each: sign-in looks them up to learn which FID the phrase
/// owns, so nobody types an FID. Only addresses come out; the phrase stays in the buffer.
#[uniffi::export]
pub fn custody_addresses(phrase: Arc<PhraseBuffer>) -> Result<Vec<Vec<u8>>, VaultError> {
    let typed = phrase.phrase();
    Ok(custody::addresses(&typed)?
        .iter()
        .map(|a| a.to_vec())
        .collect())
}

/// Checks the phrase typed into the sheet and finds which of its accounts is `custody`, for the
/// platform layer to hold. Nothing is signed. The phrase is read from the sheet's buffer.
#[uniffi::export]
pub fn hold_phrase(phrase: Arc<PhraseBuffer>, custody: Vec<u8>) -> Result<HeldPhrase, VaultError> {
    let typed = phrase.phrase();
    let h = custody::hold(&typed, address(&custody)?)?;
    Ok(HeldPhrase {
        phrase: h.phrase.to_vec(),
        account_index: h.index,
    })
}

/// The sheet's words for `op`. Refuses an operation the vault wouldn't sign the shape of.
#[uniffi::export]
pub fn describe(op: CustodyOp) -> Result<SheetText, VaultError> {
    let r = op.request()?;
    Ok(sheet::describe(&op, &r))
}

/// Signs `op` with the held phrase's account `account_index`, only if that account is still
/// `op`'s custody address. `now` is Farcaster time from the native clock. The held phrase is
/// wiped here once used; the caller wipes its own copy.
#[uniffi::export]
pub fn approve_custody(
    held: Vec<u8>,
    account_index: u32,
    op: CustodyOp,
    now: u32,
) -> Result<CustodyApproval, VaultError> {
    let held = Zeroizing::new(held);
    let r = op.request()?;
    match op {
        CustodyOp::AddAppKey { .. } => {
            let a = custody::approve_key_add(&held, account_index, &r, now)?;
            Ok(CustodyApproval::KeyAdd {
                custody_signature: a.custody_signature.to_vec(),
                metadata: a.metadata,
                scopes: message::POSTING_TYPES.to_vec(),
                ttl: custody::APP_KEY_TTL,
            })
        }
        CustodyOp::RemoveKey { .. } => Ok(CustodyApproval::KeyRemove {
            signature: custody::approve_key_remove(&held, account_index, &r, now)?.to_vec(),
        }),
    }
}

#[uniffi::export]
pub fn app_key_public_key(seed_bytes: Vec<u8>) -> Result<Vec<u8>, VaultError> {
    let seed_bytes = Zeroizing::new(seed_bytes);
    Ok(app_key::public_key(&*seed(&seed_bytes)?).to_vec())
}

/// Signs a session challenge: Rust builds the preimage from `origin` and the 32-byte `nonce`
/// (`"warpstack-session-v1" ‖ u16be(len) ‖ origin ‖ nonce`), so the caller never chooses the
/// bytes signed. Returns the 64-byte Ed25519 signature.
#[uniffi::export]
pub fn app_key_sign_session(
    seed_bytes: Vec<u8>,
    origin: String,
    nonce: Vec<u8>,
) -> Result<Vec<u8>, VaultError> {
    let seed_bytes = Zeroizing::new(seed_bytes);
    Ok(app_key::sign_session(&*seed(&seed_bytes)?, &origin, &nonce)?.to_vec())
}

/// Signs `data` (`MessageData` bytes) with the app key after checking it against `purpose`.
#[uniffi::export]
pub fn app_key_sign(
    seed_bytes: Vec<u8>,
    purpose: SignPurpose,
    data: Vec<u8>,
) -> Result<SignedMessage, VaultError> {
    let seed_bytes = Zeroizing::new(seed_bytes);
    let purpose = match purpose {
        SignPurpose::Posting { fid } => app_key::Purpose::Posting { fid },
        SignPurpose::OwnKeyAdd { fid } => app_key::Purpose::OwnKeyAdd { fid },
        SignPurpose::SelfRemove { fid } => app_key::Purpose::SelfRemove { fid },
        SignPurpose::CustodyRemove { fid } => app_key::Purpose::CustodyRemove { fid },
    };
    let (hash, signature) = app_key::sign(&*seed(&seed_bytes)?, purpose, &data)?;
    Ok(SignedMessage {
        hash: hash.to_vec(),
        signature: signature.to_vec(),
    })
}

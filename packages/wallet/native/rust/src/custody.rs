//! The held vault: at sign-in, the typed recovery phrase is checked, and the account on
//! m/44'/60'/0'/0/{0..9} that is the FID's custody address is found once. The platform layer
//! keeps the normalized phrase and that index behind Face ID. Each custody operation then
//! derives that one account again, checks it is still the custody address the operation names,
//! signs one gasless key operation that passed the policy here, and drops the key. Rust keeps
//! nothing between calls.
//!
//! It can sign only this phone's own app key into existence, with fixed posting scopes and a
//! fixed TTL, or remove a key. The scopes and TTL are constants here, not inputs, so nothing
//! JavaScript passes can widen them.

use alloy_primitives::{Address, B256};
use alloy_signer::SignerSync;
use alloy_signer_local::{coins_bip39::English, MnemonicBuilder, PrivateKeySigner};
use zeroize::Zeroizing;

use crate::gasless::{
    key_add_digest, key_remove_digest, signed_key_request_digest, signed_key_request_metadata,
};
use crate::message::POSTING_TYPES;
use crate::VaultError;

/// Accounts searched on the standard Ethereum path. The Farcaster app uses index 0.
pub const ACCOUNTS_SEARCHED: u32 = 10;
/// The app key lives 30 days from its last use (sliding), well under the protocol's 90.
pub const APP_KEY_TTL: u32 = 30 * 86_400;
/// How far ahead a request's deadline may be.
pub const REQUEST_WINDOW: u32 = 60 * 60;

fn refused(reason: &str) -> VaultError {
    VaultError::Refused {
        reason: reason.to_owned(),
    }
}

/// The phrase as BIP-39 wants it: lowercase ASCII words joined by single spaces. Any Unicode
/// whitespace separates words (a paste can carry no-break spaces); anything else that isn't an
/// ASCII letter is refused rather than normalized, since the English wordlist is ASCII.
fn normalize(phrase: &[u8]) -> Result<Zeroizing<String>, VaultError> {
    let text = std::str::from_utf8(phrase).map_err(|_| VaultError::InvalidPhrase)?;
    let mut out = Zeroizing::new(String::with_capacity(phrase.len()));
    let mut gap = false;
    for c in text.chars() {
        if c.is_whitespace() {
            gap = !out.is_empty();
        } else if c.is_ascii_alphabetic() {
            if gap {
                out.push(' ');
                gap = false;
            }
            out.push(c.to_ascii_lowercase());
        } else {
            return Err(VaultError::InvalidPhrase);
        }
    }
    Ok(out)
}

/// The accounts m/44'/60'/0'/0/i share one parent, derived once from the phrase.
fn parent_key(phrase: &[u8]) -> Result<alloy_signer_local::MnemonicKey, VaultError> {
    let words = normalize(phrase)?;
    MnemonicBuilder::<English>::default()
        .phrase(words.as_str())
        .build_parent_key()
        .map_err(|_| VaultError::InvalidPhrase)
}

/// Whether the phrase is a valid English BIP-39 phrase, for the entry field's feedback.
pub fn phrase_is_valid(phrase: &[u8]) -> bool {
    normalize(phrase).is_ok_and(|p| {
        alloy_signer_local::coins_bip39::Mnemonic::<English>::new_from_phrase(p.as_str()).is_ok()
    })
}

/// r ‖ s ‖ v with v of 27 or 28, the form Snapchain recovers, checked by recovering it.
fn sign(signer: &PrivateKeySigner, digest: B256) -> Result<[u8; 65], VaultError> {
    let sig = signer
        .sign_hash_sync(&digest)
        .map_err(|_| refused("signing failed"))?;
    if sig.recover_address_from_prehash(&digest).ok() != Some(signer.address()) {
        return Err(refused("a signature failed to recover"));
    }
    Ok(sig.as_bytes())
}

/// A typed phrase, checked and ready to hold: the phrase normalized (lowercase words, single
/// spaces), and the index of the account on m/44'/60'/0'/0/i that is `custody`.
pub struct Held {
    pub phrase: Zeroizing<Vec<u8>>,
    pub index: u32,
}

/// The phrase normalized, if every word is on the list and the checksum holds.
fn checked(phrase: &[u8]) -> Result<Zeroizing<String>, VaultError> {
    let words = normalize(phrase)?;
    if !phrase_is_valid(words.as_bytes()) {
        return Err(VaultError::InvalidPhrase);
    }
    Ok(words)
}

/// The addresses of a typed phrase's first ten accounts, in index order. This is the only
/// place the accounts are searched: sign-in looks these up to find the FID, and `hold` finds
/// the custody address among them.
pub fn addresses(phrase: &[u8]) -> Result<Vec<Address>, VaultError> {
    let words = checked(phrase)?;
    let parent = parent_key(words.as_bytes())?;
    (0..ACCOUNTS_SEARCHED)
        .map(|index| {
            Ok(parent
                .child(index)
                .map_err(|_| refused("key derivation failed"))?
                .signer()
                .address())
        })
        .collect()
}

/// Checks a typed phrase and finds which of its first ten accounts is `custody`.
pub fn hold(phrase: &[u8], custody: Address) -> Result<Held, VaultError> {
    let words = checked(phrase)?;
    let index = addresses(words.as_bytes())?
        .iter()
        .position(|a| *a == custody)
        .ok_or(VaultError::NoMatchingAccount)?;
    Ok(Held {
        phrase: Zeroizing::new(words.as_bytes().to_vec()),
        index: index as u32,
    })
}

/// Runs `f` with the account at `index`, only if its address is `custody`. A held phrase
/// signs only for the account it was held for.
fn with_custody<T>(
    phrase: &[u8],
    index: u32,
    custody: Address,
    f: impl FnOnce(&PrivateKeySigner) -> Result<T, VaultError>,
) -> Result<T, VaultError> {
    if index >= ACCOUNTS_SEARCHED {
        return Err(refused("bad account index"));
    }
    let signer = parent_key(phrase)?
        .child(index)
        .map_err(|_| refused("key derivation failed"))?
        .signer();
    if signer.address() != custody {
        return Err(VaultError::NoMatchingAccount);
    }
    f(&signer)
}

fn check_window(deadline: u32, now: u32) -> Result<(), VaultError> {
    if deadline <= now {
        return Err(refused("The request has expired. Start again."));
    }
    if deadline > now.saturating_add(REQUEST_WINDOW) {
        return Err(refused(
            "The request lasts longer than an hour, which the vault refuses.",
        ));
    }
    Ok(())
}

pub struct KeyAddApproval {
    pub custody_signature: [u8; 65],
    pub metadata: Vec<u8>,
}

/// One custody operation on a key: which FID, which key, the custody address that must sign,
/// and the account's custody nonce and the request's deadline (Farcaster time).
pub struct KeyRequest {
    pub fid: u64,
    pub key: [u8; 32],
    pub custody: Address,
    pub nonce: u32,
    pub deadline: u32,
}

fn check_request(r: &KeyRequest, now: u32) -> Result<(), VaultError> {
    if r.fid == 0 {
        return Err(refused("bad FID"));
    }
    check_window(r.deadline, now)
}

/// Approves `r.key` (this phone's app key) for `r.fid` with the held phrase's account `index`:
/// the `SignedKeyRequest`, since the FID requests its own key, then the `KeyAdd`, with the
/// posting scopes and TTL fixed above. `now` is Farcaster time from the native clock.
pub fn approve_key_add(
    phrase: &[u8],
    index: u32,
    r: &KeyRequest,
    now: u32,
) -> Result<KeyAddApproval, VaultError> {
    check_request(r, now)?;
    with_custody(phrase, index, r.custody, |signer| {
        let request_sig = sign(signer, signed_key_request_digest(r.fid, &r.key, r.deadline))?;
        let metadata = signed_key_request_metadata(r.fid, r.custody, &request_sig, r.deadline);
        let custody_signature = sign(
            signer,
            key_add_digest(
                r.fid,
                &r.key,
                &POSTING_TYPES,
                APP_KEY_TTL,
                r.nonce,
                r.deadline,
            ),
        )?;
        Ok(KeyAddApproval {
            custody_signature,
            metadata,
        })
    })
}

/// Approves the removal of `r.key` from `r.fid`, with the held phrase's account `index`.
pub fn approve_key_remove(
    phrase: &[u8],
    index: u32,
    r: &KeyRequest,
    now: u32,
) -> Result<[u8; 65], VaultError> {
    check_request(r, now)?;
    with_custody(phrase, index, r.custody, |signer| {
        sign(
            signer,
            key_remove_digest(r.fid, &r.key, r.nonce, r.deadline),
        )
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const DEV: &[u8] = b"test test test test test test test test test test test junk";
    // The development phrase's accounts 0 and 3.
    const ACCOUNT_0: Address = Address::new(hex20("f39fd6e51aad88f6f4ce6ab8827279cfffb92266"));
    const ACCOUNT_3: Address = Address::new(hex20("90f79bf6eb2c4f870365e785982e1f101e93b906"));

    const fn nibble(c: u8) -> u8 {
        if c >= b'a' {
            c - b'a' + 10
        } else {
            c - b'0'
        }
    }

    const fn hex20(s: &str) -> [u8; 20] {
        let b = s.as_bytes();
        let mut out = [0u8; 20];
        let mut i = 0;
        while i < 20 {
            out[i] = nibble(b[2 * i]) << 4 | nibble(b[2 * i + 1]);
            i += 1;
        }
        out
    }

    fn request(custody: Address, deadline: u32) -> KeyRequest {
        KeyRequest {
            fid: 1234,
            key: [0x5a; 32],
            custody,
            nonce: 3,
            deadline,
        }
    }

    #[test]
    fn holds_the_phrase_with_the_custody_account_and_refuses_others() {
        let h = hold(DEV, ACCOUNT_3).unwrap();
        assert_eq!(h.index, 3);
        assert_eq!(&*h.phrase, DEV);
        assert_eq!(hold(DEV, ACCOUNT_0).unwrap().index, 0);
        assert!(matches!(
            hold(DEV, Address::repeat_byte(1)),
            Err(VaultError::NoMatchingAccount)
        ));
    }

    #[test]
    fn lists_the_first_ten_accounts_in_index_order() {
        let a = addresses(DEV).unwrap();
        assert_eq!(a.len(), ACCOUNTS_SEARCHED as usize);
        assert_eq!(a[0], ACCOUNT_0);
        assert_eq!(a[3], ACCOUNT_3);
        // Ten different accounts, and the same ten from a messy copy of the phrase.
        assert!(a.iter().enumerate().all(|(i, x)| !a[..i].contains(x)));
        assert_eq!(
            addresses(b" TEST test test test test test test test test test test junk\n").unwrap(),
            a
        );
        // An invalid phrase has no accounts, not some accounts.
        assert!(matches!(
            addresses(b"test test test test test test test test test test test test"),
            Err(VaultError::InvalidPhrase)
        ));
    }

    #[test]
    fn a_held_phrase_signs_only_for_its_own_account() {
        let h = hold(DEV, ACCOUNT_3).unwrap();
        assert!(approve_key_add(&h.phrase, 3, &request(ACCOUNT_3, 1_000), 900).is_ok());
        assert!(approve_key_remove(&h.phrase, 3, &request(ACCOUNT_3, 1_000), 900).is_ok());
        // Another account of the same phrase, a stranger's address, or an index past the
        // ten searched: refused, never searched for.
        for (index, custody) in [(3, ACCOUNT_0), (0, ACCOUNT_3), (3, Address::repeat_byte(1))] {
            assert!(matches!(
                approve_key_add(&h.phrase, index, &request(custody, 1_000), 900),
                Err(VaultError::NoMatchingAccount)
            ));
            assert!(matches!(
                approve_key_remove(&h.phrase, index, &request(custody, 1_000), 900),
                Err(VaultError::NoMatchingAccount)
            ));
        }
        assert!(matches!(
            approve_key_add(
                &h.phrase,
                ACCOUNTS_SEARCHED,
                &request(ACCOUNT_3, 1_000),
                900
            ),
            Err(VaultError::Refused { .. })
        ));
        let mut zero = request(ACCOUNT_3, 1_000);
        zero.fid = 0;
        assert!(approve_key_add(&h.phrase, 3, &zero, 900).is_err());
        assert!(approve_key_remove(&h.phrase, 3, &zero, 900).is_err());
    }

    #[test]
    fn a_held_phrase_must_still_be_a_whole_valid_phrase() {
        // A bad checksum, a word cut off, or stray bytes: never a key.
        let bad: [&[u8]; 4] = [
            b"test test test test test test test test test test test test",
            b"test test test test test test test test test test test",
            b"",
            "test test test test test test test test test test test jünk".as_bytes(),
        ];
        for phrase in bad {
            assert!(matches!(
                hold(phrase, ACCOUNT_0),
                Err(VaultError::InvalidPhrase)
            ));
            assert!(approve_key_add(phrase, 0, &request(ACCOUNT_0, 1_000), 900).is_err());
        }
    }

    #[test]
    fn accepts_messy_spacing_and_case_and_holds_it_normalized() {
        let messy =
            "  Test test\ttest test\n test\u{a0}test test test test test test JUNK ".as_bytes();
        let h = hold(messy, ACCOUNT_0).unwrap();
        assert_eq!(&*h.phrase, DEV);
        assert!(!phrase_is_valid(
            b"test test test test test test test test test test test test"
        ));
        assert!(phrase_is_valid(DEV));
    }

    #[test]
    fn refuses_expired_and_far_deadlines() {
        let r = |deadline| approve_key_add(DEV, 0, &request(ACCOUNT_0, deadline), 1_000);
        assert!(r(1_000).is_err());
        assert!(r(1_000 + REQUEST_WINDOW + 1).is_err());
        assert!(r(1_000 + REQUEST_WINDOW).is_ok());
    }
}

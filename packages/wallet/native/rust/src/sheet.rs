//! The native sheet's words. With the phrase held, the sheet and Face ID are the only gate
//! before a custody signature, so what the sheet says comes from here, from the same fields
//! the vault signs, and the platform layer only draws it. Each sheet leads with the FID and the
//! custody address that signs, and names a key by the fingerprint `protocol`'s
//! `keyFingerprint` shows everywhere else.

use alloy_primitives::Address;

use crate::custody::{KeyRequest, APP_KEY_TTL};
use crate::{CustodyOp, SheetText};

const CAN: &str = "post and delete casts, like and recast, follow and unfollow, and edit the \
                   profile, including which verified address is primary";
const CANNOT: &str = "It can't move the account, change its recovery address or add other keys.";

/// The first 80 bits of the key, as five groups of four uppercase hex digits.
pub fn fingerprint(key: &[u8; 32]) -> String {
    key[..10]
        .chunks(2)
        .map(|p| format!("{:02X}{:02X}", p[0], p[1]))
        .collect::<Vec<_>>()
        .join("-")
}

fn account(fid: u64, custody: Address) -> String {
    format!("FID {fid}, custody address {}", custody.to_checksum(None))
}

pub fn describe(op: &CustodyOp, r: &KeyRequest) -> SheetText {
    let days = APP_KEY_TTL / 86_400;
    let key = fingerprint(&r.key);
    let who = account(r.fid, r.custody);
    match op {
        CustodyOp::AddAppKey { renewal: true, .. } => SheetText {
            heading: format!("Renew FID {}'s key", r.fid),
            body: format!(
                "This replaces this phone's key for {who}, which expires soon, with a new one \
                 that can do the same: {CAN}.\n\n{CANNOT} The old key keeps working until the \
                 new one is active, then this phone forgets it and it expires on its own.\n\n\
                 New key {key}"
            ),
            action: "Renew".to_owned(),
        },
        CustodyOp::AddAppKey { renewal: false, .. } => SheetText {
            heading: format!("Sign in as FID {}", r.fid),
            body: format!(
                "This lets this app post as {who}: {CAN}.\n\n{CANNOT} The key stays on this \
                 phone, expires {days} days after it was last used, and can be revoked from \
                 Settings or any other Farcaster app.\n\nKey {key}"
            ),
            action: "Approve".to_owned(),
        },
        CustodyOp::RemoveKey { .. } => SheetText {
            heading: "Revoke a key".to_owned(),
            body: format!(
                "This removes key {key} from {who}. Whatever is signed in with it, another \
                 phone, a browser or another app, is signed out."
            ),
            action: "Revoke".to_owned(),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fingerprints_match_protocol() {
        // Values from protocol's keyFingerprint for the same keys.
        let mut key = [0u8; 32];
        for (i, b) in key.iter_mut().take(10).enumerate() {
            *b = i as u8 * 17;
        }
        assert_eq!(fingerprint(&key), "0011-2233-4455-6677-8899");
        assert_eq!(fingerprint(&[0xab; 32]), "ABAB-ABAB-ABAB-ABAB-ABAB");
    }

    #[test]
    fn each_sheet_names_the_account_and_the_key() {
        let custody = Address::repeat_byte(0x11);
        let r = KeyRequest {
            fid: 1234,
            key: [0xab; 32],
            custody,
            nonce: 3,
            deadline: 1_000,
        };
        let op = |renewal| CustodyOp::AddAppKey {
            fid: 1234,
            key: vec![0xab; 32],
            custody: custody.to_vec(),
            nonce: 3,
            deadline: 1_000,
            renewal,
        };
        let remove = CustodyOp::RemoveKey {
            fid: 1234,
            key: vec![0xab; 32],
            custody: custody.to_vec(),
            nonce: 3,
            deadline: 1_000,
        };
        for (op, heading, action) in [
            (op(false), "Sign in as FID 1234", "Approve"),
            (op(true), "Renew FID 1234's key", "Renew"),
            (remove, "Revoke a key", "Revoke"),
        ] {
            let d = describe(&op, &r);
            assert_eq!(d.heading, heading);
            assert_eq!(d.action, action);
            assert!(
                d.body.contains("FID 1234, custody address 0x1111"),
                "{}",
                d.body
            );
            assert!(d.body.contains("ABAB-ABAB-ABAB-ABAB-ABAB"), "{}", d.body);
        }
        assert!(describe(&op(false), &r).body.contains("30 days"));
    }
}

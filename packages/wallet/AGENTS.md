# wallet (sealed core)

The identity vault and the app key stores. A human approves every change here, and to the vectors the tests hold.

The phone's **vault and app key** (M1.6; the phrase is held behind Face ID since Nov 26, 2026):

- `native/rust` is the core, exposed to Swift through uniffi. `hold_phrase` checks the phrase typed into the sheet and finds which of its first ten accounts is the FID's custody address, once, at sign-in. `approve_custody` takes the held phrase, that account index and one typed `CustodyOp` (this phone's own app key, or the removal of another key), checks the account at that index is still the op's custody address, and signs one gasless `KeyAdd` (with its `SignedKeyRequest`), with scopes and TTL fixed in Rust, or one `KeyRemove`. `describe(op)` writes the sheet's words from the same op: Swift draws them and can't change them. It checks every app key signature against its purpose by decoding the `MessageData` bytes it signs. Session challenges (M2, `app_key_sign_session`) are the one non-message signature: Rust builds `"warpstack-session-v1" ‖ u16be(len) ‖ origin ‖ nonce` itself from an origin it checks and a 32-byte nonce, matching `protocol/src/session.ts`. Only `app_key_sign` and `app_key_public_key` see the app key's seed.
- `native/ios` is the Expo module: the seed lives in one Keychain item (this device only, only while a passcode is set), with a second one, `next`, only while a renewal's replacement key waits for the vault. Each record is wrapped with a Secure Enclave P-256 key (ECIES, X9.63 SHA-256, AES-GCM) that never leaves the chip; the Simulator makes the same key in software, and records from before wrapping are wrapped when first read. The sheet is native, and JavaScript gets public keys and signatures, never the seed or the phrase. The phrase is typed a word at a time into key-input boxes that store nothing: each keystroke goes to Rust's `PhraseBuffer` (`rust/src/phrase.rs`), which holds the words in wiped buffers, answers each word's length and BIP-39 status, and is what `hold_phrase` reads.
- `native/ios/HeldStore.swift` holds the checked phrase: one Keychain item (this device only, only while a passcode is set, `.biometryCurrentSet` with no passcode fallback) whose data is the phrase encrypted to its own Secure Enclave key, also `.biometryCurrentSet`, made fresh at each hold. One evaluated `LAContext` opens both. The FID, custody address and account index sit in the item's attributes, readable without Face ID. The phrase is `Data`, wiped after use, never a Swift string.
- `src/native/` wraps the module for `client`.
- `vectors/native.json` holds the reference vectors. `src/native/vectors.test.ts` rebuilds them from viem, `@farcaster/core` and noble, and `native/rust/tests/vectors.rs` checks the Rust core signs the same bytes. Run the Rust tests with `pnpm --filter @warpstack/wallet test:native`; `build:ios` builds the XCFramework (needs Xcode).

Browsers have no key store: they stay read-only until they can be linked from the phone.

The held phrase's life:

- Signing in always takes the phrase in the sheet. It's held only after the vault has signed with it, so a phrase that can't sign is never stored.
- Renewing and revoking show the sheet, then Face ID opens the held phrase. With none held for this FID and custody address (an account signed in before the vault held it, a biometrics change, or a custody address that moved), they take the phrase once and hold it.
- It goes when the account's key goes: `clear` of the current key (sign-out, a gone key, an abandoned sign-in) deletes it, and so does `create` for a new sign-in. `clear` of only a renewal key leaves it.
- A phone without Face ID or Touch ID can't hold it, so it can't sign in: there is no transient mode.

Rules:

- Nothing here may sign an IdRegistry transfer, a recovery change, or arbitrary typed data. Adding a signable operation is a design change: propose it first.
- Lint is a tripwire, not a sandbox: it bans network globals, `process`, `node:*`, `fs`, sockets and `child_process` in the TypeScript of `wallet` and `protocol`.
- Renewal adds before it forgets: `create` while a key is registered makes its replacement in `next`, for the same FID only; the current key keeps signing; `activate` writes the new key over the current one in one update, then drops `next`. `clear` of the current key drops both.
- The key store never loses a key it can't read: a locked Keychain or a record from a newer app version is an error, not an empty store; only an item with no readable record is replaced (by a new sign-in) or removed (by `clear`). Writes replace the item in one `SecItemUpdate`, never delete-then-add. Records carry a format number `v`.
- Native code trusts nothing JavaScript passes: hex is `0x` plus hex digits only, keys are compared as bytes, and numbers are range-checked before conversion, never trapped on.
- Zeroing is best-effort. Rust wipes its buffers and Swift wipes its `Data`, but the one-character string iOS hands over per keystroke, a pasted phrase as the pasteboard gives it, uniffi's transfer buffers, the Security framework's own copies of what it encrypts and decrypts, and library-internal copies (BIP-39 derivation) can't be wiped. Wipe `Data` in place: a `var` copy shares its bytes until written, so wiping the copy leaves the original.
- Dependencies need a human's approval. The TypeScript has none beyond `protocol`. In Rust: alloy (`alloy-primitives`, `alloy-sol-types`, `alloy-signer`, `alloy-signer-local` with its BIP-39/32 support), `ed25519-dalek`, `blake3`, `zeroize` and `uniffi`, pinned exactly in `Cargo.toml`, with every locked crate at least 7 days old when added, and one pinned toolchain (`rust-toolchain.toml`).
- The Rust core does no I/O: no files, network, clock or randomness. The Swift layer supplies the time and the seed.
- CI checks the Rust core on every change to it: `cargo fmt --check`, clippy with `-D warnings`, the tests and vectors, and `cargo deny check` against `native/rust/deny.toml` (advisories, licenses, no network or async crates, crates.io only). `.github/workflows/swift.yml` builds the module and the app for the Simulator on macOS.
- The vault always builds from source on the builder's machine; no prebuilt library is published. The npm package ships the Rust source, the Swift, `vectors/` (the Rust tests read them) and `build-ios.sh`, installed as the `warpstack-vault-build` command. Set `CARGO_TARGET_DIR` outside `node_modules` to keep builds incremental across reinstalls. Never add the XCFramework or `ios/Generated` to `files`.
- `build-ios.sh` remaps every local path (`--remap-path-prefix`), so the library holds no path from the machine that built it and two builds of one commit match byte for byte.

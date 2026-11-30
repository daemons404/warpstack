import ExpoModulesCore
import Foundation
import LocalAuthentication
import Security
import UIKit

// The native vault's bridge to JavaScript (sealed core).
// JavaScript gets public keys, signatures and the account state, and never the seed or the
// phrase. It can ask for two kinds of thing:
//
// - App key signatures over `MessageData` bytes, each with a purpose that Rust checks against
//   the decoded bytes and the FID stored here (not one JavaScript passes).
// - A custody signature from the vault, after a native sheet whose words Rust writes from the
//   operation it signs. A key add takes no arguments: it can only add this phone's own pending
//   key, for the sign-in stored with it.
//
// Signing in starts with the phrase: `enterPhrase` takes it in the sheet, and JavaScript gets
// back only the addresses of its first ten accounts, to look up which FID it owns. The phrase
// waits here, in Rust's buffer, for that sign-in's approval alone: at most five minutes, wiped
// when the app leaves the foreground, when the person cancels, and once it has signed. The
// approval then only confirms; without a waiting phrase it takes the phrase in its sheet.
//
// The vault holds the phrase (HeldStore.swift) once the sign-in has signed with it. Renewing
// and revoking then show the sheet and ask for Face ID or Touch ID. With no phrase held for
// this FID and custody address (an account signed in before the vault held it, biometrics
// changed, or the custody address moved), they take the phrase in the sheet once and hold it. The held phrase goes when the
// account's key does: on sign-out, when the key is gone, or when a new sign-in starts.
//
// Renewal adds before it forgets: while the current key is registered, `create` makes the
// replacement in a second slot, the current key keeps signing until the node lists the new
// one, and `activate` then puts the new key in the current slot in one write. The old key is
// forgotten here and expires on its own on the network.

private let farcasterEpoch: TimeInterval = 1_609_459_200

private func farcasterNow() -> UInt32 {
  UInt32(max(0, Date().timeIntervalSince1970 - farcasterEpoch))
}

private func hex(_ d: Data) -> String {
  "0x" + d.map { String(format: "%02x", $0) }.joined()
}

/// `0x` and an even number of hex digits, nothing else: `UInt8(_:radix:)` alone also takes a
/// sign, so "0x+a" would decode, and two spellings of one key could compare unequal as strings.
private func unhex(_ s: String, count: Int? = nil) -> Data? {
  let u = Array(s.utf8)
  guard u.count >= 2, u[0] == 0x30, u[1] == 0x78, u.count % 2 == 0 else { return nil }
  func nibble(_ c: UInt8) -> UInt8? {
    switch c {
    case 0x30...0x39: return c - 0x30
    case 0x61...0x66: return c - 0x61 + 10
    case 0x41...0x46: return c - 0x41 + 10
    default: return nil
    }
  }
  var out = Data(capacity: (u.count - 2) / 2)
  var i = 2
  while i < u.count {
    guard let hi = nibble(u[i]), let lo = nibble(u[i + 1]) else { return nil }
    out.append(hi << 4 | lo)
    i += 2
  }
  if let count, out.count != count { return nil }
  return out
}

/// A count or FID from JavaScript as an unsigned value, or nil if it's out of range, rather
/// than a trap on a negative number.
private func unsigned<T: FixedWidthInteger & UnsignedInteger>(_ n: Int, min: T = 0) -> T? {
  guard n >= 0, let v = T(exactly: n), v >= min else { return nil }
  return v
}

/// The same fingerprint `protocol`'s `keyFingerprint` shows: 80 bits in five groups.
private func fingerprint(_ key: Data) -> String {
  let h = key.prefix(10).map { String(format: "%02X", $0) }.joined()
  return stride(from: 0, to: 20, by: 4).map { i in
    String(h[h.index(h.startIndex, offsetBy: i)..<h.index(h.startIndex, offsetBy: i + 4)])
  }.joined(separator: "-")
}

final class VaultException: Exception, @unchecked Sendable {
  private let text: String
  init(_ text: String) {
    self.text = text
    super.init()
  }
  override var reason: String { text }
}

private func reason(of e: Error) -> String {
  if let h = e as? HeldError {
    switch h {
    case .noBiometrics: return "Turn on Face ID or Touch ID first: the vault keeps your recovery phrase only behind them."
    case .cancelled: return "Cancelled."
    case .lockedOut: return "Face ID is locked after too many tries. Unlock the phone with its passcode, then try again."
    case .invalidated: return "Face ID or Touch ID changed since your recovery phrase was saved, so the vault removed it. Try again and enter the phrase."
    case .keychain(let status): return "The Keychain refused (\(status)). Unlock the phone and try again."
    }
  }
  if let v = e as? VaultError {
    switch v {
    case .Refused(let reason): return reason
    case .InvalidPhrase: return "That isn't a valid recovery phrase."
    case .NoMatchingAccount: return "This phrase doesn't hold the account's custody address. Check that it's the phrase for this account."
    }
  }
  if let s = e as? StoreError {
    switch s {
    case .noPasscode: return "Set a passcode on this phone first: the app key is stored only while the phone has one."
    case .keychain(let status): return "The Keychain refused (\(status))."
    case .corrupt: return "The stored key is unreadable. Sign in again."
    case .newerFormat: return "This phone's key was saved by a newer version of the app. Update the app."
    }
  }
  return "\(e)"
}

/// A failed vault operation; cancelling, at the sheet or at Face ID, is `ERR_CANCELLED`.
private func reject(_ promise: Promise, _ error: Error) {
  if case HeldError.cancelled = error { return promise.reject("ERR_CANCELLED", "Cancelled.") }
  promise.reject(VaultException(reason(of: error)))
}

public class WarpstackVaultModule: Module {
  private let store = AppKeyStore(account: "current")
  /// A renewal's replacement key, waiting for the vault's approval.
  private let next = AppKeyStore(account: "next")
  /// Keychain changes happen one at a time.
  private let lock = NSLock()
  private var sheetOpen = false
  /// The phrase typed by `enterPhrase`, waiting for its sign-in's approval until `until`. Main queue only.
  private var entered: (buffer: PhraseBuffer, until: Date)?
  private static let enteredSeconds: TimeInterval = 5 * 60
  private var backgroundObserver: NSObjectProtocol?
  /// Counts the times the app left the foreground, so a phrase read before one is never kept after it.
  private var backgrounded = 0

  private func forgetEntered() {
    entered?.buffer.clear()
    entered = nil
  }

  /// The waiting phrase, now the caller's to wipe, or nil if there's none or it expired.
  private func takeEntered() -> PhraseBuffer? {
    guard let e = entered else { return nil }
    entered = nil
    guard e.until > Date() else {
      e.buffer.clear()
      return nil
    }
    return e.buffer
  }

  private func locked<T>(_ f: () throws -> T) throws -> T {
    lock.lock()
    defer { lock.unlock() }
    return try f()
  }

  private func stateDict(_ s: AppKeyState) -> [String: Any] {
    var out: [String: Any] = ["publicKey": s.publicKey, "fid": s.fid.map { Int($0) as Any } ?? NSNull()]
    if let p = s.pending {
      out["pending"] = ["fid": Int(p.fid), "nonce": Int(p.nonce), "deadline": Int(p.deadline), "custody": p.custody]
    }
    return out
  }

  /// The renewal key waiting for approval, if `cur` is registered and one is stored for its FID.
  /// An unreadable one counts as none: nothing has registered it, and the next renewal replaces
  /// it. One with the current key's own bytes is what's left of a finished renewal. The caller
  /// wipes the seed.
  private func renewal(of cur: AppKeyState) -> (seed: Data, state: AppKeyState)? {
    guard let fid = cur.fid, var n = try? self.next.load() else { return nil }
    guard n.state.fid == nil, n.state.pending?.fid == fid, let key = unhex(n.state.publicKey, count: 32),
          key != unhex(cur.publicKey, count: 32) else {
      n.seed.resetBytes(in: 0..<n.seed.count)
      return nil
    }
    return n
  }

  /// Signs `op` after the native sheet. With a phrase held for `fid` and `custody`, and `useHeld`,
  /// the sheet only confirms and Face ID opens the held phrase. With `useEntered` and a phrase
  /// waiting from `enterPhrase`, the sheet only confirms and signs with that. Otherwise the
  /// person types the phrase into the sheet. Either way Rust checks a typed phrase and finds the
  /// custody account, the vault signs, and only then is the phrase held. The phrase stays in
  /// Rust's buffer or in `Data` that is wiped, never a Swift string. Runs on the main queue; the
  /// signing runs off it.
  private func custodyApproval(op: CustodyOp, fid: UInt64, custody: Data, useHeld: Bool, useEntered: Bool = false, promise: Promise, done: @escaping (CustodyApproval) -> [String: Any]?) {
    let text: SheetText
    do {
      text = try describe(op: op)
    } catch {
      return reject(promise, error)
    }
    guard HeldStore.biometricsReady() else { return reject(promise, HeldError.noBiometrics) }
    guard !sheetOpen, let top = appContext?.utilities?.currentViewController() else {
      promise.reject(VaultException("The vault is already open."))
      return
    }
    let finish = { (approval: CustodyApproval) in
      if let out = done(approval) { promise.resolve(out) } else { promise.reject(VaultException("The vault signed something else.")) }
    }
    let biometry = HeldStore.biometryName()
    let meta = useHeld ? HeldStore.peek() : nil
    if let meta, meta.fid == fid, meta.custody == custody {
      sheetOpen = true
      let note = "Your recovery phrase is kept on this phone, behind \(biometry). \(biometry) opens it for this signature only."
      let sheet = VaultSheet(heading: text.heading, message: text.body, actionTitle: text.action, note: note, phrase: nil) { [weak self] approved in
        self?.sheetOpen = false
        guard approved else { return promise.reject("ERR_CANCELLED", "Cancelled.") }
        HeldStore.authenticate(reason: text.heading) { result in
          switch result {
          case .failure(let e): reject(promise, e)
          case .success(let context):
            DispatchQueue.global(qos: .userInitiated).async {
              defer { context.invalidate() }
              do {
                var phrase = try HeldStore.load(context: context)
                defer { phrase.resetBytes(in: 0..<phrase.count) }
                finish(try approveCustody(held: phrase, accountIndex: meta.index, op: op, now: farcasterNow()))
              } catch {
                reject(promise, error)
              }
            }
          }
        }
      }
      top.present(sheet, animated: true)
      return
    }
    /// Signs with a typed phrase and then holds it, off the main queue; the buffer is wiped either way.
    let signTyped = { (buffer: PhraseBuffer) in
      DispatchQueue.global(qos: .userInitiated).async {
        defer { buffer.clear() }
        do {
          // Wiped in place: a `var` copy of `held.phrase` would share its bytes until written,
          // and wiping that copy would leave these.
          var held = try holdPhrase(phrase: buffer, custody: custody)
          defer { held.phrase.resetBytes(in: 0..<held.phrase.count) }
          let approval = try approveCustody(held: held.phrase, accountIndex: held.accountIndex, op: op, now: farcasterNow())
          // Held only once it has signed: a phrase that can't sign this is never stored.
          try HeldStore.save(phrase: held.phrase, meta: HeldMeta(index: held.accountIndex, fid: fid, custody: custody))
          finish(approval)
        } catch {
          reject(promise, error)
        }
      }
    }
    sheetOpen = true
    // An expired phrase from `enterPhrase` is wiped, never used.
    if useEntered, let e = entered, e.until <= Date() { forgetEntered() }
    if useEntered, entered != nil {
      let note = "The vault signs with the recovery phrase you just typed, then keeps it on this phone behind \(biometry) until you sign out."
      let sheet = VaultSheet(heading: text.heading, message: text.body, actionTitle: text.action, note: note, phrase: nil) { [weak self] approved in
        self?.sheetOpen = false
        // Taken only now, so leaving the app while the sheet was open still wiped it.
        let buffer = self?.takeEntered()
        guard approved else {
          buffer?.clear()
          return promise.reject("ERR_CANCELLED", "Cancelled.")
        }
        guard let buffer else {
          return promise.reject(VaultException("The vault cleared your recovery phrase because you left the app or it waited over five minutes. Approve again to type it."))
        }
        signTyped(buffer)
      }
      top.present(sheet, animated: true)
      return
    }
    let note = "The vault checks your recovery phrase, signs, and keeps it on this phone behind \(biometry) until you sign out, so you won't type it again here."
    let buffer = PhraseBuffer(length: 24)
    let sheet = VaultSheet(heading: text.heading, message: text.body, actionTitle: text.action, note: note, phrase: buffer) { [weak self] approved in
      self?.sheetOpen = false
      guard approved else {
        buffer.clear()
        return promise.reject("ERR_CANCELLED", "Cancelled.")
      }
      signTyped(buffer)
    }
    top.present(sheet, animated: true)
  }

  public func definition() -> ModuleDefinition {
    Name("WarpstackVault")

    // A phrase typed for a sign-in never waits in the background.
    OnCreate {
      // The module lives as long as the app; the observer goes with it in OnDestroy.
      self.backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
        self.backgrounded += 1
        self.forgetEntered()
      }
    }

    OnDestroy {
      if let o = self.backgroundObserver { NotificationCenter.default.removeObserver(o) }
      DispatchQueue.main.async { self.forgetEntered() }
    }

    /// Starts a sign-in: the person types the recovery phrase into the vault's sheet, and
    /// JavaScript gets back only the addresses of its first ten accounts, in order, to look up
    /// which FID it owns. The phrase waits here for that sign-in's `approveKeyAdd`.
    AsyncFunction("enterPhrase") { (promise: Promise) in
      guard HeldStore.biometricsReady() else { return reject(promise, HeldError.noBiometrics) }
      guard !self.sheetOpen, let top = self.appContext?.utilities?.currentViewController() else {
        promise.reject(VaultException("The vault is already open."))
        return
      }
      self.forgetEntered()
      self.sheetOpen = true
      let buffer = PhraseBuffer(length: 24)
      let sheet = VaultSheet(
        heading: "Sign in with your recovery phrase",
        message: "Type your Farcaster recovery phrase. The vault reads it here to find your account: the app gets only the addresses it controls, never the phrase.",
        actionTitle: "Continue",
        note: "Next, the vault shows the account it found and asks you to approve a key for this phone. Leaving the app clears the phrase.",
        phrase: buffer
      ) { approved in
        self.sheetOpen = false
        guard approved else {
          buffer.clear()
          return promise.reject("ERR_CANCELLED", "Cancelled.")
        }
        let generation = self.backgrounded
        DispatchQueue.global(qos: .userInitiated).async {
          do {
            let addresses = try custodyAddresses(phrase: buffer)
            DispatchQueue.main.async {
              // The app may have left the foreground, and even come back, while Rust derived them.
              guard self.backgrounded == generation, UIApplication.shared.applicationState != .background else {
                buffer.clear()
                return promise.reject(VaultException("You left the app, so the vault cleared your phrase. Start again."))
              }
              let ttl = WarpstackVaultModule.enteredSeconds
              self.entered = (buffer, Date().addingTimeInterval(ttl))
              // Wiped after five minutes even if no approval ever comes for it.
              DispatchQueue.main.asyncAfter(deadline: .now() + ttl) {
                if self.entered?.buffer === buffer { self.forgetEntered() }
              }
              promise.resolve(addresses.map(hex))
            }
          } catch {
            buffer.clear()
            reject(promise, error)
          }
        }
      }
      top.present(sheet, animated: true)
    }.runOnQueue(.main)

    /// Wipes the phrase waiting from `enterPhrase`: no account matched, or the person stopped.
    AsyncFunction("forgetPhrase") {
      self.forgetEntered()
    }.runOnQueue(.main)

    /// The stored account, or nil, with the renewal key waiting for approval as `next`. An
    /// unreadable item reads as no key but stays in place until a new sign-in replaces it; a
    /// locked Keychain or a newer record is an error.
    AsyncFunction("current") { () throws -> [String: Any]? in
      try self.locked {
        do {
          guard var cur = try self.store.load() else { return nil }
          cur.seed.resetBytes(in: 0..<cur.seed.count)
          var out = self.stateDict(cur.state)
          if var n = self.renewal(of: cur.state), let p = n.state.pending {
            n.seed.resetBytes(in: 0..<n.seed.count)
            out["next"] = ["publicKey": n.state.publicKey, "pending": ["fid": Int(p.fid), "nonce": Int(p.nonce), "deadline": Int(p.deadline), "custody": p.custody]]
          }
          return out
        } catch StoreError.corrupt {
          return nil
        } catch {
          throw VaultException(reason(of: error))
        }
      }
    }

    /// Makes a new, unregistered key for a sign-in. While a registered key exists, it makes
    /// that key's replacement for a renewal instead, for the same FID, and leaves it in place.
    AsyncFunction("create") { (fid: Int, nonce: Int, deadline: Int, custody: String) throws -> String in
      guard let fid: UInt64 = unsigned(fid, min: 1), let nonce: UInt32 = unsigned(nonce), let deadline: UInt32 = unsigned(deadline, min: 1),
            unhex(custody, count: 20) != nil else {
        throw VaultException("Bad sign-in request.")
      }
      return try self.locked {
        // Replaces nothing it can't read: only no key, a pending one, or an unreadable item.
        var slot = self.store
        do {
          if var cur = try self.store.load() {
            cur.seed.resetBytes(in: 0..<cur.seed.count)
            if let signedIn = cur.state.fid {
              guard signedIn == fid else { throw VaultException("This phone is signed in as FID \(signedIn). Sign out first.") }
              slot = self.next
            }
          }
        } catch StoreError.corrupt {
          // Nothing in it can sign; the new key takes its place.
        } catch let e as VaultException {
          throw e
        } catch {
          throw VaultException(reason(of: error))
        }
        // A renewal key belongs to a registered key, and so does a held phrase: a new sign-in
        // starts without either, so it always takes the phrase.
        if slot === self.store {
          self.next.delete()
          HeldStore.delete()
        }
        var seed = Data(count: 32)
        let status = seed.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        defer { seed.resetBytes(in: 0..<32) }
        guard status == errSecSuccess else { throw VaultException("No randomness available.") }
        let publicKey = hex(try appKeyPublicKey(seedBytes: seed))
        let pending = PendingSignIn(fid: fid, nonce: nonce, deadline: deadline, custody: custody.lowercased())
        do {
          try slot.save(seed: seed, state: AppKeyState(publicKey: publicKey, fid: nil, pending: pending))
        } catch {
          throw VaultException(reason(of: error))
        }
        return publicKey
      }
    }

    /// Marks the key registered once its `KEY_ADD` has merged. A renewal key takes the current
    /// key's place in one write, and the current key is forgotten.
    AsyncFunction("activate") { (publicKey: String, fid: Int) throws in
      guard let fid: UInt64 = unsigned(fid, min: 1), let key = unhex(publicKey, count: 32) else { throw VaultException("Bad key.") }
      try self.locked {
        guard var cur = try self.store.load() else { throw VaultException("The key changed. Start again.") }
        defer { cur.seed.resetBytes(in: 0..<cur.seed.count) }
        do {
          if unhex(cur.state.publicKey, count: 32) == key, cur.state.fid == nil, cur.state.pending?.fid == fid {
            try self.store.save(seed: cur.seed, state: AppKeyState(publicKey: cur.state.publicKey, fid: fid, pending: nil))
            return
          }
          guard cur.state.fid == fid, var n = self.renewal(of: cur.state), unhex(n.state.publicKey, count: 32) == key else {
            throw VaultException("The key changed. Start again.")
          }
          defer { n.seed.resetBytes(in: 0..<n.seed.count) }
          try self.store.save(seed: n.seed, state: AppKeyState(publicKey: n.state.publicKey, fid: fid, pending: nil))
          // If this fails, what's left has the current key's bytes and reads as no renewal.
          self.next.delete()
        } catch let e as VaultException {
          throw e
        } catch {
          throw VaultException(reason(of: error))
        }
      }
    }

    /// Forgets the key, if it's still the one named: the current key, with any renewal key
    /// waiting on it and the held phrase, or just the renewal key. An unreadable item goes too;
    /// a Keychain that can't be read, or a newer record, is left alone.
    AsyncFunction("clear") { (publicKey: String) throws in
      guard let key = unhex(publicKey, count: 32) else { throw VaultException("Bad key.") }
      try self.locked {
        do {
          if var cur = try self.store.load() {
            cur.seed.resetBytes(in: 0..<cur.seed.count)
            if unhex(cur.state.publicKey, count: 32) != key {
              if var n = try? self.next.load() {
                n.seed.resetBytes(in: 0..<n.seed.count)
                if unhex(n.state.publicKey, count: 32) == key { self.next.delete() }
              }
              return
            }
          }
        } catch StoreError.corrupt {
          // Nothing in it can sign.
        } catch {
          throw VaultException(reason(of: error))
        }
        self.store.delete()
        self.next.delete()
        HeldStore.delete()
      }
    }

    /// Signs `MessageData` bytes with the app key for one purpose, which Rust checks.
    AsyncFunction("sign") { (publicKey: String, purpose: String, data: String) throws -> [String: String] in
      guard let bytes = unhex(data), bytes.count <= 2_048, let key = unhex(publicKey, count: 32) else { throw VaultException("Bad message.") }
      // The current key, or for its own KEY_ADD only, the renewal key waiting on it.
      guard var cur = try self.locked({ () throws -> (seed: Data, state: AppKeyState)? in
        guard var c = try self.store.load() else { return nil }
        if unhex(c.state.publicKey, count: 32) == key || purpose != "ownKeyAdd" { return c }
        c.seed.resetBytes(in: 0..<c.seed.count)
        return self.renewal(of: c.state)
      }) else { throw VaultException("The key changed. Sign in again.") }
      defer { cur.seed.resetBytes(in: 0..<cur.seed.count) }
      guard unhex(cur.state.publicKey, count: 32) == key else { throw VaultException("The key changed. Sign in again.") }
      let p: SignPurpose
      switch (purpose, cur.state.fid) {
      // Its own KEY_ADD only for the FID its pending sign-in is for.
      case ("ownKeyAdd", nil):
        guard let pending = cur.state.pending else { throw VaultException("There's no sign-in waiting. Start again.") }
        p = .ownKeyAdd(fid: pending.fid)
      case ("posting", let fid?): p = .posting(fid: fid)
      case ("selfRemove", let fid?): p = .selfRemove(fid: fid)
      case ("custodyRemove", let fid?): p = .custodyRemove(fid: fid)
      default: throw VaultException("The app key doesn't sign this now.")
      }
      do {
        let s = try appKeySign(seedBytes: cur.seed, purpose: p, data: bytes)
        return ["hash": hex(s.hash), "signature": hex(s.signature)]
      } catch {
        throw VaultException(reason(of: error))
      }
    }

    /// Signs a session challenge with the registered app key. Rust builds the bytes from the
    /// origin and the 32-byte nonce, so JavaScript can't choose what the key signs.
    AsyncFunction("signSession") { (publicKey: String, origin: String, nonce: String) throws -> String in
      guard let nonceBytes = unhex(nonce, count: 32), origin.utf8.count <= 255, let key = unhex(publicKey, count: 32) else {
        throw VaultException("Bad session challenge.")
      }
      guard var cur = try self.locked({ try self.store.load() }) else { throw VaultException("The key changed. Sign in again.") }
      defer { cur.seed.resetBytes(in: 0..<cur.seed.count) }
      guard unhex(cur.state.publicKey, count: 32) == key, cur.state.fid != nil else {
        throw VaultException("The key changed. Sign in again.")
      }
      do {
        return hex(try appKeySignSession(seedBytes: cur.seed, origin: origin, nonce: nonceBytes))
      } catch {
        throw VaultException(reason(of: error))
      }
    }

    /// The vault's approval of this phone's pending key, or of the renewal key waiting on the
    /// current one, after the native sheet.
    AsyncFunction("approveKeyAdd") { (promise: Promise) in
      // Only the public key and the pending sign-in leave the store here; the vault never gets the seed.
      let waiting: (state: AppKeyState, renewing: Bool)? = try? self.locked {
        guard var cur = try self.store.load() else { return nil }
        cur.seed.resetBytes(in: 0..<cur.seed.count)
        if cur.state.fid == nil { return (cur.state, false) }
        guard var n = self.renewal(of: cur.state) else { return nil }
        n.seed.resetBytes(in: 0..<n.seed.count)
        return (n.state, true)
      }
      guard let w = waiting, w.state.fid == nil, let p = w.state.pending, let custody = unhex(p.custody, count: 20),
            let key = unhex(w.state.publicKey, count: 32) else {
        promise.reject(VaultException("There's no sign-in waiting. Start again."))
        return
      }
      guard p.deadline > farcasterNow() else {
        promise.reject(VaultException("The sign-in expired. Start again."))
        return
      }
      let op = CustodyOp.addAppKey(fid: p.fid, key: key, custody: custody, nonce: p.nonce, deadline: p.deadline, renewal: w.renewing)
      // A sign-in signs with the phrase just typed, from `enterPhrase` or its own sheet; a
      // renewal uses the held one.
      self.custodyApproval(op: op, fid: p.fid, custody: custody, useHeld: w.renewing, useEntered: !w.renewing, promise: promise) { a in
        guard case let .keyAdd(custodySignature, metadata, scopes, ttl) = a else { return nil }
        return ["custodySignature": hex(custodySignature), "metadata": hex(metadata), "scopes": scopes.map { Int($0) }, "ttl": Int(ttl)]
      }
    }.runOnQueue(.main)

    /// The vault's custody removal of another of the account's keys, after the native sheet.
    AsyncFunction("approveKeyRemove") { (keyHex: String, custodyHex: String, nonce: Int, deadline: Int, promise: Promise) in
      guard var cur = try? self.store.load(), let fid = cur.state.fid else {
        promise.reject(VaultException("Sign in first."))
        return
      }
      cur.seed.resetBytes(in: 0..<cur.seed.count)
      guard let key = unhex(keyHex, count: 32), let custody = unhex(custodyHex, count: 20),
            let nonce: UInt32 = unsigned(nonce), let deadline: UInt32 = unsigned(deadline, min: 1) else {
        promise.reject(VaultException("Bad request."))
        return
      }
      // Compared as bytes: two spellings of one key are one key.
      guard key != unhex(cur.state.publicKey, count: 32) else {
        promise.reject(VaultException("Sign out to revoke this phone's own key."))
        return
      }
      let op = CustodyOp.removeKey(fid: fid, key: key, custody: custody, nonce: nonce, deadline: deadline)
      self.custodyApproval(op: op, fid: fid, custody: custody, useHeld: true, promise: promise) { a in
        guard case let .keyRemove(signature) = a else { return nil }
        return ["signature": hex(signature)]
      }
    }.runOnQueue(.main)
  }
}

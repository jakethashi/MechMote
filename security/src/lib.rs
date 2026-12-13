//! Profile 1. The FFI caller owns one aligned context per connection, serializes
//! calls, supplies fresh system entropy, and checks packet lengths before FFI.
#![cfg_attr(target_os = "none", no_std)]
use aes_gcm::{
    aead::{AeadInPlace, KeyInit},
    Aes128Gcm, Nonce, Tag,
};
use chacha20::{rand_core::SeedableRng, ChaCha20Rng};
use core::{mem, ptr, slice};
use sha2::Sha256;
use spake2plus::{
    ConfirmP, ConfirmV, Context, P256Sha256 as Suite, Prover, ProverSecret, ShareP, ShareV,
    SharedKey, Verifier, VerifierConfirming, VerifierRecord,
};
use zeroize::{Zeroize, Zeroizing};

#[cfg(target_os = "none")]
#[panic_handler]
fn abort(_: &core::panic::PanicInfo) -> ! {
    unsafe {
        core::arch::asm!("udf #0", options(noreturn));
    }
}

const CLIENT: &[u8] = b"iPhone";
const BOARD: &[u8] = b"MechMote";
const PROFILE: &[u8] = b"MechMote-1/P256-SHA256/AES128-GCM";
const LIMIT: u64 = 1 << 24;
const MAX_PAYLOAD: usize = 224;
fn secret(pin: &[u8; 6], salt: &[u8; 16]) -> Option<ProverSecret<Suite>> {
    if !pin.iter().all(u8::is_ascii_digit) {
        return None;
    }
    let mut input = Zeroizing::new([0u8; 44]);
    let mut offset = 0;
    for part in [pin.as_slice(), CLIENT, BOARD] {
        input[offset..offset + 8].copy_from_slice(&(part.len() as u64).to_le_bytes());
        offset += 8;
        input[offset..offset + part.len()].copy_from_slice(part);
        offset += part.len();
    }
    let mut output = Zeroizing::new([0u8; 80]);
    pbkdf2::pbkdf2_hmac::<Sha256>(&input[..offset], salt, 100_000, &mut output[..]);
    ProverSecret::from_pbkdf_output(&output[..]).ok()
}
fn context(bytes: &[u8]) -> Context<'_> {
    Context {
        context: bytes,
        prover_id: CLIENT,
        verifier_id: BOARD,
    }
}
fn transcript(salt: &[u8; 16]) -> [u8; PROFILE.len() + 16] {
    let mut v = [0; PROFILE.len() + 16];
    v[..PROFILE.len()].copy_from_slice(PROFILE);
    v[PROFILE.len()..].copy_from_slice(salt);
    v
}

struct Direction {
    material: [u8; 20],
    sequence: u64,
}
impl Drop for Direction {
    fn drop(&mut self) {
        self.material.zeroize();
    }
}
impl Direction {
    fn new(kdf: &hkdf::Hkdf<Sha256>, label: &[u8]) -> Self {
        let mut d = Self {
            material: [0; 20],
            sequence: 0,
        };
        kdf.expand(label, &mut d.material)
            .expect("fixed HKDF length");
        d
    }
    fn cipher_nonce(&self, n: u64) -> (Aes128Gcm, [u8; 12]) {
        let mut nonce = [0; 12];
        nonce[..4].copy_from_slice(&self.material[16..]);
        nonce[4..].copy_from_slice(&n.to_le_bytes());
        (
            Aes128Gcm::new_from_slice(&self.material[..16]).expect("AES-128 key length"),
            nonce,
        )
    }
}
enum Session {
    Idle,
    Client(Prover<Suite>),
    Board(VerifierConfirming<Suite>),
    Ready { tx: Direction, rx: Direction },
}
impl Session {
    fn ready(key: SharedKey<Suite>, client: bool) -> Self {
        let kdf = hkdf::Hkdf::<Sha256>::new(Some(PROFILE), key.as_bytes());
        let outbound = Direction::new(&kdf, b"phone to sensor");
        let inbound = Direction::new(&kdf, b"sensor to phone");
        let (tx, rx) = if client {
            (outbound, inbound)
        } else {
            (inbound, outbound)
        };
        Self::Ready { tx, rx }
    }
}
const _: () = assert!(size_of::<Session>() <= 1024 && align_of::<Session>() <= 16);
use core::mem::{align_of, size_of};

// Valid only on initialized, exclusively owned storage from mm_init.
unsafe fn session<'a>(p: *mut u8) -> &'a mut Session {
    &mut *p.cast::<Session>()
}
#[no_mangle]
pub unsafe extern "C" fn mm_init(p: *mut u8) {
    ptr::write(p.cast::<Session>(), Session::Idle);
}
#[no_mangle]
pub unsafe extern "C" fn mm_clear(p: *mut u8) {
    ptr::drop_in_place(p.cast::<Session>());
    slice::from_raw_parts_mut(p, 1024).zeroize();
    mm_init(p);
}
#[no_mangle]
pub extern "C" fn mm_valid_record(record: &[u8; 97]) -> bool {
    VerifierRecord::<Suite>::from_bytes(record).is_ok()
}
#[no_mangle]
pub unsafe extern "C" fn mm_record(pin: &[u8; 6], salt: &[u8; 16], record: &mut [u8; 97]) -> bool {
    record.zeroize();
    let Some(s) = secret(pin, salt) else {
        return false;
    };
    record.copy_from_slice(&s.verifier_record().to_bytes()[..]);
    true
}
#[no_mangle]
pub unsafe extern "C" fn mm_client_start(
    p: *mut u8,
    pin: &[u8; 6],
    salt: &[u8; 16],
    entropy: &[u8; 32],
    out: &mut [u8; 65],
) -> bool {
    mm_clear(p);
    let Some(s) = secret(pin, salt) else {
        return false;
    };
    let (state, share) = Prover::start(
        &s,
        &context(&transcript(salt)),
        &mut ChaCha20Rng::from_seed(*entropy),
    );
    *session(p) = Session::Client(state);
    out.copy_from_slice(share.as_bytes());
    true
}
#[no_mangle]
pub unsafe extern "C" fn mm_board_reply(
    p: *mut u8,
    record: &[u8; 97],
    salt: &[u8; 16],
    entropy: &[u8; 32],
    request: &[u8; 65],
    reply: &mut [u8; 97],
) -> bool {
    mm_clear(p);
    let (Ok(r), Ok(request)) = (
        VerifierRecord::<Suite>::from_bytes(record),
        ShareP::<Suite>::from_bytes(request),
    ) else {
        return false;
    };
    let (start, share) = Verifier::start(
        &r,
        &context(&transcript(salt)),
        &mut ChaCha20Rng::from_seed(*entropy),
    );
    let Ok((state, proof)) = start.receive(&request) else {
        return false;
    };
    reply[..65].copy_from_slice(share.as_bytes().as_slice());
    reply[65..].copy_from_slice(proof.as_bytes().as_slice());
    *session(p) = Session::Board(state);
    true
}
#[no_mangle]
pub unsafe extern "C" fn mm_client_finish(
    p: *mut u8,
    reply: &[u8; 97],
    proof: &mut [u8; 32],
) -> bool {
    let Session::Client(start) = mem::replace(session(p), Session::Idle) else {
        return false;
    };
    let (Ok(share), Ok(tag)) = (
        ShareV::from_bytes(&reply[..65]),
        ConfirmV::from_bytes(&reply[65..]),
    ) else {
        return false;
    };
    let Ok((confirm, key)) = start.receive(&share).and_then(|state| state.finish(&tag)) else {
        return false;
    };
    proof.copy_from_slice(confirm.as_bytes());
    *session(p) = Session::ready(key, true);
    true
}
#[no_mangle]
pub unsafe extern "C" fn mm_board_finish(p: *mut u8, proof: &[u8; 32]) -> bool {
    let Session::Board(state) = mem::replace(session(p), Session::Idle) else {
        return false;
    };
    let Ok(key) = ConfirmP::from_bytes(proof).and_then(|tag| state.finish(&tag)) else {
        return false;
    };
    *session(p) = Session::ready(key, false);
    true
}
// Frame = little-endian sequence (AAD), ciphertext, 16-byte tag.
// The caller supplies disjoint input/output with capacities given in the header.
#[no_mangle]
pub unsafe extern "C" fn mm_seal(
    p: *mut u8,
    input: *const u8,
    len: usize,
    out: *mut u8,
    cap: usize,
) -> usize {
    let Session::Ready { tx, .. } = session(p) else {
        return 0;
    };
    if len == 0 || len > MAX_PAYLOAD || cap < len + 24 || tx.sequence >= LIMIT {
        return 0;
    }
    tx.sequence += 1;
    let (cipher, nonce) = tx.cipher_nonce(tx.sequence);
    let data = slice::from_raw_parts_mut(out, len + 24);
    let (head, rest) = data.split_at_mut(8);
    head.copy_from_slice(&tx.sequence.to_le_bytes());
    let (body, tag) = rest.split_at_mut(len);
    body.copy_from_slice(slice::from_raw_parts(input, len));
    match cipher.encrypt_in_place_detached(Nonce::from_slice(&nonce), head, body) {
        Ok(t) => {
            tag.copy_from_slice(&t);
            len + 24
        }
        Err(_) => {
            data.zeroize();
            0
        }
    }
}
#[no_mangle]
pub unsafe extern "C" fn mm_open(
    p: *mut u8,
    input: *const u8,
    len: usize,
    out: *mut u8,
    cap: usize,
) -> usize {
    let Session::Ready { rx, .. } = session(p) else {
        return 0;
    };
    if len <= 24 || len > MAX_PAYLOAD + 24 || cap < len - 24 {
        return 0;
    }
    let data = slice::from_raw_parts(input, len);
    let (head, rest) = data.split_at(8);
    let seq = u64::from_le_bytes(head.try_into().expect("8 byte header"));
    if seq <= rx.sequence || seq > LIMIT {
        return 0;
    }
    let (body, tag) = rest.split_at(len - 24);
    let (cipher, nonce) = rx.cipher_nonce(seq);
    let mut scratch = Zeroizing::new([0u8; MAX_PAYLOAD]);
    scratch[..body.len()].copy_from_slice(body);
    if cipher
        .decrypt_in_place_detached(
            Nonce::from_slice(&nonce),
            head,
            &mut scratch[..body.len()],
            Tag::from_slice(tag),
        )
        .is_err()
    {
        return 0;
    }
    slice::from_raw_parts_mut(out, body.len()).copy_from_slice(&scratch[..body.len()]);
    rx.sequence = seq;
    body.len()
}

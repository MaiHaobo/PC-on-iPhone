// SPDX-License-Identifier: Apache-2.0
//
// On-device remote pairing for built-in StikJIT (iOS 27 and later).
//
// iOS 27 can pair with a computer it discovers on the local network, started
// from the iPhone: Settings > Privacy & Security > Developer Mode lists every
// `_remotepairing-pairable-host._tcp` service and asks for the code the host
// shows. This library lets PC on iPhone play that host for its own iPhone: it
// opens a TCP listener with a freshly generated host identity, hands the
// Bonjour details to the caller (which advertises them through mDNSResponder),
// and blocks until the iPhone finishes pairing or the caller cancels. The
// outcome is the standard RPPairing plist that StikJIT reads.
//
// The pairing protocol is idevice's `PairableHost` (MIT). This crate only
// wraps the listener and marshals data across a C ABI; see
// `poi_rppairing.h` for the functions exported here.

use std::ffi::{c_char, c_void, CStr, CString};
use std::net::{Ipv4Addr, TcpListener};
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use idevice::remote_pairing::{PairableHost, PairableHostInfo, RpPairingFile, RpPairingSocket};
use tokio::sync::Notify;
use tokio::task::JoinSet;

/// The computer model the iPhone shows for the peer it pairs with.
const HOST_MODEL: &str = "Mac17,7";

pub struct PoiPairing {
    port: u16,
    /// Bonjour instance name (the host identifier).
    service_name: CString,
    /// TXT entries the Bonjour advertisement must carry.
    txt: Vec<(CString, CString)>,
    /// Listener and host identity, taken by the first (and only) accept call.
    pending: Mutex<Option<PendingPairing>>,
    stop: Arc<StopSignal>,
}

struct PendingPairing {
    listener: TcpListener,
    pairing_file: RpPairingFile,
    host_info: PairableHostInfo,
}

struct StopSignal {
    stopped: AtomicBool,
    notify: Notify,
}

impl StopSignal {
    fn new() -> Self {
        StopSignal {
            stopped: AtomicBool::new(false),
            notify: Notify::new(),
        }
    }

    fn request(&self) {
        self.stopped.store(true, Ordering::SeqCst);
        self.notify.notify_one();
    }

    fn is_stopped(&self) -> bool {
        self.stopped.load(Ordering::SeqCst)
    }
}

/// Signature of the optional PIN callback (see `poi_rppairing_accept`).
pub type PoiPinCallback = Option<extern "C" fn(pin: *const c_char, context: *mut c_void)>;

#[derive(Clone, Copy)]
struct PinDelivery {
    callback: PoiPinCallback,
    context: *mut c_void,
}

// The context pointer is an opaque value owned by the caller and only ever
// passed back to the callback, on the accepting thread.
unsafe impl Send for PinDelivery {}
unsafe impl Sync for PinDelivery {}

impl PinDelivery {
    fn send_code(&self, code: String) {
        let (Some(callback), Ok(c_string)) = (self.callback, CString::new(code)) else {
            return;
        };
        callback(c_string.as_ptr(), self.context);
    }
}

fn store_error(out: *mut *mut c_char, message: impl Into<Vec<u8>>) {
    if out.is_null() {
        return;
    }
    let text = CString::new(message).unwrap_or_default();
    unsafe { *out = text.into_raw() };
}

/// Opens a pairing session with a fresh host identity and a listener on every
/// IPv4 interface. Returns NULL on failure and sets `*error` (release with
/// `poi_rppairing_string_free`).
///
/// # Safety
/// `name` must be a valid NUL-terminated C string and `error` NULL or writable.
#[no_mangle]
pub unsafe extern "C" fn poi_rppairing_new(
    name: *const c_char,
    error: *mut *mut c_char,
) -> *mut PoiPairing {
    if name.is_null() {
        store_error(error, "missing host name");
        return ptr::null_mut();
    }
    let name = match unsafe { CStr::from_ptr(name) }.to_str() {
        Ok(value) if !value.is_empty() => value,
        _ => {
            store_error(error, "invalid host name");
            return ptr::null_mut();
        }
    };

    let listener = match TcpListener::bind((Ipv4Addr::UNSPECIFIED, 0)) {
        Ok(listener) => listener,
        Err(e) => {
            store_error(error, format!("could not open a pairing port: {e}"));
            return ptr::null_mut();
        }
    };
    let port = match listener.local_addr() {
        Ok(addr) if listener.set_nonblocking(true).is_ok() => addr.port(),
        Ok(_) => {
            store_error(error, "could not configure the pairing port");
            return ptr::null_mut();
        }
        Err(e) => {
            store_error(error, format!("could not read the pairing port: {e}"));
            return ptr::null_mut();
        }
    };

    // A brand-new identity per attempt is deliberate: the iPhone offers pair
    // setup only to a host it does not know yet, and replaces its old record
    // for an identifier it has seen before.
    let pairing_file = RpPairingFile::generate(name);
    let host_info = PairableHostInfo::generate(name, HOST_MODEL);
    let identifier = pairing_file.identifier.clone();
    let txt = host_info
        .mdns_txt_records(&identifier)
        .into_iter()
        .filter_map(|(key, value)| Some((CString::new(key).ok()?, CString::new(value).ok()?)))
        .collect();

    let session = PoiPairing {
        port,
        service_name: CString::new(identifier).unwrap_or_default(),
        txt,
        pending: Mutex::new(Some(PendingPairing {
            listener,
            pairing_file,
            host_info,
        })),
        stop: Arc::new(StopSignal::new()),
    };
    Box::into_raw(Box::new(session))
}

/// TCP port the phone connects to (host byte order).
///
/// # Safety
/// `session` must be a pointer returned by `poi_rppairing_new`.
#[no_mangle]
pub unsafe extern "C" fn poi_rppairing_port(session: *const PoiPairing) -> u16 {
    if session.is_null() {
        return 0;
    }
    unsafe { &*session }.port
}

/// Bonjour service instance name to advertise; owned by the session.
///
/// # Safety
/// `session` must be a pointer returned by `poi_rppairing_new`.
#[no_mangle]
pub unsafe extern "C" fn poi_rppairing_service_name(session: *const PoiPairing) -> *const c_char {
    if session.is_null() {
        return ptr::null();
    }
    unsafe { &*session }.service_name.as_ptr()
}

/// Number of TXT entries to advertise.
///
/// # Safety
/// `session` must be a pointer returned by `poi_rppairing_new`.
#[no_mangle]
pub unsafe extern "C" fn poi_rppairing_txt_count(session: *const PoiPairing) -> usize {
    if session.is_null() {
        return 0;
    }
    unsafe { &*session }.txt.len()
}

/// TXT key at `index`, or NULL when the index is out of range. Owned by the
/// session.
///
/// # Safety
/// `session` must be a pointer returned by `poi_rppairing_new`.
#[no_mangle]
pub unsafe extern "C" fn poi_rppairing_txt_key(
    session: *const PoiPairing,
    index: usize,
) -> *const c_char {
    if session.is_null() {
        return ptr::null();
    }
    unsafe { &*session }
        .txt
        .get(index)
        .map_or(ptr::null(), |(key, _)| key.as_ptr())
}

/// TXT value at `index`, or NULL when the index is out of range. Owned by the
/// session.
///
/// # Safety
/// `session` must be a pointer returned by `poi_rppairing_new`.
#[no_mangle]
pub unsafe extern "C" fn poi_rppairing_txt_value(
    session: *const PoiPairing,
    index: usize,
) -> *const c_char {
    if session.is_null() {
        return ptr::null();
    }
    unsafe { &*session }
        .txt
        .get(index)
        .map_or(ptr::null(), |(_, value)| value.as_ptr())
}

enum Outcome {
    /// The phone finished pairing: the updated file and its device name.
    Paired(RpPairingFile, String),
    Cancelled,
    Failed(String),
}

/// Blocks until the iPhone pairs (0), pairing fails (1, `*error` set) or the
/// session is cancelled (2). On success `*out_plist` / `*out_len` hold the
/// RPPairing plist (release with `poi_rppairing_bytes_free`) and
/// `*out_device_name` the phone's name (release with
/// `poi_rppairing_string_free`). `pin_callback`, when given, runs on this
/// thread whenever a code has to be shown to the user. Call at most once per
/// session.
///
/// # Safety
/// `session` must come from `poi_rppairing_new`; each output pointer must be
/// writable or NULL.
#[no_mangle]
pub unsafe extern "C" fn poi_rppairing_accept(
    session: *const PoiPairing,
    pin_callback: PoiPinCallback,
    pin_context: *mut c_void,
    out_plist: *mut *mut u8,
    out_len: *mut usize,
    out_device_name: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    if session.is_null() {
        store_error(error, "no pairing session");
        return 1;
    }
    let session = unsafe { &*session };
    let pending = session
        .pending
        .lock()
        .ok()
        .and_then(|mut guard| guard.take());
    let Some(pending) = pending else {
        store_error(error, "this pairing session has already been used");
        return 1;
    };

    let runtime = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(runtime) => runtime,
        Err(e) => {
            store_error(error, format!("could not start the pairing runtime: {e}"));
            return 1;
        }
    };
    let delivery = PinDelivery {
        callback: pin_callback,
        context: pin_context,
    };

    match runtime.block_on(pair_with_phone(pending, &session.stop, delivery)) {
        Outcome::Paired(file, device_name) => {
            let bytes = file.to_bytes().into_boxed_slice();
            if !out_len.is_null() {
                unsafe { *out_len = bytes.len() };
            }
            if !out_plist.is_null() {
                unsafe { *out_plist = Box::into_raw(bytes) as *mut u8 };
            }
            if !out_device_name.is_null() {
                let name = CString::new(device_name).unwrap_or_default();
                unsafe { *out_device_name = name.into_raw() };
            }
            0
        }
        Outcome::Cancelled => 2,
        Outcome::Failed(message) => {
            store_error(error, message);
            1
        }
    }
}

async fn pair_with_phone(
    pending: PendingPairing,
    stop: &Arc<StopSignal>,
    delivery: PinDelivery,
) -> Outcome {
    let PendingPairing {
        listener,
        pairing_file,
        host_info,
    } = pending;
    let listener = match tokio::net::TcpListener::from_std(listener) {
        Ok(listener) => listener,
        Err(e) => return Outcome::Failed(format!("could not listen for the phone: {e}")),
    };
    if stop.is_stopped() {
        return Outcome::Cancelled;
    }

    let cancel = stop.clone();
    let pin_seen = Arc::new(AtomicBool::new(false));
    let work = async move {
        // Several connections may arrive before the real pairing starts (the
        // phone probes first). An attempt that fails before a PIN was shown
        // is therefore ignored and we keep listening; once the user has been
        // shown a code, a failure ends the session.
        let mut attempts = JoinSet::new();
        loop {
            tokio::select! {
                accepted = listener.accept() => {
                    let (stream, _) = match accepted {
                        Ok(accepted) => accepted,
                        Err(e) => return Outcome::Failed(format!("could not accept the phone's connection: {e}")),
                    };
                    let attempt_file = pairing_file.clone();
                    let attempt_host = host_info.clone();
                    let attempt_pin = pin_seen.clone();
                    attempts.spawn(async move {
                        match run_attempt(stream, attempt_file, attempt_host, delivery, attempt_pin).await {
                            Ok((file, name)) => Ok((file, name)),
                            Err(e) => Err(e),
                        }
                    });
                }
                joined = attempts.join_next() => {
                    match joined {
                        Some(Ok(Ok((file, device_name)))) => return Outcome::Paired(file, device_name),
                        Some(Ok(Err(e))) => {
                            if pin_seen.load(Ordering::SeqCst) {
                                return Outcome::Failed(e);
                            }
                            continue;
                        }
                        Some(Err(e)) => {
                            if pin_seen.load(Ordering::SeqCst) {
                                return Outcome::Failed(format!("pairing failed: {e}"));
                            }
                            continue;
                        }
                        None => continue,
                    }
                }
            }
        }
    };

    tokio::select! {
        biased;
        _ = cancel.notify.notified() => Outcome::Cancelled,
        outcome = work => outcome,
    }
}

async fn run_attempt(
    stream: tokio::net::TcpStream,
    mut pairing_file: RpPairingFile,
    host_info: PairableHostInfo,
    delivery: PinDelivery,
    pin_seen: Arc<AtomicBool>,
) -> Result<(RpPairingFile, String), String> {
    let mut host = PairableHost::new(RpPairingSocket::new_device(stream), host_info);
    let peer = host
        .accept(&mut pairing_file, move |pin| {
            pin_seen.store(true, Ordering::SeqCst);
            delivery.send_code(pin);
            async {}
        })
        .await
        .map_err(|e| e.to_string())?;
    Ok((pairing_file, peer.name))
}

/// Ends a running or future `poi_rppairing_accept` with result 2. Safe to
/// call from any thread, any number of times.
///
/// # Safety
/// `session` must be a pointer returned by `poi_rppairing_new`.
#[no_mangle]
pub unsafe extern "C" fn poi_rppairing_cancel(session: *const PoiPairing) {
    if session.is_null() {
        return;
    }
    unsafe { &*session }.stop.request();
}

/// Frees a session. Only call once `poi_rppairing_accept` has returned (or
/// was never called).
///
/// # Safety
/// `session` must be NULL or a pointer returned by `poi_rppairing_new`.
#[no_mangle]
pub unsafe extern "C" fn poi_rppairing_free(session: *mut PoiPairing) {
    if !session.is_null() {
        drop(unsafe { Box::from_raw(session) });
    }
}

/// Releases a plist buffer returned by `poi_rppairing_accept`.
///
/// # Safety
/// `bytes` / `len` must come from `poi_rppairing_accept`, or `bytes` be NULL.
#[no_mangle]
pub unsafe extern "C" fn poi_rppairing_bytes_free(bytes: *mut u8, len: usize) {
    if !bytes.is_null() {
        drop(unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(bytes, len)) });
    }
}

/// Releases a string returned by this library.
///
/// # Safety
/// `string` must be NULL or a string returned by this library.
#[no_mangle]
pub unsafe extern "C" fn poi_rppairing_string_free(string: *mut c_char) {
    if !string.is_null() {
        drop(unsafe { CString::from_raw(string) });
    }
}

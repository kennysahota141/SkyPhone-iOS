// Only the active paired screenshot session may consume a launch request.
// No caller-supplied bundle IDs, arguments, environment, or process controls.
mod quick_launch {
    use std::sync::Mutex;
    use std::time::{Duration, Instant};

    use tokio::sync::Notify;
    static WAKE: Notify = Notify::const_new();

    // Callback only schedules a Swift task. Never call back into SLOT synchronously.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_watch_launch(id: u64, callback: extern "C" fn(u64)) {
        if let Ok(mut slot) = SLOT.lock() {
            if let Some(r) = slot.2.as_mut().filter(|r| r.id == id && matches!(r.status, 0 | 2)) {
                r.callback = Some(callback);
                return;
            }
        }
        callback(id);
    }

    struct Request {
        callback: Option<extern "C" fn(u64)>,
        picked: Option<Instant>,
        finished: Option<Instant>,
        id: u64,
        target: Target,
        created: Instant,
        status: i32,
    }
    #[derive(Clone, Debug, PartialEq, Eq)]
    enum Target {
        Fixed(&'static str),
        DisplayName(String),
        Paste(String),
    }
    static SLOT: Mutex<(bool, u64, Option<Request>)> = Mutex::new((false, 0, None));

    pub(super) struct Owner;
    impl Owner {
        pub(super) fn register() -> Option<Self> {
            let mut slot = SLOT.lock().ok()?;
            if slot.0 { return None; }
            slot.0 = true;
            Some(Self)
        }

        fn next(&self) -> Option<(u64, Target)> {
            let mut slot = SLOT.lock().ok()?;
            let r = slot.2.as_mut()?;
            if r.status != 0 { return None; }
            if r.created.elapsed() > Duration::from_millis(1200) {
                r.status = -1;
                if let Some(wake) = r.callback.take() { wake(r.id); }
                return None;
            }
            r.picked = Some(Instant::now());
            r.status = 2;
            Some((r.id, r.target.clone()))
        }
    }
    impl Drop for Owner {
        fn drop(&mut self) {
            if let Ok(mut slot) = SLOT.lock() {
                slot.0 = false;
                if let Some(r) = slot.2.as_mut() {
                    if let Some(wake) = r.callback.take() { wake(r.id); }
                }
                slot.2 = None;
            }
        }
    }

    /// Start a fixed launch, returning zero when no session can accept it.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_begin(target: u32) -> u64 {
        let bundle = match target {
            1 => "com.apple.mobiletimer",
            2 => "com.spotify.client",
            3 => "com.apple.Maps",
            _ => return 0,
        };
        enqueue(Target::Fixed(bundle))
    }

    // iOS can prefix localized names with a direction mark (e.g. WhatsApp).
    // Speech may insert word spaces. See resolve for near matches.
    fn display_key(name: &str) -> String {
        name.chars()
            .filter(|c| !c.is_whitespace() && !matches!(*c, '\u{200e}' | '\u{200f}'))
            .flat_map(char::to_lowercase)
            .collect()
    }

    // Names on this phone, in memory only. The worker restarts at every app
    // switch, and listing hundreds of apps can take seconds, so keep them here.
    type Names = std::collections::HashMap<String, Option<String>>;
    static NAMES: Mutex<Option<(tokio::time::Instant, Names)>> = Mutex::new(None);

    // A known name, and whether the list is too recent to be worth reading again.
    fn cached(key: &str) -> (Option<String>, bool) {
        let Ok(names) = NAMES.lock() else { return (None, false) };
        let Some((at, names)) = names.as_ref() else { return (None, false) };
        let age = at.elapsed();
        let bundle = (age < Duration::from_secs(600)).then(|| resolve(names, key)).flatten();
        (bundle.map(str::to_owned), age < Duration::from_secs(10))
    }

    fn remember(names: Option<Names>) {
        if let Ok(mut slot) = NAMES.lock() { *slot = names.map(|names| (tokio::time::Instant::now(), names)); }
    }

    fn loose_key(name: &str) -> String {
        name.chars().filter(|c| c.is_alphanumeric()).flat_map(char::to_lowercase).collect()
    }

    fn distance(a: &str, b: &str) -> usize {
        let b: Vec<char> = b.chars().collect();
        let mut row: Vec<usize> = (0..=b.len()).collect();
        for (i, x) in a.chars().enumerate() {
            let mut diagonal = row[0];
            row[0] = i + 1;
            for (j, y) in b.iter().enumerate() {
                let next = (row[j] + 1).min(row[j + 1] + 1).min(diagonal + usize::from(x != *y));
                diagonal = row[j + 1];
                row[j + 1] = next;
            }
        }
        row[b.len()]
    }

    // Speech rarely matches a display name exactly ("What's app", "Tick tock").
    // An exact name wins. Otherwise accept a near match only if it is the sole one.
    fn resolve<'a>(names: &'a Names, key: &str) -> Option<&'a str> {
        if let Some(entry) = names.get(key) { return entry.as_deref(); }
        let wanted = loose_key(key);
        let length = wanted.chars().count();
        if length < 3 { return None; }
        let sole = |accept: &dyn Fn(&str) -> bool| -> Result<Option<&'a str>, ()> {
            let mut found = None;
            for (name, bundle) in names {
                if !accept(&loose_key(name)) { continue; }
                if found.is_some() { return Err(()); }
                let Some(bundle) = bundle.as_deref() else { return Err(()) };
                found = Some(bundle);
            }
            Ok(found)
        };
        let slack = if length >= 8 { 2 } else if length >= 5 { 1 } else { 0 };
        let tiers: [&dyn Fn(&str) -> bool; 3] = [
            &|name| name == wanted,
            &|name| length >= 4 && name.starts_with(&wanted),
            &|name| slack > 0 && distance(name, &wanted) <= slack,
        ];
        for tier in tiers {
            match sole(tier) {
                Ok(None) => {}
                Ok(found) => return found,
                Err(()) => return None,
            }
        }
        None
    }

    /// Queue an installed-app lookup by display name.
    ///
    /// The caller must supply a readable buffer of `length` bytes.
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn skydive_launch_begin_named(name: *const u8, length: usize) -> u64 {
        if name.is_null() || !(1..=160).contains(&length) { return 0; }
        // Copy the validated name before the caller's buffer goes out of scope.
        let bytes = unsafe { std::slice::from_raw_parts(name, length) };
        let Ok(name) = std::str::from_utf8(bytes) else { return 0 };
        let name = name.trim();
        if name.is_empty() || name.chars().any(|c| c.is_control() || c == '[' || c == ']') {
            return 0;
        }
        let key = display_key(name);
        if key.is_empty() { return 0; }
        enqueue(Target::DisplayName(key))
    }

    /// # Safety
    /// The caller provides length readable UTF-8 bytes for this call only.
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn skyphone_stage_text(bytes: *const u8, length: usize) -> u64 {
        if bytes.is_null() || !(1..=4096).contains(&length) { return 0; }
        let Ok(text) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(bytes, length) }) else { return 0 };
        if text.chars().any(char::is_control) { return 0; }
        enqueue(Target::Paste(text.to_owned()))
    }

    fn enqueue(target: Target) -> u64 {
        let Ok(mut slot) = SLOT.lock() else { return 0 };
        if !slot.0 || slot.2.is_some() { return 0; }
        slot.1 = slot.1.wrapping_add(1).max(1);
        slot.2 = Some(Request { callback: None, id: slot.1, target, created: Instant::now(), status: 0, picked: None, finished: None });
        WAKE.notify_one();
        slot.1
    }

    /// Zero pending, one accepted, negative on failure or no unique app match.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_poll(id: u64, clear: bool) -> i32 {
        let Ok(mut slot) = SLOT.lock() else { return -1 };
        let Some(r) = slot.2.as_ref().filter(|r| r.id == id) else { return -1 };
        let status = r.status;
        if clear { slot.2 = None; }
        if status == 2 { 0 } else { status }
    }

    pub(super) fn finish(id: u64, status: i32) {
        if let Ok(mut slot) = SLOT.lock() {
            if let Some(r) = slot.2.as_mut().filter(|r| r.id == id) {
                r.finished = Some(Instant::now());
                r.status = status;
                if let Some(wake) = r.callback.take() { wake(r.id); }
            }
        }
    }

    /// Only advertise the app service when this phone exposes it.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_available() -> bool {
        SLOT.lock().is_ok_and(|slot| slot.0)
    }

    /// Monotonic queue or service time. No app identifiers are recorded.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_ms(id: u64, service: bool) -> i32 {
        let Ok(slot) = SLOT.lock() else { return -1 };
        let Some(r) = slot.2.as_ref().filter(|r| r.id == id) else { return -1 };
        let Some(picked) = r.picked else { return -1 };
        let elapsed = if service {
            r.finished.unwrap_or_else(Instant::now).duration_since(picked)
        } else { picked.duration_since(r.created) };
        elapsed.as_millis().min(i32::MAX as u128) as i32
    }

    pub(super) async fn serve(mut adapter: super::tcp::handle::AdapterHandle,
                              mut handshake: super::RsdHandshake) {
        use idevice::{RsdService, core_device::AppServiceClient};
        use tokio::time::timeout;
        if super::require_prepared_service(&handshake, &AppServiceClient::rsd_service_name()).is_err() {
            return std::future::pending().await;
        }
        let Some(owner) = Owner::register() else { return std::future::pending().await };
        let mut client = None;
        loop {
            // Prewarm when first polled. Never replay a possibly delivered
            // command. Discard an interrupted XPC stream before the next use.
            if client.is_none() {
                client = timeout(Duration::from_millis(850),
                    AppServiceClient::connect_rsd(&mut adapter, &mut handshake)).await.ok().and_then(Result::ok);
            }
            WAKE.notified().await;
            let Some((id, target)) = owner.next() else { continue };
            if let Target::Paste(text) = &target {
                let staged = timeout(Duration::from_secs(6),
                    super::stage_text(&mut adapter, &mut handshake, id, text)).await;
                if skydive_launch_poll(id, false) == 0 {
                    finish(id, if matches!(staged, Ok(Ok(()))) { 1 } else { -2 });
                }
                continue;
            }
            let Some(active) = client.as_mut() else {
                finish(id, -2);
                continue;
            };
            let status = async {
                let bundle = match &target {
                    Target::Paste(_) => unreachable!(),
                    Target::Fixed(bundle) => (*bundle).to_owned(),
                    Target::DisplayName(name) => {
                        let (mut known, recent) = cached(name);
                        if known.is_none() && !recent {
                            let listed = timeout(Duration::from_secs(8),
                                active.list_apps(false, true, false, false, true)).await;
                            let Ok(Ok(installed)) = listed else { return -2 };
                            // Preserve ambiguity between apps with the same name.
                            let mut names = Names::new();
                            for app in installed {
                                if app.is_hidden || app.is_internal || app.is_app_clip { continue; }
                                names.entry(display_key(&app.name))
                                    .and_modify(|entry| *entry = None)
                                    .or_insert(Some(app.bundle_identifier));
                            }
                            remember(Some(names));
                            known = cached(name).0;
                        }
                        let Some(bundle) = known else { return -5 };
                        bundle
                    }
                };
                // The request may have expired or been cancelled during lookup.
                if skydive_launch_poll(id, false) != 0 { return -1; }
                match timeout(Duration::from_millis(2500),
                    active.launch_application(&bundle, &[], false, false, None, None, None)).await {
                    Ok(Ok(_)) => 1,
                    Ok(Err(_)) => -3,
                    Err(_) => -4,
                }
            }.await;
            if matches!(status, -2 | -3 | -4) { client = None; }
            // A rejected launch can mean the app was removed or replaced.
            if status == -3 { remember(None); }
            finish(id, status);
        }
    }

    #[cfg(test)]
    #[test]
    fn spoken_names() {
        let mut names = Names::new();
        for name in ["YouTube", "\u{200e}WhatsApp", "TikTok", "Subway Runner", "Call of Duty®", "Notes", "Google",
                     "Google Translate", "Google Maps", "Cash App", "Snapchat", "TV"] {
            names.insert(display_key(name), Some(name.to_owned()));
        }
        names.insert(display_key("Mail"), None);
        let find = |spoken: &str| resolve(&names, &display_key(spoken)).map(|n| n.trim_start_matches('\u{200e}').to_owned());
        for (spoken, app) in [("you tube", "YouTube"), ("What's app", "WhatsApp"), ("tik tok", "TikTok"),
                              ("subway", "Subway Runner"), ("call of duty", "Call of Duty®"), ("google", "Google"),
                              ("cash app", "Cash App"), ("snap chats", "Snapchat"), ("tv", "TV")] {
            assert_eq!(find(spoken).as_deref(), Some(app), "{spoken}");
        }
        for unclear in ["goog", "mail", "xy", "this", "camera"] { assert_eq!(find(unclear), None, "{unclear}"); }
    }

    #[cfg(test)]
    #[test]
    fn scoped_requests() {
        use std::sync::atomic::{AtomicU64, Ordering};
        static NOTIFIED: AtomicU64 = AtomicU64::new(0);
        extern "C" fn wake(id: u64) { NOTIFIED.store(id, Ordering::SeqCst); }
        assert_eq!(skydive_launch_begin(1), 0);
        let owner = Owner::register().unwrap();
        assert!(Owner::register().is_none());
        assert!(skydive_launch_available());
        let rt = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
        rt.block_on(async {
            let id = skydive_launch_begin(3);
            tokio::time::timeout(Duration::from_millis(50), WAKE.notified()).await.unwrap();
            assert_eq!(owner.next(), Some((id, Target::Fixed("com.apple.Maps"))));
            skydive_watch_launch(id, wake);
            assert_eq!(NOTIFIED.load(Ordering::SeqCst), 0);
            finish(id, 1);
            assert_eq!(NOTIFIED.swap(0, Ordering::SeqCst), id);
            skydive_watch_launch(id, wake);
            assert_eq!(NOTIFIED.swap(0, Ordering::SeqCst), id);
            assert!(skydive_launch_ms(id, false) >= 0 && skydive_launch_ms(id, true) >= 0);
            skydive_launch_poll(id, true);
        });
        assert_eq!(skydive_launch_begin(4), 0);
        let first = skydive_launch_begin(1);
        assert_ne!(first, 0);
        assert_eq!(skydive_launch_begin(2), 0);
        assert_eq!(owner.next(), Some((first, Target::Fixed("com.apple.mobiletimer"))));
        assert_eq!(owner.next(), None);
        skydive_launch_poll(first, true);
        let second = skydive_launch_begin(2);
        finish(first, 1);
        assert_eq!(skydive_launch_poll(second, false), 0);
        assert_eq!(owner.next(), Some((second, Target::Fixed("com.spotify.client"))));
        finish(second, 1);
        assert_eq!(skydive_launch_poll(second, false), 1);
        drop(owner);
        assert!(!skydive_launch_available());
        assert_eq!(skydive_launch_poll(second, false), -1);
    }
}

//! Client-side key remapping ("key to key").
//!
//! The user maps a physical key to another key, for example CapsLock to
//! Escape. The remap rewrites the local `rdev::Event` before it is encoded
//! for the wire, so every keyboard mode (Map, Translate, Legacy) and the
//! modifier tracking see the target key, as if it had been pressed.
//!
//! Shortcut matching runs before the remap, so shortcuts bind to the
//! physical keys, the same way `allow_swap_key` works.
//!
//! The mappings live in `LocalConfig` under [`LOCAL_CONFIG_KEY`] as JSON:
//!
//! ```json
//! {"enabled": true, "mappings": [{"from": 57, "to": 41}]}
//! ```
//!
//! `from` and `to` are USB HID usage ids of the keyboard page (0x07), the
//! low 16 bits of Flutter's `PhysicalKeyboardKey.usbHidUsage`. They are the
//! same on every platform, so a saved mapping survives a move between
//! operating systems. The Flutter side may store extra fields (labels);
//! they are ignored here.

use std::{
    collections::HashMap,
    sync::{Arc, Mutex, RwLock},
};

use hbb_common::log;
use rdev::{Event, EventType, Key};
use serde::Deserialize;

pub const LOCAL_CONFIG_KEY: &str = "key-remap";

#[derive(Debug, Default, Deserialize)]
struct RemapConfig {
    #[serde(default)]
    enabled: bool,
    #[serde(default)]
    mappings: Vec<Mapping>,
}

#[derive(Debug, Deserialize)]
struct Mapping {
    from: u32,
    to: u32,
}

lazy_static::lazy_static! {
    /// Active mappings, source key to target key. Empty when disabled.
    static ref CACHE: RwLock<Arc<HashMap<Key, Key>>> = RwLock::new(Arc::new(HashMap::new()));
    /// Target of every remapped key that is down now, by source key. A
    /// release uses it, so a config change while a key is held cannot leave
    /// the target stuck down on the remote.
    static ref PRESSED: Mutex<HashMap<Key, Key>> = Mutex::new(HashMap::new());
}

/// Read the mappings from `LocalConfig` and refresh the cache. Call it at
/// startup and whenever the config is written.
pub fn reload_from_config() {
    let raw = hbb_common::config::LocalConfig::get_option(LOCAL_CONFIG_KEY);
    let map = parse(&raw);
    match CACHE.write() {
        Ok(mut w) => *w = Arc::new(map),
        Err(poison) => {
            log::error!("Key remap cache write lock is poisoned");
            *poison.into_inner() = Arc::new(map);
        }
    }
}

fn parse(raw: &str) -> HashMap<Key, Key> {
    if raw.is_empty() {
        return HashMap::new();
    }
    let config: RemapConfig = match serde_json::from_str(raw) {
        Ok(config) => config,
        Err(e) => {
            log::warn!("Failed to parse key remap config: {}", e);
            return HashMap::new();
        }
    };
    if !config.enabled {
        return HashMap::new();
    }
    let mut map = HashMap::new();
    for m in config.mappings {
        let from = usb_hid_key(m.from);
        let to = usb_hid_key(m.to);
        match (from, to) {
            (Some(from), Some(to)) if from != to => {
                map.insert(from, to);
            }
            (Some(_), Some(_)) => {}
            _ => log::warn!(
                "Key remap: unknown USB HID usage in mapping 0x{:x} -> 0x{:x}",
                m.from,
                m.to
            ),
        }
    }
    map
}

/// The rdev key for a USB HID usage id, accepting the full Flutter usage
/// (0x0007_00xx) as well as the bare id.
fn usb_hid_key(code: u32) -> Option<Key> {
    let code = code & 0xFFFF;
    match rdev::usb_hid_key_from_code(code) {
        Key::Unknown(_) => None,
        key => Some(key),
    }
}

fn cached() -> Arc<HashMap<Key, Key>> {
    match CACHE.read() {
        Ok(r) => r.clone(),
        Err(poison) => poison.into_inner().clone(),
    }
}

/// Return the event to send in place of `event`, or `None` when the key is
/// not remapped.
pub fn remap_event(event: &Event) -> Option<Event> {
    let (key, down) = match event.event_type {
        EventType::KeyPress(key) => (key, true),
        EventType::KeyRelease(key) => (key, false),
        _ => return None,
    };
    let target = {
        let mut pressed = PRESSED.lock().unwrap();
        if down {
            let target = cached().get(&key).copied();
            match target {
                Some(target) => {
                    pressed.insert(key, target);
                }
                None => {
                    pressed.remove(&key);
                }
            }
            target
        } else {
            pressed.remove(&key)
        }
    }?;
    let remapped = event_for_key(event, target, down);
    if remapped.is_none() {
        log::trace!("Key remap: no local key code for {:?}", target);
    }
    remapped
}

/// Build an event for `key` with the local platform's codes, keeping the
/// time and extra data of `event`. `None` when the platform has no code for
/// `key`.
fn event_for_key(event: &Event, key: Key, down: bool) -> Option<Event> {
    let mut out = event.clone();
    out.event_type = if down {
        EventType::KeyPress(key)
    } else {
        EventType::KeyRelease(key)
    };
    // The character of the source key is wrong for the target. Translate
    // mode falls back to the key code without it.
    out.unicode = None;

    #[cfg(target_os = "windows")]
    {
        out.position_code = rdev::win_scancode_from_key(key)?;
        out.platform_code = rdev::win_code_from_key(key).unwrap_or(0);
    }
    #[cfg(target_os = "macos")]
    {
        let code = rdev::macos_keycode_from_key(key)? as u32;
        out.position_code = code;
        out.platform_code = code;
    }
    #[cfg(target_os = "linux")]
    {
        let code = rdev::linux_keycode_from_key(key)?;
        out.position_code = code;
        out.platform_code = code;
    }
    #[cfg(any(target_os = "android", target_os = "ios"))]
    {
        out.usb_hid = rdev::usb_hid_keycode_from_key(key)?;
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_maps_usb_hid_usages() {
        let map = parse(r#"{"enabled":true,"mappings":[{"from":57,"to":41,"fromLabel":"Caps Lock"}]}"#);
        assert_eq!(map.get(&Key::CapsLock), Some(&Key::Escape));
    }

    #[test]
    fn parse_accepts_full_flutter_usage() {
        let map = parse(r#"{"enabled":true,"mappings":[{"from":458809,"to":458793}]}"#);
        assert_eq!(map.get(&Key::CapsLock), Some(&Key::Escape));
    }

    #[test]
    fn parse_disabled_or_invalid_is_empty() {
        assert!(parse(r#"{"enabled":false,"mappings":[{"from":57,"to":41}]}"#).is_empty());
        assert!(parse("not json").is_empty());
        assert!(parse("").is_empty());
    }

    #[test]
    fn parse_skips_identity_and_unknown() {
        let map = parse(r#"{"enabled":true,"mappings":[{"from":57,"to":57},{"from":65535,"to":41}]}"#);
        assert!(map.is_empty());
    }
}

//! wl-sandbox-proxy ALLOW: Wayland proxy for a box.
//!
//! Clients only get the globals in ALLOW (comma-separated); all others are hidden
//! and refused.
//! Listens on the first free $XDG_RUNTIME_DIR/wayland-N, connects to $WAYLAND_DISPLAY.

use std::{collections::HashMap, env, process::exit, rc::Rc};
use wl_proxy::{
    baseline::Baseline,
    object::{Object, ObjectCoreApi},
    protocols::{
        ObjectInterface,
        wayland::{
            wl_display::{WlDisplay, WlDisplayHandler},
            wl_registry::{WlRegistry, WlRegistryHandler},
        },
    },
    simple::SimpleProxy,
};

/// Per-client state, shared by the handlers below.
#[derive(Clone)]
struct Rules {
    allow: &'static str,
}

impl WlDisplayHandler for Rules {
    fn handle_get_registry(&mut self, slf: &Rc<WlDisplay>, registry: &Rc<WlRegistry>) {
        registry.set_handler(Registry { rules: self.clone(), announced: HashMap::new() });
        slf.send_get_registry(registry);
    }
}

struct Registry {
    rules: Rules,
    announced: HashMap<u32, ObjectInterface>,
}

impl WlRegistryHandler for Registry {
    fn handle_global(&mut self, slf: &Rc<WlRegistry>, name: u32, interface: ObjectInterface, version: u32) {
        if self.rules.allow.split(',').any(|a| a == interface.name()) {
            self.announced.insert(name, interface);
            slf.send_global(name, interface, version);
        }
    }

    fn handle_global_remove(&mut self, slf: &Rc<WlRegistry>, name: u32) {
        if self.announced.contains_key(&name) {
            slf.send_global_remove(name);
        }
    }

    fn handle_bind(&mut self, slf: &Rc<WlRegistry>, name: u32, id: Rc<dyn Object>) {
        // Hidden globals can still be guessed: only what was announced may be bound.
        if self.announced.get(&name) != Some(&id.interface()) {
            eprintln!("wl-sandbox-proxy: refused {:?} ({name})", id.interface());
            if let Some(client) = slf.client() {
                client.disconnect();
            }
            return;
        }
        slf.send_bind(name, id);
    }
}

fn main() {
    let mut args = env::args().skip(1).map(|a| &*a.leak());
    let Some(allow) = args.next() else {
        eprintln!("usage: wl-sandbox-proxy ALLOW");
        exit(2);
    };
    let error = match SimpleProxy::new(Baseline::ALL_OF_THEM) {
        Ok(proxy) => proxy.run(|| Rules { allow }),
        Err(e) => e,
    };
    eprintln!("wl-sandbox-proxy: {error}");
    exit(1);
}

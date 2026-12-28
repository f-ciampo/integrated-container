//! wl-sandbox-proxy LABEL ALLOW [ICON]: Wayland proxy for a box.
//!
//! Clients only get the globals in ALLOW (comma-separated); all others are hidden
//! and refused. Titles become "[LABEL] title". With ICON (a name from the host's icon
//! theme), every window gets that icon and clients can't set their own.
//! Listens on the first free $XDG_RUNTIME_DIR/wayland-N, connects to $WAYLAND_DISPLAY.

use std::{cell::RefCell, collections::HashMap, env, process::exit, rc::Rc};
use wl_proxy::{
    baseline::Baseline,
    object::{ConcreteObject, Object, ObjectCoreApi, ObjectRcUtils},
    protocols::{
        ObjectInterface,
        wayland::{
            wl_display::{WlDisplay, WlDisplayHandler},
            wl_registry::{WlRegistry, WlRegistryHandler},
            wl_surface::WlSurface,
        },
        xdg_shell::{
            xdg_surface::{XdgSurface, XdgSurfaceHandler},
            xdg_toplevel::{XdgToplevel, XdgToplevelHandler},
            xdg_wm_base::{XdgWmBase, XdgWmBaseHandler},
        },
        xdg_toplevel_icon_v1::xdg_toplevel_icon_manager_v1::XdgToplevelIconManagerV1,
    },
    simple::SimpleProxy,
};

/// Per-client state, shared by the handlers below.
#[derive(Clone)]
struct Rules {
    label: &'static str,
    allow: &'static str,
    icon: Option<&'static str>,
    icon_manager: Rc<RefCell<Option<Rc<XdgToplevelIconManagerV1>>>>,
}

impl Rules {
    fn set_title(&self, toplevel: &XdgToplevel, title: &str) {
        toplevel.send_set_title(&format!("[{}] {title}", self.label));
    }

    fn set_icon(&self, toplevel: &Rc<XdgToplevel>) {
        if let (Some(name), Some(manager)) = (self.icon, &*self.icon_manager.borrow()) {
            let icon = manager.new_send_create_icon();
            icon.send_set_name(name);
            manager.send_set_icon(toplevel, Some(&icon));
            icon.send_destroy();
        }
    }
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
        // With ICON, the icon manager is ours alone.
        if self.rules.icon.is_some() && interface == XdgToplevelIconManagerV1::INTERFACE {
            let manager = slf.state().create_object::<XdgToplevelIconManagerV1>(version);
            manager.set_forward_to_client(false);
            slf.send_bind(name, manager.clone());
            *self.rules.icon_manager.borrow_mut() = Some(manager);
            return;
        }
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
        if let Some(wm_base) = id.try_downcast::<XdgWmBase>() {
            wm_base.set_handler(self.rules.clone());
        }
        slf.send_bind(name, id);
    }
}

impl XdgWmBaseHandler for Rules {
    fn handle_get_xdg_surface(&mut self, slf: &Rc<XdgWmBase>, id: &Rc<XdgSurface>, surface: &Rc<WlSurface>) {
        id.set_handler(self.clone());
        slf.send_get_xdg_surface(id, surface);
    }
}

impl XdgSurfaceHandler for Rules {
    fn handle_get_toplevel(&mut self, slf: &Rc<XdgSurface>, id: &Rc<XdgToplevel>) {
        id.set_handler(self.clone());
        slf.send_get_toplevel(id);
        self.set_title(id, ""); // clients may never set one
        self.set_icon(id);
    }
}

impl XdgToplevelHandler for Rules {
    fn handle_set_title(&mut self, slf: &Rc<XdgToplevel>, title: &str) {
        self.set_title(slf, title);
    }
}

fn main() {
    let mut args = env::args().skip(1).map(|a| &*a.leak());
    let (Some(label), Some(allow)) = (args.next(), args.next()) else {
        eprintln!("usage: wl-sandbox-proxy LABEL ALLOW [ICON]");
        exit(2);
    };
    let icon = args.next();
    let error = match SimpleProxy::new(Baseline::ALL_OF_THEM) {
        Ok(proxy) => proxy.run(|| Rules { label, allow, icon, icon_manager: Rc::default() }),
        Err(e) => e,
    };
    eprintln!("wl-sandbox-proxy: {error}");
    exit(1);
}

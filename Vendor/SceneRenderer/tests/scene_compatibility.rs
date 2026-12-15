//! Native GPU regressions. Every asset is generated in a temporary folder.
use scene_renderer::{FitMode, Renderer};
use serde_json::{json, Value};
use std::path::PathBuf;

struct Fixture(PathBuf);
impl Fixture {
    fn new() -> Self {
        // Clock precision is insufficient to distinguish simultaneous tests.
        // Claim each directory exclusively, including after a previous crash.
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        loop {
            let id = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!("wm-scene-compat-{}-{id}", std::process::id()));
            match std::fs::create_dir(&path) {
                Ok(()) => return Self(path),
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(e) => panic!("cannot create fixture: {e}"),
            }
        }
    }
    fn write(&self, name: &str, value: Value) {
        let path = self.0.join(name);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, value.to_string()).unwrap();
    }
    fn renderer(&self) -> std::sync::Arc<Renderer> {
        let renderer = Renderer::new(self.0.to_string_lossy().into_owned(), None).unwrap();
        renderer.resize(64, 64); renderer.set_fit_mode(FitMode::Stretch); renderer
    }
}
impl Drop for Fixture { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); } }

#[test]
#[ignore = "requires Metal"]
fn scene_texture_properties_can_select_clear_and_toggle_native_layers() {
    let f = Fixture::new();
    f.write("scene.json", json!({"general": {"orthogonalprojection": {"width": 64, "height": 64}}, "objects": [{
        "id": 1, "name": "custom logo", "image": "models/logo.json", "origin": "32 32 0", "size": "64 64",
        "visible": {"user": "show", "value": true}
    }]}));
    f.write("models/logo.json", json!({"material": "materials/logo.json"}));
    f.write("materials/logo.json", json!({"passes": [{"shader": "genericimage2", "textures": ["__white"], "usertextures": ["logo"]}]}));
    std::fs::create_dir_all(f.0.join("wallpapermac-properties")).unwrap();
    image::save_buffer(f.0.join("wallpapermac-properties/logo.png"), &[0, 255, 0, 255], 1, 1, image::ColorType::Rgba8).unwrap();
    let r = f.renderer();
    let original = r.render_frame(1.0).unwrap();
    assert!(original.chunks_exact(4).all(|p| p[0] > 250 && p[1] > 250 && p[2] > 250));
    r.apply_properties(json!({"show": true, "logo": "wallpapermac-properties/logo.png"}).to_string());
    let green = r.render_frame(1.0).unwrap();
    assert!(green.chunks_exact(4).all(|p| p[1] > 250 && p[0] < 5 && p[2] < 5));
    r.apply_properties(json!({"show": false}).to_string());
    assert!(r.render_frame(1.0).unwrap().chunks_exact(4).all(|p| p[..3] == [0, 0, 0]));
    r.apply_properties(json!({"show": true, "logo": ""}).to_string());
    assert_eq!(r.render_frame(1.0).unwrap(), original);
    assert!(r.load_errors().is_empty(), "{:?}", r.load_errors());
}

#[test]
#[ignore = "requires Metal"]
fn quick_click_preserves_down_and_up_and_scripts_receive_user_properties() {
    let f = Fixture::new();
    f.write("scene.json", json!({"general": {"orthogonalprojection": {"width": 64, "height": 64}}, "objects": [{
        "id": 1, "name": "button", "image": "models/util/solidlayer.json", "origin": "32 32 0", "size": "64 64",
        "color": {"value": "1 0 0", "script": "export function init() { return new Vec3(engine.userProperties.red, 0, 0); } export function cursorClick() { thisLayer.color = new Vec3(0, 0, 1); }"}
    }]}));
    let r = f.renderer();
    r.apply_properties(json!({"red": 1}).to_string());
    let red = r.render_frame(1.0).unwrap();
    assert!(red.chunks_exact(4).all(|p| p[2] > 250 && p[0] < 5));
    r.set_pointer(0.5, 0.5); r.set_pointer_down(true); r.set_pointer_down(false);
    assert_eq!(r.render_frame(1.0).unwrap(), red, "down must precede up");
    let blue = r.render_frame(1.0).unwrap();
    assert!(blue.chunks_exact(4).all(|p| p[0] > 250 && p[2] < 5), "click must reach SceneScript");
    assert!(r.load_errors().is_empty(), "{:?}", r.load_errors());
}

#[test]
#[ignore = "requires Metal"]
fn unknown_missing_particle_sprite_never_draws_an_opaque_colored_quad() {
    let f = Fixture::new();
    f.write("scene.json", json!({"general": {"orthogonalprojection": {"width": 64, "height": 64}, "clearcolor": "0.2 0.2 0.2"}, "objects": [{
        "id": 1, "name": "missing", "particle": "particles/missing.json", "origin": "32 32 0"
    }]}));
    f.write("materials/missing.json", json!({"passes": [{"shader": "genericparticle", "blending": "additive", "textures": ["particle/absent"]}]}));
    f.write("particles/missing.json", json!({"material": "materials/missing.json", "maxcount": 10, "starttime": 2,
        "emitter": [{"name": "sphererandom", "rate": 10}], "initializer": [{"name": "lifetimerandom", "min": 5, "max": 5}, {"name": "sizerandom", "min": 500, "max": 500}]}));
    let r = f.renderer(); let baseline = r.render_frame(0.0).unwrap();
    assert_eq!(baseline, r.render_frame(5.0).unwrap());
    assert!(r.load_errors().iter().any(|s| s.contains("particles skipped")));
}

#[test]
#[ignore = "requires Metal"]
fn queued_attachment_survives_immediate_host_release() {
    use objc2::rc::{Retained, Weak};
    use objc2_quartz_core::CAMetalLayer;

    let f = Fixture::new();
    f.write("scene.json", json!({"general": {"orthogonalprojection": {"width": 64, "height": 64}}, "objects": []}));
    let r = f.renderer();
    r.set_visible(false);
    let mut released = Vec::new();
    for i in 0..200 {
        let display = (i % 2).to_string();
        let layer = CAMetalLayer::new();
        let weak = Weak::from_retained(&layer);
        r.attach_layer(display.clone(), Retained::as_ptr(&layer) as u64, 64, 64);
        drop(layer);
        assert!(weak.load().is_some(), "attachment lost its only owner");
        r.detach_layer(display);
        released.push(weak);
    }
    // Same FIFO, so diagnostics serves as a barrier for the detaches.
    let _ = r.load_errors();
    assert_eq!(r.stats().frames, 0);
    // The test thread has no AppKit run loop to flush its implicit CA transaction.
    objc2_quartz_core::CATransaction::flush();
    assert!(released.iter().all(|weak| weak.load().is_none()));
}

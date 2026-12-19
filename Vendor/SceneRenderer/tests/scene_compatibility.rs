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
    std::fs::create_dir_all(f.0.join("shaders")).unwrap();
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
    r.set_pointer_down(true);
    assert_eq!(r.render_frame(1.0).unwrap(), red);
    r.clear_pointer();
    r.set_pointer(0.5, 0.5);
    assert_eq!(r.render_frame(1.0).unwrap(), red, "exit must not dispatch a click");
    r.set_pointer_down(true); r.set_pointer_down(false);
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
    std::fs::create_dir_all(f.0.join("shaders")).unwrap();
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

const SOLID_VERT: &str = r#"
uniform mat4 g_ModelViewProjectionMatrix;
uniform vec4 g_Texture0Rotation;
uniform vec2 g_Texture0Translation;
attribute vec3 a_Position;
attribute vec2 a_TexCoord;
varying vec2 v_TexCoord;
void main() {
    gl_Position = mul(vec4(a_Position, 1.0), g_ModelViewProjectionMatrix);
    v_TexCoord = a_TexCoord.x * g_Texture0Rotation.xy
        + a_TexCoord.y * g_Texture0Rotation.zw
        + g_Texture0Translation;
}
"#;

#[test]
#[ignore = "requires Metal"]
fn audio_spectrum_and_live_property_updates() {
    let f = Fixture::new();
    f.write("scene.json", json!({"general": {"orthogonalprojection": {"width": 64, "height": 64}}, "objects": [{
        "id": 1, "name": "audio bar", "image": "models/bar.json", "origin": "32 32 0", "size": "64 64"
    }]}));
    f.write("models/bar.json", json!({"material": "materials/audioviz.json"}));
    std::fs::create_dir_all(f.0.join("shaders")).unwrap();
    f.write("materials/audioviz.json", json!({"passes": [{
        "shader": "audioviz", "textures": ["__white"],
        "constantshadervalues": {"tint": {"user": "tint", "value": "1 0.5 0.25"}}
    }]}));
    std::fs::write(f.0.join("shaders/audioviz.vert"), SOLID_VERT).unwrap();
    std::fs::write(f.0.join("shaders/audioviz.frag"), r#"
uniform vec3 tint; // {"material":"tint","default":"1 0.5 0.25"}
uniform float g_AudioSpectrum64Left[64];
varying vec2 v_TexCoord;
void main() {
    float level = g_AudioSpectrum64Left[0];
    gl_FragColor = vec4(tint.r * level, tint.g * level, tint.b * level, 1.0);
}
"#).unwrap();
    let r = f.renderer();
    assert!(r.load_errors().is_empty(), "{:?}", r.load_errors());
    assert!(r.uses_audio(), "scene sampling g_AudioSpectrum64Left must report uses_audio");
    r.set_fit_mode(FitMode::Stretch);
    r.apply_property("tint".into(), json!("1 0.5 0.25").to_string());
    r.set_audio_response(true);
    r.resize(64, 64);

    let silent = r.render_frame(1.0).unwrap();
    assert!(silent.chunks_exact(4).all(|p| p[..3] == [0, 0, 0]), "silence keeps audio bars dark");

    r.set_audio_spectrum(vec![1.0; 64], vec![0.0; 64]);
    let loud = r.render_frame(1.0).unwrap();
    // Offscreen readback is BGRA8: tint "1 0.5 0.25" (R=1, G=0.5, B=0.25).
    assert!(loud.chunks_exact(4).all(|p| p[2] > 250 && p[1] > 120 && p[0] > 60), "spectrum lights the bar");

    // Live property edit on the same renderer instance changes the output without recreating it.
    r.apply_property("tint".into(), json!("0 1 0").to_string());
    let green = r.render_frame(1.0).unwrap();
    assert!(green.chunks_exact(4).all(|p| p[0] < 5 && p[1] > 250 && p[2] < 5), "live tint edit applies immediately");
    assert!(r.load_errors().is_empty(), "{:?}", r.load_errors());

    // A plain scene without g_AudioSpectrum uniforms does not request audio capture.
    let plain = Fixture::new();
    plain.write("scene.json", json!({"general": {"orthogonalprojection": {"width": 32, "height": 32}}, "objects": []}));
    let plain_renderer = plain.renderer();
    assert!(!plain_renderer.uses_audio());
}

#[test]
#[ignore = "requires Metal"]
fn static_scene_sleeps_until_pointer_moves() {
    use objc2::rc::Retained;
    use objc2_quartz_core::CAMetalLayer;
    use std::time::Duration;

    let f = Fixture::new();
    f.write("scene.json", json!({"general": {"orthogonalprojection": {"width": 64, "height": 64}}, "objects": [{
        "id": 1, "name": "cursor dot", "image": "models/cursor.json", "origin": "32 32 0", "size": "64 64"
    }]}));
    f.write("models/cursor.json", json!({"material": "materials/cursor.json"}));
    std::fs::create_dir_all(f.0.join("shaders")).unwrap();
    f.write("materials/cursor.json", json!({"passes": [{"shader": "cursor", "textures": ["__white"]}]}));
    std::fs::write(f.0.join("shaders/cursor.vert"), r#"
uniform mat4 g_ModelViewProjectionMatrix;
attribute vec3 a_Position;
void main() {
    gl_Position = mul(vec4(a_Position, 1.0), g_ModelViewProjectionMatrix);
}
"#).unwrap();
    std::fs::write(f.0.join("shaders/cursor.frag"), r#"
uniform vec2 g_PointerPosition;
varying vec2 v_TexCoord;
void main() {
    gl_FragColor = vec4(g_PointerPosition.x, g_PointerPosition.y, 0.0, 1.0);
}
"#).unwrap();
    let r = f.renderer();
    let layer = CAMetalLayer::new();
    r.attach_layer("main".into(), Retained::as_ptr(&layer) as u64, 64, 64);
    r.set_visible(true);
    r.play();
    std::thread::sleep(Duration::from_millis(150));
    let _ = r.load_errors(); // FIFO barrier
    let after_initial = r.stats().frames;
    assert!(after_initial <= 2, "pointer-only scene must sleep after its first frame, got {after_initial}");

    // Same coordinates must not wake the renderer.
    r.set_pointer(0.5, 0.5);
    std::thread::sleep(Duration::from_millis(80));
    let _ = r.load_errors();
    assert_eq!(r.stats().frames, after_initial, "unchanged pointer must not wake a sleeping scene");

    r.set_pointer(0.9, 0.2);
    std::thread::sleep(Duration::from_millis(80));
    let _ = r.load_errors();
    let after_move = r.stats().frames;
    assert!(after_move > after_initial, "pointer move must wake a pointer-driven scene");

    std::thread::sleep(Duration::from_millis(120));
    let _ = r.load_errors();
    assert_eq!(r.stats().frames, after_move, "scene must go back to sleep once the pointer settles");
    r.stop();
}

#[test]
#[ignore = "requires Metal"]
fn xray_reveal_follows_pointer_for_both_unprojection_variants() {
    for use_tex_proj in [false, true] {
        let f = Fixture::new();
        let unproject = if use_tex_proj {
            "vec4 clip_p = vec4(g_PointerPosition.x * 2.0 - 1.0, 1.0 - g_PointerPosition.y * 2.0, 0.0, 1.0);\n    vec2 p = mul(clip_p, g_EffectTextureProjectionMatrixInverse).xy;\n    v_RevealUV = vec2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5);"
        } else {
            "vec4 clip_p = vec4(g_PointerPosition.x * 2.0 - 1.0, 1.0 - g_PointerPosition.y * 2.0, 0.0, 1.0);\n    vec2 layer_px = mul(clip_p, g_ModelViewProjectionMatrixInverse).xy;\n    v_RevealUV = vec2(layer_px.x / 256.0 + 0.5, 0.5 - layer_px.y / 256.0);"
        };
        f.write("scene.json", json!({"general": {"clearcolor": "0 0 0", "orthogonalprojection": {"width": 256, "height": 256}}, "objects": [
            {"id": 1, "name": "cover", "image": "models/cover.json", "origin": "128 128 0", "size": "256 256",
             "effects": [{"name": "xray", "visible": true, "file": "effects/xray.json"}]},
            {"id": 2, "name": "hidden", "image": "models/hidden.json", "origin": "128 128 0", "size": "256 256", "visible": false}
        ]}));
        f.write("models/cover.json", json!({"material": "materials/cover.json"}));
        f.write("materials/cover.json", json!({"passes": [{"shader": "genericimage2", "textures": ["__white"]}]}));
        f.write("models/hidden.json", json!({"material": "materials/hidden.json"}));
        f.write("materials/hidden.json", json!({"passes": [{"shader": "genericimage2", "textures": ["__white"], "constantshadervalues": {}}]}));
        f.write("materials/xray.json", json!({"passes": [{"shader": "xray"}]}));
        f.write("effects/xray.json", json!({"passes": [{"material": "materials/xray.json", "bind": [{"name": "previous", "index": 0}, {"name": "_rt_imageLayerComposite_2_a", "index": 1}]}]}));
        std::fs::create_dir_all(f.0.join("shaders")).unwrap();
        std::fs::write(f.0.join("shaders/xray.vert"), format!(r#"
uniform vec2 g_PointerPosition;
uniform mat4 g_ModelViewProjectionMatrixInverse;
uniform mat4 g_EffectTextureProjectionMatrixInverse;
attribute vec3 a_Position;
attribute vec2 a_TexCoord;
varying vec2 v_TexCoord;
varying vec2 v_RevealUV;
void main() {{
    gl_Position = vec4(a_Position, 1.0);
    v_TexCoord = a_TexCoord;
    {unproject}
}}
"#)).unwrap();
        std::fs::write(f.0.join("shaders/xray.frag"), r#"
uniform sampler2D g_Texture0;
uniform sampler2D g_Texture1;
varying vec2 v_TexCoord;
varying vec2 v_RevealUV;
void main() {
    vec4 cover = texSample2D(g_Texture0, v_TexCoord);
    vec4 hidden = texSample2D(g_Texture1, v_TexCoord);
    float inside = step(distance(v_TexCoord, v_RevealUV), 0.2);
    gl_FragColor = mix(cover, hidden, inside);
}
"#).unwrap();
        // Color layer via script or color property: use solidlayer color for cover and hidden.
        f.write("scene.json", json!({"general": {"clearcolor": "0 0 0", "orthogonalprojection": {"width": 256, "height": 256}}, "objects": [
            {"id": 1, "name": "cover", "image": "models/cover.json", "origin": "128 128 0", "size": "256 256", "color": "1 0 0",
             "effects": [{"name": "xray", "visible": true, "file": "effects/xray.json"}]},
            {"id": 2, "name": "hidden", "image": "models/hidden.json", "origin": "128 128 0", "size": "256 256", "color": "0 1 0", "visible": false}
        ]}));

        let r = f.renderer();
        assert!(r.load_errors().is_empty(), "use_tex_proj={use_tex_proj}: {:?}", r.load_errors());
        r.resize(256, 256);

        // Move pointer to top-left quarter (0.25, 0.25) in y-down screen coordinates.
        r.set_pointer(0.25, 0.25);
        let tl = r.render_frame(1.0).unwrap();
        let px = |x: usize, y: usize| -> [u8; 4] {
            let i = (y * 256 + x) * 4;
            [tl[i], tl[i + 1], tl[i + 2], tl[i + 3]]
        };
        assert!(px(64, 64)[1] > 250 && px(64, 64)[2] < 5, "use_tex_proj={use_tex_proj}: top-left should reveal green, got {:?}", px(64, 64));
        assert!(px(192, 192)[2] > 250 && px(192, 192)[1] < 5, "use_tex_proj={use_tex_proj}: bottom-right should stay red, got {:?}", px(192, 192));

        // Move pointer to bottom-right quarter (0.75, 0.75).
        r.set_pointer(0.75, 0.75);
        let br = r.render_frame(2.0).unwrap();
        let px2 = |x: usize, y: usize| -> [u8; 4] {
            let i = (y * 256 + x) * 4;
            [br[i], br[i + 1], br[i + 2], br[i + 3]]
        };
        assert!(px2(192, 192)[1] > 250 && px2(192, 192)[2] < 5, "use_tex_proj={use_tex_proj}: bottom-right should reveal green, got {:?}", px2(192, 192));
        assert!(px2(64, 64)[2] > 250 && px2(64, 64)[1] < 5, "use_tex_proj={use_tex_proj}: top-left should stay red, got {:?}", px2(64, 64));
    }
}

#[test]
#[ignore = "requires Metal"]
fn stock_xray_effect_works_without_shared_wallpaper_engine_assets() {
    // Mirrors Wallpaper Engine's built-in effects/xray (single visible layer, stock xray.vert
    // and xray.frag including common_blending.h, halo_6 mask) with no shared assets installed.
    let f = Fixture::new();
    f.write("scene.json", json!({"general": {"clearcolor": "0.7 0.7 0.7", "orthogonalprojection": {"width": 256, "height": 256}}, "objects": [{
        "id": 13, "name": "xray layer", "image": "models/layer.json", "origin": "128 128 0", "size": "256 256",
        "effects": [{"file": "effects/xray/effect.json", "visible": true, "passes": [{
            "constantshadervalues": {"size": 0.5},
            "textures": [null, "hidden", "particle/halo_6"]
        }]}]
    }]}));
    f.write("models/layer.json", json!({"material": "materials/layer.json"}));
    f.write("materials/layer.json", json!({"passes": [{"shader": "genericimage2", "textures": ["__white"]}]}));
    f.write("effects/xray/effect.json", json!({"passes": [{"material": "materials/effects/xray.json"}]}));
    f.write("materials/effects/xray.json", json!({"passes": [{"shader": "effects/xray", "blending": "normal"}]}));
    std::fs::create_dir_all(f.0.join("shaders/effects")).unwrap();
    std::fs::write(f.0.join("shaders/effects/xray.vert"), r#"
uniform mat4 g_ModelViewProjectionMatrix;
uniform mat4 g_ModelViewProjectionMatrixInverse;
uniform vec4 g_Texture0Resolution;
uniform vec4 g_Texture1Resolution;
uniform vec2 g_PointerPosition;
uniform float g_PointerScale; // {"material":"size","default":0.2}
attribute vec3 a_Position;
attribute vec2 a_TexCoord;
varying vec4 v_TexCoord;
varying vec4 v_PointerUV;
varying float v_PointerScale;
void main() {
    gl_Position = mul(vec4(a_Position, 1.0), g_ModelViewProjectionMatrix);
    v_TexCoord.xy = a_TexCoord;
    v_TexCoord.zw = vec2(v_TexCoord.x * g_Texture1Resolution.z / g_Texture1Resolution.x,
                         v_TexCoord.y * g_Texture1Resolution.w / g_Texture1Resolution.y);
    vec2 pointer = g_PointerPosition;
    pointer.y = 1.0 - pointer.y;
    v_PointerUV.xyz = mul(vec4(pointer * 2.0 - 1.0, 0.0, 1.0), g_ModelViewProjectionMatrixInverse).xyw;
    v_PointerUV.xy *= 1.0 / g_Texture0Resolution.xy;
    v_PointerUV.w = g_Texture0Resolution.y / -g_Texture0Resolution.x;
    v_PointerScale = mix(999.0, 1.0 / g_PointerScale, step(0.001, g_PointerScale));
}
"#).unwrap();
    std::fs::write(f.0.join("shaders/effects/xray.frag"), r#"
// [COMBO] {"material":"ui_editor_properties_blend_mode","combo":"BLENDMODE","type":"imageblending","default":0}
#include "common_blending.h"
varying vec4 v_TexCoord;
varying vec4 v_PointerUV;
varying float v_PointerScale;
uniform float g_Multiply; // {"material":"multiply","default":1}
uniform sampler2D g_Texture0; // {"material":"framebuffer","hidden":true}
uniform sampler2D g_Texture1; // {"material":"blend","default":"util/white"}
uniform sampler2D g_Texture2; // {"material":"sprite","default":"particle/halo_6"}
void main() {
    vec4 albedo = texSample2D(g_Texture0, v_TexCoord.xy);
    vec4 mask = texSample2D(g_Texture1, v_TexCoord.zw);
    float blend = mask.a * g_Multiply;
    vec2 unprojectedUVs = v_PointerUV.xy / v_PointerUV.z;
    vec2 texSource = v_TexCoord.xy;
    texSource.y = 1.0 - texSource.y;
    unprojectedUVs = saturate(texSource - unprojectedUVs);
    unprojectedUVs -= 0.5;
    unprojectedUVs *= v_PointerScale * vec2(1.0, v_PointerUV.w);
    unprojectedUVs += 0.5;
    vec2 blendSample = texSample2D(g_Texture2, unprojectedUVs).ra;
    blend *= blendSample.x * blendSample.y;
    albedo.rgb = ApplyBlending(BLENDMODE, albedo.rgb, mask.rgb, blend);
    gl_FragColor = albedo;
}
"#).unwrap();
    // Put a green "hidden" texture in materials/hidden.tex via a tiny uncompressed TEXB0003.
    let mut tex = Vec::new();
    tex.extend_from_slice(b"TEXV0005\0TEXI0001\0");
    tex.extend_from_slice(&0i32.to_le_bytes()); // Rgba8
    tex.extend_from_slice(&2u32.to_le_bytes()); // clamp
    for v in [64i32, 64, 64, 64] { tex.extend_from_slice(&v.to_le_bytes()); }
    tex.extend_from_slice(&0u32.to_le_bytes());
    tex.extend_from_slice(b"TEXB0003\0");
    tex.extend_from_slice(&1u32.to_le_bytes()); // images
    tex.extend_from_slice(&(-1i32).to_le_bytes()); // image_format
    tex.extend_from_slice(&1u32.to_le_bytes()); // mip count
    tex.extend_from_slice(&64i32.to_le_bytes());
    tex.extend_from_slice(&64i32.to_le_bytes());
    tex.extend_from_slice(&0u32.to_le_bytes()); // uncompressed
    tex.extend_from_slice(&0u32.to_le_bytes());
    tex.extend_from_slice(&(64u32 * 64 * 4).to_le_bytes());
    for _ in 0..(64 * 64) { tex.extend_from_slice(&[0, 255, 0, 255]); }
    std::fs::write(f.0.join("materials/hidden.tex"), tex).unwrap();

    let r = f.renderer();
    assert!(r.load_errors().is_empty(), "stock X-ray must compile without shared assets: {:?}", r.load_errors());
    r.resize(256, 256);
    r.set_pointer(0.25, 0.25);
    let tl = r.render_frame(1.0).unwrap();
    r.set_pointer(0.75, 0.75);
    let br = r.render_frame(1.0).unwrap();
    let at = |buf: &[u8], x: usize, y: usize| -> [u8; 4] {
        let i = (y * 256 + x) * 4;
        [buf[i], buf[i + 1], buf[i + 2], buf[i + 3]]
    };
    assert!(at(&tl, 64, 64)[1] > 240 && at(&tl, 64, 64)[2] < 15, "top-left pointer reveals green mask, got {:?}", at(&tl, 64, 64));
    assert!(at(&tl, 192, 192)[0] > 240 && at(&tl, 192, 192)[2] > 240, "away from pointer stays untinted white, got {:?}", at(&tl, 192, 192));
    assert!(at(&br, 64, 64)[2] > 240, "old location must return to white");
    assert!(at(&br, 192, 192)[1] > 240 && at(&br, 192, 192)[2] < 15, "moved pointer reveals bottom-right, got {:?}", at(&br, 192, 192));

    r.set_pointer(0.995, 0.5);
    r.set_pointer_down(true);
    let edge = r.render_frame(1.0).unwrap();
    assert!(at(&edge, 254, 128)[2] < 15);
    r.clear_pointer();
    let absent = r.render_frame(1.0).unwrap();
    assert!(absent.chunks_exact(4).all(|p| p[2] > 240), "exit must hide the entire reveal");
    r.set_pointer(0.25, 0.25);
    assert!(at(&r.render_frame(1.0).unwrap(), 64, 64)[2] < 15);

    // The packaged genericimage2 vertex shader declares sprite uniforms. That
    // must not override the pointer-only demand of the actual X-ray pass.
    use objc2::rc::Retained;
    use objc2_quartz_core::CAMetalLayer;
    use std::time::Duration;
    let layer = CAMetalLayer::new();
    r.attach_layer("main".into(), Retained::as_ptr(&layer) as u64, 256, 256);
    r.play();
    let start = wait_for_frame(&r, 0);
    std::thread::sleep(Duration::from_millis(700));
    assert_eq!(r.stats().frames, start, "X-ray should sleep and trim without redrawing");
    r.set_pointer(0.15, 0.45);
    let moved = wait_for_frame(&r, start);
    std::thread::sleep(Duration::from_millis(160));
    assert_eq!(r.stats().frames, moved);
    r.set_pointer_down(true);
    let pressed = wait_for_frame(&r, moved);
    std::thread::sleep(Duration::from_millis(180));
    assert_eq!(r.stats().frames, pressed, "a stationary press should sleep");
    r.set_pointer(0.5, 0.6);
    let dragged = wait_for_frame(&r, pressed);
    r.set_pointer_down(false);
    let released = wait_for_frame(&r, dragged);
    std::thread::sleep(Duration::from_millis(160));
    assert_eq!(r.stats().frames, released, "release should go back to sleep");
    r.clear_pointer();
    let exited = wait_for_frame(&r, released);
    r.clear_pointer();
    std::thread::sleep(Duration::from_millis(180));
    assert_eq!(r.stats().frames, exited, "outside screens must return to sleep");
    r.stop();
}

fn wait_for_frame(r: &Renderer, after: u64) -> u64 {
    for _ in 0..100 {
        let frames = r.stats().frames;
        if frames > after {
            return frames;
        }
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    panic!("no frame after {after}: {:?}", r.load_errors());
}

#[test]
#[ignore = "requires Metal"]
fn generic_image_sleeps_and_resumes_after_visibility_and_property_changes() {
    use objc2::rc::Retained;
    use objc2_quartz_core::CAMetalLayer;
    use std::time::Duration;
    let f = Fixture::new();
    f.write("scene.json", json!({"general": {"orthogonalprojection": {"width":64, "height":64}}, "objects":[
        {"id":1, "image":"models/cover.json", "origin":"32 32 0", "size":"64 64",
         "color":{"value":"1 0 0", "user":"color"}}
    ]}));
    f.write("models/cover.json", json!({"material":"materials/cover.json"}));
    f.write("materials/cover.json", json!({"passes":[{"shader":"genericimage2","textures":["__white"]}]}));
    let r = f.renderer();
    let layer = CAMetalLayer::new();
    r.attach_layer("main".into(), Retained::as_ptr(&layer) as u64, 64, 64);
    r.play();
    let start = wait_for_frame(&r, 0);
    r.set_pointer(0.7, 0.8);
    std::thread::sleep(Duration::from_millis(200));
    assert_eq!(r.stats().frames, start, "a still image ignores pointer movement");
    r.set_visible(false);
    r.apply_properties(json!({"color":"0 1 0"}).to_string());
    std::thread::sleep(Duration::from_millis(100));
    assert_eq!(r.stats().frames, start);
    r.set_visible(true);
    let visible = wait_for_frame(&r, start);
    r.apply_property("color".into(), json!("0 0 1").to_string());
    let changed = wait_for_frame(&r, visible);
    std::thread::sleep(Duration::from_millis(170));
    assert_eq!(r.stats().frames, changed);
    r.stop();
}

#[test]
#[ignore = "requires Metal"]
fn parallax_sleeps_after_easing_and_wakes_again() {
    use objc2::rc::Retained;
    use objc2_quartz_core::CAMetalLayer;
    use std::time::Duration;
    let f = Fixture::new();
    f.write("scene.json", json!({"general":{"orthogonalprojection":{"width":64,"height":64},
        "cameraparallax":true,"cameraparallaxdelay":0.06,"cameraparallaxamount":0.6,
        "cameraparallaxmouseinfluence":1.0},"objects":[
        {"id":1,"image":"models/util/solidlayer.json","origin":"32 32 0","size":"64 64","parallaxDepth":"1 1"}
    ]}));
    let r = f.renderer();
    let layer = CAMetalLayer::new();
    r.attach_layer("main".into(), Retained::as_ptr(&layer) as u64, 64, 64);
    r.play();
    let initial = wait_for_frame(&r, 0);
    r.set_pointer(0.83, 0.65);
    wait_for_frame(&r, initial + 1);
    std::thread::sleep(Duration::from_millis(1200));
    let settled = r.stats().frames;
    std::thread::sleep(Duration::from_millis(220));
    assert_eq!(r.stats().frames, settled, "parallax should reach exact rest");
    r.clear_pointer();
    let cleared = wait_for_frame(&r, settled);
    std::thread::sleep(Duration::from_millis(180));
    assert_eq!(r.stats().frames, cleared, "an absent pointer must not keep parallax animating");
    r.set_pointer(0.1, 0.2);
    wait_for_frame(&r, cleared);
    r.stop();
}

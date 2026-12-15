//! GPU regression for missing shared fog assets. Uses only a generated scene and a temporary
//! directory; no Wallpaper Engine installation, wallpaper library or image assets are needed.

use std::path::PathBuf;

use scene_renderer::{FitMode, Renderer};
use serde_json::json;

struct Fixture(PathBuf);

impl Fixture {
    fn new() -> Self {
        let root = std::env::temp_dir().join(format!(
            "wallpapermac-fog-metal-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&root).unwrap();
        Self(root)
    }

    fn write(&self, name: &str, value: serde_json::Value) {
        let path = self.0.join(name);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, value.to_string()).unwrap();
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[test]
#[ignore = "requires a Metal GPU; run with --test particle_fog -- --ignored"]
fn large_additive_fog_keeps_wisps_visible_without_washing_out_the_scene() {
    let fixture = Fixture::new();
    fixture.write(
        "scene.json",
        json!({
            "general": {
                "orthogonalprojection": {"width": 8170, "height": 5454},
                "clearenabled": true,
                "clearcolor": "0.35 0.35 0.35",
                "bloom": false
            },
            "objects": [{
                "id": 18, "name": "Fog", "visible": true,
                "particle": "particles/fog.json",
                "origin": "6629.54688 3580.04248 0",
                "angles": "0 0 -3.12759",
                "scale": "8.62258 7.77389 6.43487"
            }]
        }),
    );
    fixture.write(
        "materials/fog.json",
        json!({"passes": [{
            "shader": "genericparticle", "blending": "additive",
            "textures": ["particle/fog/fog1"]
        }]}),
    );
    fixture.write(
        "particles/fog.json",
        json!({
            "material": "materials/fog.json", "starttime": 2, "maxcount": 20,
            "emitter": [{"name": "sphererandom", "rate": 1.5,
                "directions": "1 0.2 0", "distancemin": 0, "distancemax": 512}],
            "initializer": [
                {"name": "lifetimerandom", "min": 3, "max": 5},
                {"name": "sizerandom", "min": 1000, "max": 2200},
                {"name": "velocityrandom", "min": "25 0 0", "max": "80 0 0"},
                {"name": "colorrandom", "min": "255 255 255", "max": "255 255 255"},
                {"name": "rotationrandom"},
                {"name": "alpharandom", "min": 0.15, "max": 0.2}
            ],
            "operator": [
                {"name": "movement", "gravity": "0 0 0"},
                {"name": "alphafade", "fadeintime": 0.5}
            ],
            "renderer": [{"name": "sprite"}]
        }),
    );
    let renderer = Renderer::new(fixture.0.to_string_lossy().into_owned(), None).unwrap();
    renderer.resize(320, 180);
    renderer.set_fit_mode(FitMode::Stretch);
    assert!(renderer.load_errors().is_empty());
    let baseline = renderer.render_frame(1.0).unwrap();
    let pixels = baseline.len() / 4;
    let mut previous = baseline.clone();
    let mut moving_frames = 0;
    for time in [5.0, 8.0, 12.0, 20.0, 30.0, 60.0, 120.0] {
        let frame = renderer.render_frame(time).unwrap();
        assert_eq!(frame.len(), baseline.len());
        let mut clear = 0;
        let mut visible = 0;
        let mut total_lift = 0usize;
        let mut peak_lift = 0;
        let mut changed = 0;
        for ((pixel, base), prev) in frame
            .chunks_exact(4)
            .zip(baseline.chunks_exact(4))
            .zip(previous.chunks_exact(4))
        {
            let lift = pixel[0].saturating_sub(base[0]) as usize;
            clear += usize::from(lift <= 3);
            visible += usize::from(lift >= 12);
            total_lift += lift;
            peak_lift = peak_lift.max(lift);
            changed += usize::from(pixel[0].abs_diff(prev[0]) >= 3);
        }
        assert!(
            clear > pixels / 5,
            "t={time}: smoke must leave transparent gaps"
        );
        assert!(
            visible > pixels / 100,
            "t={time}: smoke must remain visible"
        );
        assert!(
            total_lift < pixels * 16,
            "t={time}: smoke must not lift the entire frame"
        );
        assert!(
            peak_lift < 90,
            "t={time}: overlapping smoke must not saturate"
        );
        moving_frames += usize::from(changed > pixels / 50);
        previous = frame;
    }
    assert_eq!(
        moving_frames, 7,
        "smoke must drift and fade across the sampled frames"
    );
    // Backwards seeking must reproduce the same smoke, including random sprite rotations.
    let replay = renderer.render_frame(8.0).unwrap();
    let fresh = Renderer::new(fixture.0.to_string_lossy().into_owned(), None).unwrap();
    fresh.resize(320, 180);
    fresh.set_fit_mode(FitMode::Stretch);
    assert_eq!(replay, fresh.render_frame(8.0).unwrap());
}

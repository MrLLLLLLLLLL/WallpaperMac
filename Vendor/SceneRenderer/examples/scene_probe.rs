//! Local GPU probe. Takes a package/folder and output directory; never changes scene assets.
use scene_renderer::{FitMode, Renderer};
use std::path::PathBuf;

fn main() {
    let args: Vec<_> = std::env::args().collect();
    let output = PathBuf::from(&args[2]);
    std::fs::create_dir_all(&output).unwrap();
    let renderer = Renderer::new(args[1].clone(), None).unwrap();
    renderer.resize(640, 360);
    renderer.set_fit_mode(FitMode::Stretch);
    if let Some(props) = args.get(3) { renderer.apply_properties(props.clone()); }
    for t in [1.0, 2.0, 3.0, 5.0, 8.0] {
        let pixels = renderer.render_frame(t).unwrap();
        save(&output.join(format!("frame-{t}.png")), &pixels);
        let mean = pixels.chunks_exact(4).map(|p| p[0] as usize + p[1] as usize + p[2] as usize).sum::<usize>() as f64 / (640.0 * 360.0 * 3.0);
        println!("t={t} meanRGB={mean:.2}");
    }
    renderer.set_pointer(0.67, 0.25);
    renderer.set_pointer_down(true);
    save(&output.join("pointer-down.png"), &renderer.render_frame(8.0).unwrap());
    renderer.set_pointer_down(false);
    save(&output.join("pointer-up.png"), &renderer.render_frame(8.0).unwrap());
    for error in renderer.load_errors() { println!("warning: {error}"); }
}

fn save(path: &std::path::Path, bgra: &[u8]) {
    let rgba: Vec<u8> = bgra.chunks_exact(4).flat_map(|p| [p[2], p[1], p[0], p[3]]).collect();
    image::save_buffer(path, &rgba, 640, 360, image::ColorType::Rgba8).unwrap();
}

//! `.tex` decoding. Block-compressed data (DXT1/3/5) is returned as stored so it stays compressed
//! on the GPU: a 4K DXT5 layer is 16 MB instead of 64 MB as RGBA.

use std::borrow::Cow;

use crate::vfs::Reader;
use crate::Error;

const MAX_DIM: i32 = 16_384;
const MAX_MIP_BYTES: usize = 512 << 20;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Format {
    Rgba8,
    Rg8,
    R8,
    Bc1,
    Bc2,
    Bc3,
}

impl Format {
    fn from_raw(raw: i32) -> Self {
        match raw {
            4 => Self::Bc3,
            6 => Self::Bc2,
            7 => Self::Bc1,
            8 => Self::Rg8,
            9 => Self::R8,
            _ => Self::Rgba8,
        }
    }

    pub fn bytes(self, w: usize, h: usize) -> usize {
        let blocks = w.div_ceil(4).max(1) * h.div_ceil(4).max(1);
        match self {
            Self::Rgba8 => w * h * 4,
            Self::Rg8 => w * h * 2,
            Self::R8 => w * h,
            Self::Bc1 => blocks * 8,
            Self::Bc2 | Self::Bc3 => blocks * 16,
        }
    }

    pub fn row_bytes(self, w: usize) -> usize {
        self.bytes(w, if self.is_block() { 4 } else { 1 })
    }

    pub fn is_block(self) -> bool {
        matches!(self, Self::Bc1 | Self::Bc2 | Self::Bc3)
    }
}

#[derive(Debug, Clone)]
pub struct Mip<'a> {
    pub width: usize,
    pub height: usize,
    /// Uncompressed package data borrows from the file buffer; decompression and image
    /// decoding allocate only when new bytes are produced.
    pub data: Cow<'a, [u8]>,
}

/// One sprite-sheet frame, in texture pixels. `(width_x, width_y)` and `(height_x, height_y)` are the
/// frame's edge vectors, so frames can be stored rotated in the sheet.
#[derive(Debug, Clone, Copy)]
pub struct Frame {
    pub image: usize,
    pub seconds: f32,
    pub x: f32,
    pub y: f32,
    pub width_x: f32,
    pub width_y: f32,
    pub height_x: f32,
    pub height_y: f32,
}

#[derive(Debug, Clone)]
pub struct Tex<'a> {
    pub texture_width: usize,
    pub texture_height: usize,
    pub image_width: usize,
    pub image_height: usize,
    pub format: Format,
    pub clamp: bool,
    pub nearest: bool,
    /// Mip chains, one per image. Sprite sheets may have several images.
    pub images: Vec<Vec<Mip<'a>>>,
    pub frames: Vec<Frame>,
    /// A video texture: the movie file bytes (mp4) instead of images.
    pub video: Option<Cow<'a, [u8]>>,
}

/// Small deterministic stand-in for Wallpaper Engine's shared fog particle texture.
///
/// The shared `fog1.tex` is absent from some installs. Warped noise produces separated, curling
/// wisps rather than a filled white disc: additive fog sprites are often larger than the scene,
/// so even a small constant density would wash out the whole background when they overlap.
pub fn builtin_fog1() -> Tex<'static> {
    const SIZE: usize = 256;
    let mut data = Vec::with_capacity(SIZE * SIZE * 4);
    for y in 0..SIZE {
        let v = (y as f32 + 0.5) / SIZE as f32;
        for x in 0..SIZE {
            let u = (x as f32 + 0.5) / SIZE as f32;
            let nx = u * 2.0 - 1.0;
            let ny = v * 2.0 - 1.0;
            let radius = (nx * nx + ny * ny).sqrt();
            let edge = 1.0 - smoothstep(0.55, 0.98, radius);

            // Bend the field into broad eddies, then distort it at two scales. Narrow density
            // bands follow the resulting contours and break up into fine, transparent strands.
            let angle = 2.4 * (1.0 - radius).max(0.0);
            let (sin, cos) = angle.sin_cos();
            let px = (nx * cos - ny * sin) * 2.0 + 5.0;
            let py = (nx * sin + ny * cos) * 2.0 + 7.0;
            let qx = fog_noise(px, py, 0xF06_1001);
            let qy = fog_noise(px + 3.7, py + 8.1, 0xF06_1002);
            let wx = px + (qx - 0.5) * 2.8;
            let wy = py + (qy - 0.5) * 2.8;
            let cloud = fog_noise(wx * 1.8, wy * 1.8, 0xF06_1003);
            let ridge = 1.0 - smoothstep(0.015, 0.13, (cloud - 0.52).abs());
            let breakup = smoothstep(0.32, 0.72, fog_noise(wx + 9.3, wy - 2.1, 0xF06_1004));
            let detail = value_noise(wx * 12.0, wy * 12.0, 0xF06_1005);
            let density = edge * ridge * ridge * breakup * (0.5 + 0.5 * detail);
            let alpha = (density * 0.48 * 255.0).round() as u8;
            data.extend_from_slice(&[255, 255, 255, alpha]);
        }
    }

    Tex {
        texture_width: SIZE,
        texture_height: SIZE,
        image_width: SIZE,
        image_height: SIZE,
        format: Format::Rgba8,
        clamp: true,
        nearest: false,
        images: vec![vec![Mip {
            width: SIZE,
            height: SIZE,
            data: Cow::Owned(data),
        }]],
        frames: Vec::new(),
        video: None,
    }
}

fn fog_noise(x: f32, y: f32, seed: u32) -> f32 {
    value_noise(x, y, seed) * 0.57
        + value_noise(x * 2.03, y * 2.03, seed.wrapping_add(1)) * 0.28
        + value_noise(x * 4.11, y * 4.11, seed.wrapping_add(2)) * 0.15
}

/// Transparent replacements for shared assets that authors do not include in their packages.
/// Package and installed Wallpaper Engine assets always take precedence over these approximations.
/// Soft white radial halo matching Wallpaper Engine's shared `particle/halo_6` sprite.
/// X-ray and spotlight effects multiply their mask by `.r * .a` of this texture.
pub fn builtin_halo() -> Tex<'static> {
    const SIZE: usize = 128;
    let mut data = Vec::with_capacity(SIZE * SIZE * 4);
    for y in 0..SIZE {
        for x in 0..SIZE {
            let dx = (x as f32 + 0.5) / (SIZE as f32 * 0.5) - 1.0;
            let dy = (y as f32 + 0.5) / (SIZE as f32 * 0.5) - 1.0;
            let radius = (dx * dx + dy * dy).sqrt().min(1.0);
            let alpha = (1.0 - smoothstep(0.0, 1.0, radius)).clamp(0.0, 1.0);
            let a = (alpha * 255.0).round() as u8;
            data.extend_from_slice(&[255, 255, 255, a]);
        }
    }
    Tex {
        texture_width: SIZE,
        texture_height: SIZE,
        image_width: SIZE,
        image_height: SIZE,
        format: Format::Rgba8,
        clamp: true,
        nearest: false,
        images: vec![vec![Mip {
            width: SIZE,
            height: SIZE,
            data: Cow::Owned(data),
        }]],
        frames: Vec::new(),
        video: None,
    }
}

pub fn builtin_particle(name: &str) -> Option<Tex<'static>> {
    match name.trim_matches('/').to_ascii_lowercase().as_str() {
        "particle/fog/fog1" => return Some(builtin_fog1()),
        "particle/halo_6" | "particle/halo_1" => return Some(builtin_halo()),
        "particle/nature/rosepetals" | "particle/light/light_shafts_0" => (),
        _ => return None,
    }
    const SIZE: usize = 256;
    let petals = name.eq_ignore_ascii_case("particle/nature/rosepetals");
    let mut data = Vec::with_capacity(SIZE * SIZE * 4);
    for y in 0..SIZE {
        let v = (y as f32 + 0.5) / SIZE as f32;
        for x in 0..SIZE {
            let u = (x as f32 + 0.5) / SIZE as f32;
            let (shade, alpha) = if petals {
                // Sixteen independently shaped petals, including edge-on views. A petal has
                // a pointed base, a broad rounded tip and a small cleft, never a filled cell.
                let cell_x = x / 64;
                let cell_y = y / 64;
                let index = cell_y * 4 + cell_x;
                let px = (u * 4.0).fract() * 2.0 - 1.0;
                let py = (v * 4.0).fract() * 2.0 - 1.0;
                let angle = index as f32 * 0.71;
                let (s, c) = angle.sin_cos();
                let nx = px * c - py * s;
                let ny = px * s + py * c;
                let width = 0.27 + (index % 4) as f32 * 0.1;
                let t = ((ny + 0.72) / 1.4).clamp(0.0, 1.0);
                let side = width * (std::f32::consts::PI * t).sin().max(0.0).powf(0.7);
                let edge = 1.0 - smoothstep(side - 0.055, side + 0.015, nx.abs());
                let ends = smoothstep(-0.76, -0.62, ny) * (1.0 - smoothstep(0.52, 0.7, ny));
                let cleft = 1.0 - smoothstep(0.44, 0.64, ny) * (1.0 - smoothstep(0.0, 0.09, nx.abs()));
                (0.76 + 0.24 * (nx / width * 1.9 + index as f32).cos().abs(), edge * ends * cleft)
            } else {
                // Narrow, feathered rays. Their transparent gaps matter: these sprites are
                // commonly tens of thousands of scene units wide and use additive blending.
                let depth = smoothstep(0.0, 0.2, v) * (1.0 - smoothstep(0.62, 1.0, v));
                let spread = 0.06 + v * 0.38;
                let nx = (u - 0.5) / spread;
                let edge = 1.0 - smoothstep(0.5, 1.0, nx.abs());
                let rays = (nx * 26.0 + (nx * 8.0).sin() * 1.2).cos().max(0.0).powi(10);
                (1.0, depth * edge * rays * 0.22)
            };
            let c = (shade * 255.0).round() as u8;
            data.extend_from_slice(&[c, c, c, (alpha * 255.0).round() as u8]);
        }
    }
    let frames = if petals {
        (0..16).map(|i| Frame {
            image: 0, seconds: 1.0, x: (i % 4 * 64) as f32, y: (i / 4 * 64) as f32,
            width_x: 64.0, width_y: 0.0, height_x: 0.0, height_y: 64.0,
        }).collect()
    } else { Vec::new() };
    Some(Tex {
        texture_width: SIZE, texture_height: SIZE, image_width: SIZE, image_height: SIZE,
        format: Format::Rgba8, clamp: true, nearest: false,
        images: vec![vec![Mip { width: SIZE, height: SIZE, data: Cow::Owned(data) }]], frames, video: None,
    })
}

pub fn decode_image(data: &[u8]) -> Result<Tex<'static>, Error> {
    let image = image::load_from_memory(data).map_err(|e| Error::Format(format!("image: {e}")))?.to_rgba8();
    let (w, h) = (image.width() as usize, image.height() as usize);
    if w == 0 || h == 0 || w > MAX_DIM as usize || h > MAX_DIM as usize {
        return Err(Error::Format("image dimensions out of range".into()));
    }
    Ok(Tex {
        texture_width: w, texture_height: h, image_width: w, image_height: h,
        format: Format::Rgba8, clamp: true, nearest: false,
        images: vec![vec![Mip { width: w, height: h, data: Cow::Owned(image.into_raw()) }]],
        frames: Vec::new(), video: None,
    })
}

pub fn builtin_noise() -> Tex<'static> {
    let mut data = Vec::with_capacity(256 * 256 * 4);
    for y in 0..256 { for x in 0..256 {
        let c = (lattice_noise(x, y, 0x4E4F_4953) * 255.0) as u8;
        data.extend_from_slice(&[c, c, c, 255]);
    }}
    Tex {
        texture_width: 256, texture_height: 256, image_width: 256, image_height: 256,
        format: Format::Rgba8, clamp: false, nearest: false,
        images: vec![vec![Mip { width: 256, height: 256, data: Cow::Owned(data) }]], frames: Vec::new(), video: None,
    }
}

fn smoothstep(edge0: f32, edge1: f32, value: f32) -> f32 {
    let t = ((value - edge0) / (edge1 - edge0)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

fn value_noise(x: f32, y: f32, seed: u32) -> f32 {
    let x0 = x.floor() as i32;
    let y0 = y.floor() as i32;
    let tx = x - x.floor();
    let ty = y - y.floor();
    let tx = tx * tx * (3.0 - 2.0 * tx);
    let ty = ty * ty * (3.0 - 2.0 * ty);
    let a = lattice_noise(x0, y0, seed);
    let b = lattice_noise(x0 + 1, y0, seed);
    let c = lattice_noise(x0, y0 + 1, seed);
    let d = lattice_noise(x0 + 1, y0 + 1, seed);
    let top = a + (b - a) * tx;
    let bottom = c + (d - c) * tx;
    top + (bottom - top) * ty
}

fn lattice_noise(x: i32, y: i32, seed: u32) -> f32 {
    let mut value = (x as u32)
        .wrapping_mul(0x8DA6_B343)
        .wrapping_add((y as u32).wrapping_mul(0xD816_3841))
        .wrapping_add(seed);
    value ^= value >> 13;
    value = value.wrapping_mul(0x85EB_CA6B);
    value ^= value >> 16;
    (value & 0x00FF_FFFF) as f32 / 0x00FF_FFFF as f32
}

pub fn decode(data: &[u8]) -> Result<Tex<'_>, Error> {
    let mut r = Reader::new(data);
    let (v, i) = (r.cstring()?, r.cstring()?);
    if !v.starts_with("TEXV") || !i.starts_with("TEXI") {
        return Err(Error::Format("not a .tex file".into()));
    }
    let format_raw = r.i32()?;
    let flags = r.u32()?;
    let mut dims = [0usize; 4];
    for d in &mut dims {
        let x = r.i32()?;
        if !(0..=MAX_DIM).contains(&x) {
            return Err(Error::Format("texture size is out of range".into()));
        }
        *d = x as usize;
    }
    let _ = r.u32()?;
    let container = r.cstring()?;
    let version: u32 = container
        .strip_prefix("TEXB")
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    if !(1..=4).contains(&version) {
        return Err(Error::Format(format!(
            "unknown texture container {container}"
        )));
    }
    let image_count = r.u32()? as usize;
    if !(1..=64).contains(&image_count) {
        return Err(Error::Format("texture image count is out of range".into()));
    }
    let mut image_format = -1;
    let mut mp4 = 0;
    if version >= 3 {
        image_format = r.i32()?;
    }
    if version >= 4 {
        mp4 = r.i32()?;
    }
    // The three signatures of a video texture: its one "mip" holds a movie file.
    let video =
        flags & 32 != 0 || image_format == 35 || (version >= 4 && mp4 == 1 && image_format == -1);

    let mut format = Format::from_raw(format_raw);
    let mut images = Vec::with_capacity(image_count);
    for _ in 0..image_count {
        let mip_count = r.u32()? as usize;
        if !(1..=16).contains(&mip_count) {
            return Err(Error::Format("texture mip count is out of range".into()));
        }
        let mut mips = Vec::with_capacity(mip_count);
        for _ in 0..mip_count {
            let (w, h) = (r.i32()?, r.i32()?);
            if !(0..=MAX_DIM).contains(&w) || !(0..=MAX_DIM).contains(&h) {
                return Err(Error::Format("mip size is out of range".into()));
            }
            let (mut lz4, mut raw_size) = (false, 0);
            if version >= 2 {
                lz4 = r.u32()? == 1;
                raw_size = r.u32()? as usize;
            }
            let n = r.u32()? as usize;
            let bytes = r.bytes(n)?;
            let bytes = if lz4 {
                Cow::Owned(lz4_block(bytes, raw_size)?)
            } else {
                Cow::Borrowed(bytes)
            };
            mips.push(Mip {
                width: w as usize,
                height: h as usize,
                data: bytes,
            });
        }
        images.push(mips);
    }

    // A video: the first mip is the movie file, and nothing else follows that concerns us.
    if video {
        let file = images
            .into_iter()
            .next()
            .and_then(|mips| mips.into_iter().next())
            .map(|mip| mip.data)
            .unwrap_or(Cow::Borrowed(&[]));
        return Ok(Tex {
            texture_width: dims[0],
            texture_height: dims[1],
            image_width: dims[2].min(dims[0]),
            image_height: dims[3].min(dims[1]),
            format: Format::Rgba8,
            clamp: flags & 2 != 0,
            nearest: flags & 1 != 0,
            images: Vec::new(),
            frames: Vec::new(),
            video: Some(file),
        });
    }

    // Embedded PNG/JPEG: decode the first mip of each image to RGBA; the GPU builds no extra mips.
    if image_format >= 0 {
        for mips in &mut images {
            let first = mips.swap_remove(0);
            let img = image::load_from_memory(first.data.as_ref())
                .map_err(|e| Error::Format(format!("texture image: {e}")))?;
            let rgba = img.into_rgba8();
            *mips = vec![Mip {
                width: rgba.width() as usize,
                height: rgba.height() as usize,
                data: Cow::Owned(rgba.into_raw()),
            }];
        }
        format = Format::Rgba8;
    }
    for mip in images.iter().flatten() {
        if mip.data.len() < format.bytes(mip.width, mip.height) {
            return Err(Error::Format("mip data is smaller than its size".into()));
        }
    }

    let frames = if flags & 4 != 0 {
        read_frames(&mut r).unwrap_or_default()
    } else {
        Vec::new()
    };
    // The header may name a padded size (4096x4096) while the stored mip is only the image
    // (3840x2160); uvs are fractions of what the GPU actually holds, so trust the mip.
    let (texture_width, texture_height) = images
        .first()
        .and_then(|m| m.first())
        .map_or((dims[0], dims[1]), |m| (m.width, m.height));
    Ok(Tex {
        texture_width,
        texture_height,
        image_width: dims[2].min(texture_width),
        image_height: dims[3].min(texture_height),
        format,
        clamp: flags & 2 != 0,
        nearest: flags & 1 != 0,
        images,
        frames,
        video: None,
    })
}

fn read_frames(r: &mut Reader<'_>) -> Result<Vec<Frame>, Error> {
    let magic = r.cstring()?;
    let count = r.u32()? as usize;
    if !magic.starts_with("TEXS") || count > 4096 {
        return Ok(Vec::new());
    }
    if magic == "TEXS0003" {
        let _ = (r.u32()?, r.u32()?);
    }
    let old = magic == "TEXS0001";
    let num = |r: &mut Reader<'_>| -> Result<f32, Error> {
        if old {
            Ok(r.i32()? as f32)
        } else {
            r.f32()
        }
    };
    (0..count)
        .map(|_| {
            let image = r.u32()? as usize;
            let seconds = r.f32()?;
            let (x, y, width_x, width_y, height_x, height_y) =
                (num(r)?, num(r)?, num(r)?, num(r)?, num(r)?, num(r)?);
            Ok(Frame {
                image,
                seconds,
                x,
                y,
                width_x,
                width_y,
                height_x,
                height_y,
            })
        })
        .collect()
}

/// LZ4 block format (no frame header), bounds-checked on both buffers.
pub fn lz4_block(src: &[u8], size: usize) -> Result<Vec<u8>, Error> {
    if size > MAX_MIP_BYTES {
        return Err(Error::Format("LZ4 block is too large".into()));
    }
    let bad = || Error::Format("corrupt LZ4 block".into());
    let mut out = Vec::with_capacity(size);
    let mut i = 0;
    let byte = |i: &mut usize| -> Result<usize, Error> {
        let b = *src.get(*i).ok_or_else(bad)?;
        *i += 1;
        Ok(b as usize)
    };
    while out.len() < size {
        let token = byte(&mut i)?;
        let mut lit = token >> 4;
        if lit == 15 {
            loop {
                let b = byte(&mut i)?;
                lit += b;
                if b != 255 {
                    break;
                }
            }
        }
        let lits = src.get(i..i + lit).ok_or_else(bad)?;
        if out.len() + lit > size {
            return Err(bad());
        }
        out.extend_from_slice(lits);
        i += lit;
        if out.len() >= size {
            break;
        }
        let offset = byte(&mut i)? | byte(&mut i)? << 8;
        if offset == 0 || offset > out.len() {
            return Err(bad());
        }
        let mut len = token & 15;
        if len == 15 {
            loop {
                let b = byte(&mut i)?;
                len += b;
                if b != 255 {
                    break;
                }
            }
        }
        len += 4;
        if out.len() + len > size {
            return Err(bad());
        }
        let start = out.len() - offset;
        // Matches may overlap their own output, so copy byte by byte.
        for k in 0..len {
            out.push(out[start + k]);
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shared_petals_and_light_shafts_have_transparent_edges_and_gaps() {
        for name in ["particle/nature/rosepetals", "particle/light/light_shafts_0"] {
            let tex = builtin_particle(name).unwrap();
            let pixels = &tex.images[0][0].data;
            let alpha: Vec<_> = pixels.chunks_exact(4).map(|p| p[3] as usize).collect();
            assert!(alpha.iter().filter(|&&a| a == 0).count() > alpha.len() / 2);
            assert!(alpha.iter().any(|&a| a > 32));
            assert_eq!(alpha[0], 0);
            if name.contains("shafts") {
                assert!(alpha.iter().sum::<usize>() < alpha.len() * 6, "large additive rays must not wash out the frame");
            } else {
                assert_eq!(tex.frames.len(), 16);
                for f in &tex.frames {
                    let index = (f.y as usize * 256 + f.x as usize) * 4 + 3;
                    assert_eq!(pixels[index], 0, "each petal frame must have clear corners");
                }
            }
        }
        assert!(builtin_particle("particle/unknown").is_none());
    }

    #[test]
    fn builtin_fog_texture_is_soft_and_spatially_varied() {
        let tex = builtin_fog1();
        assert_eq!((tex.texture_width, tex.texture_height), (256, 256));
        assert_eq!(tex.format, Format::Rgba8);
        let pixels = &tex.images[0][0].data;
        assert_eq!(pixels.len(), 256 * 256 * 4);

        let alpha: Vec<u8> = pixels.chunks_exact(4).map(|pixel| pixel[3]).collect();
        let distinct: std::collections::HashSet<u8> = alpha.iter().copied().collect();
        assert!(
            alpha.iter().any(|value| *value == 0),
            "texture has transparent edge pixels"
        );
        assert!(
            alpha.iter().any(|value| (0..255).contains(value)),
            "texture has soft alpha"
        );
        assert!(distinct.len() > 24, "texture alpha contains varied noise");

        let mut center = 0u64;
        for y in 96..160 {
            for x in 96..160 {
                center += alpha[y * 256 + x] as u64;
            }
        }
        let center_pixels = 64 * 64;
        let mut border = 0u64;
        for y in 0..256 {
            for x in 0..256 {
                if x < 24 || x >= 232 || y < 24 || y >= 232 {
                    border += alpha[y * 256 + x] as u64;
                }
            }
        }
        let border_pixels = 256 * 256 - 208 * 208;
        assert!(
            center / center_pixels > border / border_pixels,
            "fog density fades toward the texture edge"
        );
        let regenerated = builtin_fog1();
        assert_eq!(
            regenerated.images[0][0].data.as_ref(),
            pixels.as_ref(),
            "generation is deterministic"
        );
    }

    #[test]
    fn additive_fog_has_clear_gaps_inside_the_sprite() {
        let tex = builtin_fog1();
        let pixels = &tex.images[0][0].data;
        let mut clear = 0usize;
        let mut visible = 0usize;
        let mut density = 0usize;
        let mut count = 0usize;
        // Check the interior, not just the transparent border. Large overlapping particles
        // must still leave room to see the wallpaper between individual smoke strands.
        for y in 64..192 {
            for x in 64..192 {
                let alpha = pixels[(y * 256 + x) * 4 + 3] as usize;
                clear += usize::from(alpha <= 3);
                visible += usize::from(alpha >= 24);
                density += alpha;
                count += 1;
            }
        }
        assert!(
            clear > count / 3,
            "fog needs transparent gaps between wisps"
        );
        assert!(
            visible > count / 20,
            "fog must remain visible, not merely dimmed"
        );
        assert!(
            density < count * 24,
            "overlapping fog must not form a white veil"
        );
    }

    #[test]
    fn lz4_literal_and_overlapping_match() {
        // "ab" literal, then a match of offset 2, length 6 -> "abababab".
        let block = [0x22, b'a', b'b', 2, 0, 0x00];
        assert_eq!(lz4_block(&block[..5], 8).unwrap(), b"abababab");
    }

    #[test]
    fn texture_size_is_the_stored_mip_not_the_padded_header() {
        // Header says 8x8 holding a 4x2 image, but only a 4x2 mip is stored (Dressing Room
        // is 4096x4096 over 3840x2160): uvs must be fractions of the 4x2 the GPU gets.
        let mut f = b"TEXV0005\0TEXI0001\0".to_vec();
        for v in [0i32, 0, 8, 8, 4, 2, 0] {
            f.extend(v.to_le_bytes());
        }
        f.extend(b"TEXB0001\0");
        for v in [1u32, 1, 4, 2, 32] {
            f.extend(v.to_le_bytes());
        }
        f.extend([0u8; 32]);
        let t = decode(&f).unwrap();
        assert_eq!((t.texture_width, t.texture_height), (4, 2));
        assert_eq!((t.image_width, t.image_height), (4, 2));
    }

    #[test]
    fn lz4_rejects_bad_offset() {
        assert!(lz4_block(&[0x10, b'a', 9, 0], 8).is_err());
    }

    #[test]
    fn a_video_tex_yields_the_movie_file() {
        // TEXB0004 with flag 32 set: one "mip" holding a fake movie file.
        let mut f = b"TEXV0005\0TEXI0001\0".to_vec();
        for v in [0i32, 32, 3840, 2160, 3840, 2160, 0] {
            f.extend(v.to_le_bytes());
        }
        f.extend(b"TEXB0004\0");
        for v in [1u32, 0xffff_ffffu32, 0, 1, 3840, 2160, 0, 0, 8] {
            f.extend(v.to_le_bytes());
        }
        f.extend(*b"12345678");
        let t = decode(&f).unwrap();
        assert!(t.images.is_empty());
        assert_eq!(t.video.as_deref(), Some(&b"12345678"[..]));
        assert_eq!((t.texture_width, t.texture_height), (3840, 2160));
    }
}

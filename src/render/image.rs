//! Pictures: decoded, recoloured to suit the editor's page, and written to the cache
//! directory for the editor to show.

use super::{Page, Rgb};
use image::RgbaImage;
use sha2::{Digest, Sha256};
use std::path::Path;
use std::time::{Duration, SystemTime};

const DAY: Duration = Duration::from_secs(24 * 60 * 60);
/// Pictures not shown for this long are deleted.
const KEEP: Duration = Duration::from_secs(7 * 24 * 60 * 60);
/// More than an A4 page at 900 dpi has.
const MAX_PIXELS: u64 = 80_000_000;

/// Write to the cache under a name made from the content. Returns the path.
pub fn write_cached(dir: &Path, bytes: &[u8], ext: &str) -> Option<String> {
    let hash = hex::encode(&Sha256::digest(bytes)[..10]);
    let path = dir.join(format!("{hash}.{ext}"));
    match path.metadata().and_then(|m| m.modified()) {
        // still in use: keep it from being cleaned up
        Ok(time) if time.elapsed().is_ok_and(|age| age > DAY) => {
            let file = std::fs::File::options().append(true).open(&path).ok()?;
            let _ = file.set_modified(SystemTime::now());
        }
        Ok(_) => {}
        Err(_) => {
            // never leave half a file under the final name
            std::fs::create_dir_all(dir).ok()?;
            let partial = dir.join(format!("{hash}.{}.tmp", std::process::id()));
            std::fs::write(&partial, bytes).ok()?;
            std::fs::rename(&partial, &path).ok()?;
        }
    }
    Some(path.to_string_lossy().into_owned())
}

/// Delete cached files nobody looked at for a week.
pub fn clean_cache(dir: &Path) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let ours = name.len() > 20 && name[..].bytes().take(20).all(|b| b.is_ascii_hexdigit());
        let old = entry
            .metadata()
            .and_then(|m| m.modified())
            .is_ok_and(|t| t.elapsed().is_ok_and(|age| age > KEEP));
        if ours && old {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

/// None for what is no picture, and for one so large that it would fill the memory: a file
/// of a few KB can hold a billion white pixels.
pub fn decode(bytes: &[u8]) -> Option<RgbaImage> {
    let reader = || {
        let reader = image::ImageReader::new(std::io::Cursor::new(bytes));
        reader.with_guessed_format().ok()
    };
    let (w, h) = reader()?.into_dimensions().ok()?;
    let pixels = u64::from(w) * u64::from(h);
    if !(1..=MAX_PIXELS).contains(&pixels) {
        return None;
    }
    Some(reader()?.decode().ok()?.to_rgba8())
}

pub fn encode_png(img: &RgbaImage) -> Option<Vec<u8>> {
    let mut out = std::io::Cursor::new(Vec::new());
    img.write_to(&mut out, image::ImageFormat::Png).ok()?;
    Some(out.into_inner())
}

/// Scale to `w`×`h` pixels and put it at the top left of a see-through canvas.
pub fn on_canvas(img: &RgbaImage, w: u32, h: u32, canvas: (u32, u32)) -> RgbaImage {
    let mut out = RgbaImage::new(canvas.0.max(w), canvas.1.max(h));
    image::imageops::replace(&mut out, &resize(img, w, h), 0, 0);
    out
}

/// Draw an SVG at twice its size, so it stays sharp when shown larger. Also returns its own
/// size compared with that.
pub fn draw_svg(svg: &str) -> Option<(RgbaImage, f64)> {
    use resvg::{tiny_skia, usvg};
    // looking for fonts takes a while; most plots have their text as outlines
    let fonts;
    let mut resolvers = usvg::Resolvers::default();
    // a picture in a notebook has no business reading other files
    resolvers.image_href.resolve_string = Box::new(|_, _, _| None);
    if svg.contains("<text") {
        fonts = usvg::FontdbResolver::system();
        resolvers.font = &fonts;
    }
    let tree = usvg::Tree::from_str(svg, &usvg::Options::default(), &resolvers).ok()?;
    let size = tree.size();
    let longest = size.width().max(size.height());
    let scale = 2f32.min(4000.0 / longest);
    let (w, h) = (size.width() * scale, size.height() * scale);
    let mut pixels = tiny_skia::Pixmap::new(w.ceil() as u32, h.ceil() as u32)?;
    let transform = tiny_skia::Transform::from_scale(scale, scale);
    resvg::render(&tree, transform, &mut pixels.as_mut());
    Some((decode(&pixels.encode_png().ok()?)?, 1.0 / scale as f64))
}

/// Largest per-channel difference.
pub fn distance(a: Rgb, b: Rgb) -> u8 {
    let d = [0, 1, 2].map(|i| a[i].abs_diff(b[i]));
    d.into_iter().max().unwrap_or(0)
}

/// A pixel of a picture on white paper.
fn on_white(p: &image::Rgba<u8>) -> Rgb {
    let a = p.0[3] as u16;
    [0, 1, 2].map(|i| ((p.0[i] as u16 * a + 255 * (255 - a)) / 255) as u8)
}

const WHITE: Rgb = [255; 3];

fn is_paper(p: Rgb) -> bool {
    distance(p, WHITE) < 16
}

/// Recolour a chart for the editor's page: the white paper becomes transparent, black ink
/// takes the text colour and hues stay. Pictures inside it (photos, heat maps) keep their
/// colours. Returns None for anything that isn't a chart on white paper.
pub fn recolor(img: &RgbaImage, page: Page) -> Option<RgbaImage> {
    let (w, h) = img.dimensions();
    let px: Vec<Rgb> = img.pixels().map(on_white).collect();
    let at = |x: u32, y: u32| px[(y * w + x) as usize];
    let border: Vec<Rgb> = (0..w)
        .flat_map(|x| [at(x, 0), at(x, h - 1)])
        .chain((0..h).flat_map(|y| [at(0, y), at(w - 1, y)]))
        .collect();
    let white = |px: &[Rgb]| px.iter().filter(|p| is_paper(**p)).count();
    if white(&border) * 10 < border.len() * 9 {
        return None;
    }
    let keep = pictures(&px, w as usize);
    let paper = white(&px);
    let pictured = keep.iter().filter(|k| **k).count();
    // little paper: only a plot if a picture fills it
    if paper * 4 < px.len() && pictured * 2 < px.len() - paper {
        return None;
    }
    let mut out = RgbaImage::new(w, h);
    for ((p, keep), new) in px.iter().zip(keep).zip(out.pixels_mut()) {
        new.0 = if keep {
            [p[0], p[1], p[2], 255]
        } else {
            repaint(*p, page.fg)
        };
    }
    Some(out)
}

/// A chart pixel is part paper, part ink. The paper part becomes transparent, black ink
/// becomes the text colour.
fn repaint(p: Rgb, text: Rgb) -> [u8; 4] {
    let paper = p[0].min(p[1]).min(p[2]);
    let ink = 255 - paper;
    if ink == 0 {
        return [0; 4];
    }
    let black = 255 - p[0].max(p[1]).max(p[2]);
    let mut out = [0, 0, 0, ink];
    for i in 0..3 {
        let hue = (p[i] - paper) as u32 * 255;
        let grey = black as u32 * text[i] as u32;
        out[i] = ((hue + grey) / ink as u32).min(255) as u8;
    }
    out
}

/// Which pixels belong to a picture drawn in the chart: rectangles full of ink. One that
/// is a single black or grey is a bar, and small ones are letters and markers.
fn pictures(px: &[Rgb], w: usize) -> Vec<bool> {
    let h = px.len() / w;
    let smallest = (w.min(h) / 25).max(12);
    let ink = |x: usize, y: usize| !is_paper(px[y * w + x]);
    let mut keep = vec![false; px.len()];
    let mut seen: Vec<bool> = px.iter().map(|p| is_paper(*p)).collect();
    let mut stack = Vec::new();
    for start in 0..px.len() {
        if seen[start] {
            continue;
        }
        // the box around everything connected to this pixel
        let (mut x0, mut x1, mut y0, mut y1) = (w, 0, h, 0);
        seen[start] = true;
        stack.push(start);
        while let Some(i) = stack.pop() {
            let (x, y) = (i % w, i / w);
            (x0, x1) = (x0.min(x), x1.max(x));
            (y0, y1) = (y0.min(y), y1.max(y));
            let neighbours = [
                (x > 0).then(|| i - 1),
                (x + 1 < w).then(|| i + 1),
                i.checked_sub(w),
                (y + 1 < h).then(|| i + w),
            ];
            for n in neighbours.into_iter().flatten() {
                if !seen[n] {
                    seen[n] = true;
                    stack.push(n);
                }
            }
        }
        // ticks stick out of a picture's frame: cut such edges off
        let row = |y: usize, x0: usize, x1: usize| (x0..=x1).filter(|x| ink(*x, y)).count();
        let column = |x: usize, y0: usize, y1: usize| (y0..=y1).filter(|y| ink(x, *y)).count();
        while y0 < y1 && row(y0, x0, x1) * 2 <= x1 - x0 {
            y0 += 1;
        }
        while y1 > y0 && row(y1, x0, x1) * 2 <= x1 - x0 {
            y1 -= 1;
        }
        while x0 < x1 && column(x0, y0, y1) * 2 <= y1 - y0 {
            x0 += 1;
        }
        while x1 > x0 && column(x1, y0, y1) * 2 <= y1 - y0 {
            x1 -= 1;
        }
        let (width, height) = (x1 - x0 + 1, y1 - y0 + 1);
        if width < smallest || height < smallest {
            continue;
        }
        let edges = row(y0, x0, x1) + row(y1, x0, x1) + column(x0, y0, y1) + column(x1, y0, y1);
        let filled: usize = (y0..=y1).map(|y| row(y, x0, x1)).sum();
        let inside = || (y0..=y1).flat_map(move |y| (x0..=x1).map(move |x| y * w + x));
        if edges * 10 >= 2 * (width + height) * 7
            && filled * 10 >= width * height * 6
            && !one_grey(inside().map(|i| px[i]))
        {
            inside().for_each(|i| keep[i] = true);
            for i in corners(px, w, (x0, x1), (y0, y1)) {
                keep[i] = false;
            }
        }
    }
    keep
}

/// Paper in a rectangle that is connected to its edge: around a box with round corners, say.
/// With the pixels next to it, which are part paper. Empty when that is much of the
/// rectangle: a picture with white in it.
fn corners(px: &[Rgb], w: usize, (x0, x1): (usize, usize), (y0, y1): (usize, usize)) -> Vec<usize> {
    let mut found = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut stack: Vec<usize> = (x0..=x1)
        .flat_map(|x| [y0 * w + x, y1 * w + x])
        .chain((y0..=y1).flat_map(|y| [y * w + x0, y * w + x1]))
        .filter(|i| is_paper(px[*i]))
        .collect();
    let most = (x1 - x0 + 1) * (y1 - y0 + 1) / 7;
    while let Some(i) = stack.pop() {
        if !seen.insert(i) {
            continue;
        }
        found.push(i);
        if found.len() > most {
            return Vec::new();
        }
        if is_paper(px[i]) {
            let (x, y) = (i % w, i / w);
            for (x, y) in [(x.max(1) - 1, y), (x + 1, y), (x, y.max(1) - 1), (x, y + 1)] {
                if (x0..=x1).contains(&x) && (y0..=y1).contains(&y) {
                    stack.push(y * w + x);
                }
            }
        }
    }
    found
}

/// Nearly all of one colour, and that colour a grey?
fn one_grey(px: impl Iterator<Item = Rgb>) -> bool {
    let mut counts = std::collections::HashMap::<Rgb, usize>::new();
    for p in px.step_by(7) {
        *counts.entry(p.map(|v| v >> 4)).or_default() += 1;
    }
    let total: usize = counts.values().sum();
    let most = counts.into_iter().max_by_key(|(_, n)| *n);
    most.is_some_and(|([r, g, b], n)| n * 100 > total * 97 && r == g && g == b)
}

/// Scale to `w`×`h` pixels, in linear light: averaging the stored values would make fine
/// bright detail too dark.
pub fn resize(img: &RgbaImage, w: u32, h: u32) -> RgbaImage {
    let linear: Vec<f32> = (0..256).map(|v| (v as f32 / 255.0).powf(2.2)).collect();
    // colour weighted by opacity, so see-through pixels don't bleed in
    let px: Vec<[f32; 4]> = img
        .pixels()
        .map(|p| {
            let a = p.0[3] as f32 / 255.0;
            let [r, g, b] = [0, 1, 2].map(|i| linear[p.0[i] as usize] * a);
            [r, g, b, a]
        })
        .collect();
    let (from_w, from_h) = (img.width() as usize, img.height() as usize);
    let rows = scale(&px, from_w, from_h, w as usize);
    let columns = scale(&rows, from_h, w as usize, h as usize);
    RgbaImage::from_fn(w, h, |x, y| {
        let [r, g, b, a] = columns[(y * w + x) as usize];
        let back = |v: f32| ((v / a.max(1e-6)).min(1.0).powf(1.0 / 2.2) * 255.0 + 0.5) as u8;
        image::Rgba([back(r), back(g), back(b), (a * 255.0 + 0.5) as u8])
    })
}

/// Scale the rows of a picture to `to` pixels. The result is turned on its side, so that
/// doing it twice scales both directions.
fn scale(px: &[[f32; 4]], w: usize, h: usize, to: usize) -> Vec<[f32; 4]> {
    let mut out = vec![[0.0; 4]; to * h];
    let step = w as f32 / to as f32;
    if to > w {
        // enlarged: between the two nearest pixels
        for x in 0..to {
            let at = ((x as f32 + 0.5) * step - 0.5).clamp(0.0, (w - 1) as f32);
            let (left, part) = (at as usize, at.fract());
            let right = (left + 1).min(w - 1);
            for y in 0..h {
                let (a, b) = (px[y * w + left], px[y * w + right]);
                out[x * h + y] = [0, 1, 2, 3].map(|i| a[i] * (1.0 - part) + b[i] * part);
            }
        }
        return out;
    }
    for x in 0..to {
        let (start, end) = (x as f32 * step, (x + 1) as f32 * step);
        for y in 0..h {
            let mut sum = [0.0; 4];
            for i in start as usize..(end.ceil() as usize).min(w) {
                let covered = (end.min((i + 1) as f32) - start.max(i as f32)).max(0.0);
                for (s, v) in sum.iter_mut().zip(px[y * w + i]) {
                    *s += v * covered;
                }
            }
            out[x * h + y] = sum.map(|s| s / step);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::Rgba;

    const PAGE: Page = Page {
        bg: [16, 16, 16],
        fg: [240, 230, 200],
    };

    fn paper(w: u32, h: u32) -> RgbaImage {
        RgbaImage::from_pixel(w, h, Rgba([255; 4]))
    }

    #[test]
    fn charts_take_the_page_colours() {
        let mut img = paper(100, 50);
        for x in 10..90 {
            img.put_pixel(x, 10, Rgba([0, 0, 0, 255]));
            img.put_pixel(x, 20, Rgba([220, 20, 20, 255]));
        }
        let out = recolor(&img, PAGE).unwrap();
        assert_eq!(out.get_pixel(0, 0).0[3], 0, "paper is see-through");
        assert_eq!(out.get_pixel(50, 10).0, [240, 230, 200, 255]);
        let [r, g, b, a] = out.get_pixel(50, 20).0;
        assert!(r > 200 && g < 60 && b < 60 && a > 230, "red stays red");
    }

    #[test]
    fn photos_are_left_alone() {
        assert!(recolor(&RgbaImage::from_pixel(40, 40, Rgba([0, 0, 0, 255])), PAGE).is_none());
        // even inside a chart: a black and white digit must not be inverted
        let mut img = paper(100, 100);
        for y in 20..80 {
            for x in 20..80 {
                let v = if (45..55).contains(&x) { 200 } else { 0 };
                img.put_pixel(x, y, Rgba([v, v, v, 255]));
            }
        }
        // a tick on its frame
        img.put_pixel(19, 50, Rgba([0, 0, 0, 255]));
        let out = recolor(&img, PAGE).unwrap();
        assert_eq!(out.get_pixel(30, 30).0, [0, 0, 0, 255]);
        assert_eq!(out.get_pixel(50, 30).0, [200, 200, 200, 255]);
        assert_eq!(out.get_pixel(19, 50).0, [240, 230, 200, 255]);
        // while a black bar is ink
        let mut img = paper(100, 100);
        for y in 20..80 {
            for x in 20..80 {
                img.put_pixel(x, y, Rgba([0, 0, 0, 255]));
            }
        }
        assert_eq!(
            recolor(&img, PAGE).unwrap().get_pixel(50, 50).0,
            [240, 230, 200, 255]
        );
    }

    #[test]
    fn round_boxes_have_no_white_corners() {
        let blue = [200, 220, 255, 255];
        let mut img = paper(100, 60);
        for y in 10..50i32 {
            for x in 10..90i32 {
                let (dx, dy) = ((18 - x).max(x - 81).max(0), (18 - y).max(y - 41).max(0));
                if dx * dx + dy * dy <= 64 {
                    img.put_pixel(x as u32, y as u32, Rgba(blue));
                }
            }
        }
        img.put_pixel(50, 30, Rgba([255; 4]));
        let out = recolor(&img, PAGE).unwrap();
        assert_eq!(out.get_pixel(10, 10).0[3], 0, "the corner is paper");
        assert_eq!(out.get_pixel(40, 30).0, blue);
        assert_eq!(out.get_pixel(50, 30).0, [255; 4], "white inside stays");
        // but a mask with a white quarter is a picture
        let mut img = paper(100, 100);
        for y in 20..80 {
            for x in 20..80 {
                if x < 50 || y >= 50 {
                    img.put_pixel(x, y, Rgba([30, 60, 160, 255]));
                }
            }
        }
        let out = recolor(&img, PAGE).unwrap();
        assert_eq!(out.get_pixel(78, 22).0, [255; 4]);
    }

    #[test]
    fn resizing_averages_light() {
        let img = RgbaImage::from_fn(4, 2, |x, _| {
            let v = if x % 2 == 0 { 255 } else { 0 };
            Rgba([v, v, v, 255])
        });
        assert_eq!(resize(&img, 2, 1).get_pixel(0, 0).0, [186, 186, 186, 255]);
        assert_eq!(resize(&img, 8, 4).get_pixel(0, 3).0, [255; 4]);
        assert!(resize(&img, 8, 4).get_pixel(1, 3).0[0] > 200, "smooth");
        // uneven steps
        assert_eq!(resize(&paper(7, 5), 3, 2).get_pixel(2, 1).0, [255; 4]);
        // nothing leaks out of see-through pixels
        let mut img = RgbaImage::new(2, 1);
        img.put_pixel(0, 0, Rgba([255, 0, 0, 255]));
        assert_eq!(resize(&img, 1, 1).get_pixel(0, 0).0, [255, 0, 0, 128]);
    }

    #[test]
    fn old_pictures_are_deleted() {
        let dir = std::env::temp_dir().join(format!("uraynus-clean-{}", std::process::id()));
        let new = write_cached(&dir, b"new", "png").unwrap();
        let old = write_cached(&dir, b"old", "png").unwrap();
        let other = dir.join("notes.txt");
        std::fs::write(&other, "mine").unwrap();
        let month_ago = SystemTime::now() - 30 * DAY;
        let age = |path: &Path| {
            let file = std::fs::File::options().append(true).open(path).unwrap();
            file.set_modified(month_ago).unwrap();
        };
        age(Path::new(&old));
        age(&other);
        // shown again: as good as new
        let used = write_cached(&dir, b"used", "png").unwrap();
        age(Path::new(&used));
        write_cached(&dir, b"used", "png").unwrap();
        clean_cache(&dir);
        assert!(!Path::new(&old).exists());
        assert!(Path::new(&new).exists() && Path::new(&used).exists() && other.exists());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn svg_is_drawn() {
        let svg = r#"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="5"><rect width="10" height="5" fill="red"/></svg>"#;
        let (img, scale) = draw_svg(svg).unwrap();
        assert_eq!(scale, 0.5);
        assert_eq!(img.dimensions(), (20, 10));
        assert_eq!(img.get_pixel(5, 5).0, [255, 0, 0, 255]);
        assert!(draw_svg("<svg").is_none());
    }

    #[test]
    fn a_picture_that_would_fill_the_memory_is_none() {
        let mut gif = std::io::Cursor::new(Vec::new());
        let dot = image::DynamicImage::from(paper(1, 1));
        dot.write_to(&mut gif, image::ImageFormat::Gif).unwrap();
        let mut gif = gif.into_inner();
        assert!(decode(&gif).is_some());
        // width and height
        gif[6..10].copy_from_slice(&[0x10, 0x27, 0x10, 0x27]);
        assert!(decode(&gif).is_none(), "10,000 x 10,000");
    }
}

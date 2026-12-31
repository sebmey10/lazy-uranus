//! Sixel: real pictures for terminals without the kitty protocol, like foot. The format
//! is six rows of pixels at a time, one pass per colour.

use super::image::resize;
use image::RgbaImage;
use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write;

/// Colours most terminals accept in one picture.
const PALETTE: usize = 256;

/// Which part of a picture to encode, and how it is cut into strips.
pub struct Cut {
    /// height of a strip in pixels
    pub strip: u32,
    /// columns of pixels to keep: `from..to`
    pub from: u32,
    pub to: u32,
}

/// Encode at exactly `w`×`h` pixels, as one sixel picture for each strip: the editor draws
/// those that are on screen. What is mostly see-through isn't drawn; soft edges are mixed
/// with `ground`.
pub fn encode(img: &RgbaImage, w: u32, h: u32, ground: super::Rgb, cut: &Cut) -> Vec<String> {
    let img = resize(img, w, h);
    let px: Vec<Option<super::Rgb>> = img
        .pixels()
        .map(|p| {
            let a = p.0[3] as u16;
            let mix = |i: usize| (p.0[i] as u16 * a + ground[i] as u16 * (255 - a)) / 255;
            (a >= 16).then(|| [mix(0) as u8, mix(1) as u8, mix(2) as u8])
        })
        .collect();
    let palette = median_cut(&px);
    let indexes = dither(&px, &palette, w as usize);
    let columns = cut.from.min(w) as usize..cut.to.min(w) as usize;
    indexes
        .chunks((cut.strip.max(1) * w) as usize)
        .map(|strip| {
            let rows = strip.chunks(w as usize);
            let part: Vec<_> = rows.flat_map(|row| &row[columns.clone()]).collect();
            write_strip(&part, &palette, columns.len())
        })
        .collect()
}

fn write_strip(px: &[&Option<u8>], palette: &[super::Rgb], w: usize) -> String {
    if w == 0 {
        return String::new();
    }
    // P2 = 1: pixels that aren't drawn stay as they are
    let mut out = format!("\x1bP0;1;0q\"1;1;{w};{}", px.len() / w);
    let used: BTreeSet<u8> = px.iter().filter_map(|i| **i).collect();
    for i in used {
        // sixel colours are percentages
        let [r, g, b] = palette[i as usize].map(|v| (v as u32 * 100 + 127) / 255);
        let _ = write!(out, "#{i};2;{r};{g};{b}");
    }
    for band in px.chunks(6 * w) {
        let mut rows: BTreeMap<u8, Vec<u8>> = BTreeMap::new();
        for (i, index) in band.iter().enumerate() {
            if let Some(index) = index {
                rows.entry(*index).or_insert_with(|| vec![0; w])[i % w] |= 1 << (i / w);
            }
        }
        for (index, bits) in rows {
            let _ = write!(out, "#{index}");
            let used = bits.iter().rposition(|b| *b != 0).map_or(0, |i| i + 1);
            for run in bits[..used].chunk_by(|a, b| a == b) {
                let c = (b'?' + run[0]) as char;
                if run.len() > 3 {
                    let _ = write!(out, "!{}{c}", run.len());
                } else {
                    out.extend(std::iter::repeat_n(c, run.len()));
                }
            }
            // back to the start of the band for the next colour
            out.push('$');
        }
        out.push('-');
    }
    // a line feed at the end could scroll the screen
    out.truncate(out.trim_end_matches('-').len());
    out + "\x1b\\"
}

/// Colours that fall in the same small cube, added up.
#[derive(Clone, Copy, Default)]
struct Bin {
    count: u64,
    sum: [u64; 3],
}

impl Bin {
    fn average(&self) -> super::Rgb {
        self.sum.map(|s| (s / self.count.max(1)) as u8)
    }
}

/// The small cube a colour falls in: 5 bits per channel.
fn key(c: super::Rgb) -> usize {
    c.iter().fold(0, |k, v| k << 5 | (*v >> 3) as usize)
}

/// Median cut: split the box of colours with the widest spread until there are enough.
fn median_cut(px: &[Option<super::Rgb>]) -> Vec<super::Rgb> {
    let mut bins = vec![Bin::default(); 1 << 15];
    for c in px.iter().flatten() {
        let bin = &mut bins[key(*c)];
        bin.count += 1;
        for i in 0..3 {
            bin.sum[i] += c[i] as u64;
        }
    }
    let used: Vec<Bin> = bins.into_iter().filter(|b| b.count > 0).collect();
    let mut boxes = if used.is_empty() { vec![] } else { vec![used] };
    while boxes.len() < PALETTE {
        // (spread × how much of the picture it is, channel)
        let spread = |bins: &Vec<Bin>| {
            (0..3)
                .map(|i| {
                    let values = bins.iter().map(|b| b.average()[i]);
                    let range = values.clone().max().unwrap_or(0) - values.min().unwrap_or(0);
                    let count: u64 = bins.iter().map(|b| b.count).sum();
                    (range as f64 * (count as f64).sqrt(), i)
                })
                .max_by(|a, b| a.0.total_cmp(&b.0))
                .unwrap_or((0.0, 0))
        };
        let widest = (0..boxes.len())
            .filter(|i| boxes[*i].len() > 1)
            .max_by(|a, b| spread(&boxes[*a]).0.total_cmp(&spread(&boxes[*b]).0));
        let Some(widest) = widest else { break };
        let channel = spread(&boxes[widest]).1;
        let mut bins = boxes.swap_remove(widest);
        bins.sort_by_key(|b| b.average()[channel]);
        let half = bins.iter().map(|b| b.count).sum::<u64>() / 2;
        let mut seen = 0;
        let middle = bins.iter().position(|b| {
            seen += b.count;
            seen > half
        });
        let upper = bins.split_off(middle.unwrap_or(0).clamp(1, bins.len() - 1));
        boxes.push(bins);
        boxes.push(upper);
    }
    boxes
        .iter()
        .map(|bins| {
            let mut all = Bin::default();
            for b in bins {
                all.count += b.count;
                for (s, v) in all.sum.iter_mut().zip(b.sum) {
                    *s += v;
                }
            }
            all.average()
        })
        .collect()
}

/// The palette colour for each pixel. What a pixel is off by is passed on to the ones
/// after it (Floyd-Steinberg), so photos don't fall apart into patches.
fn dither(px: &[Option<super::Rgb>], palette: &[super::Rgb], w: usize) -> Vec<Option<u8>> {
    let mut nearest: Vec<Option<u8>> = vec![None; 1 << 15];
    let mut error = vec![[0i32; 3]; px.len() + w + 1];
    let mut out = vec![None; px.len()];
    for (at, c) in px.iter().enumerate() {
        let Some(c) = c else { continue };
        let wanted = [0, 1, 2].map(|i| (c[i] as i32 + error[at][i] / 16).clamp(0, 255));
        let index = *nearest[key(wanted.map(|v| v as u8))].get_or_insert_with(|| {
            let off =
                |p: &super::Rgb| -> i32 { (0..3).map(|i| (p[i] as i32 - wanted[i]).pow(2)).sum() };
            let best = (0..palette.len()).min_by_key(|i| off(&palette[*i]));
            best.unwrap_or(0) as u8
        });
        out[at] = Some(index);
        let last = at % w == w - 1;
        for (next, share) in [(at + 1, 7), (at + w - 1, 3), (at + w, 5), (at + w + 1, 1)] {
            if last && (share == 7 || share == 1) || at % w == 0 && share == 3 {
                continue;
            }
            for i in 0..3 {
                error[next][i] += (wanted[i] - palette[index as usize][i] as i32) * share;
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::Rgba;

    /// The reverse of `encode`, written from the format's description.
    fn decode(data: &str) -> Vec<Vec<Option<[u8; 3]>>> {
        let body = data.strip_prefix("\x1bP0;1;0q\"").unwrap();
        let body = body.strip_suffix("\x1b\\").unwrap();
        let start = body.find('#').unwrap_or(body.len());
        let size: Vec<usize> = body[..start]
            .trim_end_matches('-')
            .split(';')
            .map(|n| n.parse().unwrap())
            .collect();
        let mut out = vec![vec![None; size[2]]; size[3]];
        let mut colours = std::collections::HashMap::new();
        let (mut x, mut y, mut current, mut repeat) = (0, 0, 0, 1);
        let mut chars = body[start..].chars().peekable();
        let number = |chars: &mut std::iter::Peekable<std::str::Chars>| {
            let mut n = 0;
            while let Some(d) = chars.peek().and_then(|c| c.to_digit(10)) {
                n = n * 10 + d as usize;
                chars.next();
            }
            n
        };
        while let Some(c) = chars.next() {
            match c {
                '#' => {
                    current = number(&mut chars);
                    let mut values = Vec::new();
                    while chars.next_if_eq(&';').is_some() {
                        values.push(number(&mut chars));
                    }
                    if let [2, r, g, b] = values[..] {
                        colours.insert(current, [r, g, b].map(|v| (v * 255 / 100) as u8));
                    }
                }
                '!' => repeat = number(&mut chars),
                '$' => x = 0,
                '-' => (x, y) = (0, y + 6),
                c => {
                    for _ in 0..std::mem::replace(&mut repeat, 1) {
                        for bit in 0..6 {
                            if (c as u8 - b'?') & 1 << bit != 0 {
                                out[y + bit][x] = Some(colours[&current]);
                            }
                        }
                        x += 1;
                    }
                }
            }
        }
        out
    }

    fn whole(img: &RgbaImage) -> String {
        let (w, h) = img.dimensions();
        let cut = Cut {
            strip: h,
            from: 0,
            to: w,
        };
        encode(img, w, h, [0; 3], &cut).remove(0)
    }

    #[test]
    fn strips_make_up_the_picture() {
        let img = RgbaImage::from_fn(20, 50, |x, y| Rgba([x as u8 * 12, y as u8 * 5, 0, 255]));
        let all = decode(&whole(&img));
        let cut = |from, to| {
            let cut = Cut {
                strip: 22,
                from,
                to,
            };
            let strips = encode(&img, 20, 50, [0; 3], &cut);
            strips.iter().map(|s| decode(s)).collect::<Vec<_>>()
        };
        let strips = cut(0, 20);
        assert_eq!(strips.iter().map(Vec::len).collect::<Vec<_>>(), [22, 22, 6]);
        assert_eq!(strips.concat(), all);
        assert_eq!(cut(5, 12)[1][3], all[25][5..12]);
        assert_eq!(cut(5, 99)[2][5], all[49][5..]);
    }

    #[test]
    fn pictures_survive() {
        // a gradient with more colours than fit, and a see-through corner
        let img = RgbaImage::from_fn(90, 40, |x, y| {
            let a = if x < 10 && y < 10 { 0 } else { 255 };
            Rgba([(x * 2) as u8, (y * 6) as u8, 200, a])
        });
        let back = decode(&whole(&img));
        let mut sum = 0i32;
        for (x, y, p) in img.enumerate_pixels() {
            let seen = back[y as usize][x as usize];
            if p.0[3] == 0 {
                assert_eq!(seen, None);
                continue;
            }
            let seen = seen.expect("drawn");
            let off = (0..3).map(|i| seen[i].abs_diff(p.0[i])).max().unwrap();
            assert!(off < 40, "{x},{y}: {seen:?} for {:?}", p.0);
            sum += seen[0] as i32 - p.0[0] as i32;
        }
        assert!(sum.abs() < 90 * 40 * 2, "right on average: {sum}");
    }

    #[test]
    fn few_colours_are_exact() {
        let img = RgbaImage::from_fn(12, 7, |x, _| {
            if x < 6 {
                Rgba([255, 0, 0, 255])
            } else {
                Rgba([0, 0, 255, 255])
            }
        });
        let data = whole(&img);
        let back = decode(&data);
        assert_eq!(back[6][0], Some([255, 0, 0]));
        assert_eq!(back[0][11], Some([0, 0, 255]));
        assert!(data.contains("!6~"), "runs are packed: {data}");
        // nothing to draw
        assert_eq!(decode(&whole(&RgbaImage::new(5, 5)))[0][0], None);
    }
}

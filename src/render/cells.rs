//! Pictures from block characters, for terminals that can't show real ones. Each cell is
//! split in 2×2, 2×3 or 2×4 dots and has two colours.

use super::image::{distance, resize};
use super::text::hex;
use super::{Blocks, Line, Page, Rgb};
use image::RgbaImage;

/// How finely a cell is split. Finer needs newer terminals (or fonts).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash)]
pub enum Dots {
    /// ▚ 2×2: any terminal
    Quadrant,
    /// 🬗 2×3: Unicode 13. Drawn by practically every current terminal itself.
    #[default]
    Sextant,
    /// 2×4: Unicode 16. foot ≥ 1.20, Ghostty, kitty ≥ 0.40; square dots.
    Octant,
}

impl Dots {
    pub fn parse(name: &str) -> Option<Self> {
        match name {
            "quadrant" => Some(Dots::Quadrant),
            "sextant" => Some(Dots::Sextant),
            "octant" => Some(Dots::Octant),
            _ => None,
        }
    }

    fn rows(self) -> u32 {
        match self {
            Dots::Quadrant => 2,
            Dots::Sextant => 3,
            Dots::Octant => 4,
        }
    }

    /// The character for each set of dots; bit 0 is the top left dot, bit 1 the one
    /// right of it, and so on down. None: no character for it in the terminals named above.
    fn characters(self) -> Vec<Option<char>> {
        let count = 1usize << (2 * self.rows());
        let mut out = vec![None; count];
        // half and quarter blocks have been there since the beginning
        const QUADRANTS: [char; 16] = [
            ' ', '▘', '▝', '▀', '▖', '▌', '▞', '▛', '▗', '▚', '▐', '▜', '▄', '▙', '▟', '█',
        ];
        let (mut next, skipped): (u32, &[usize]) = match self {
            Dots::Quadrant => (0, &[]),
            Dots::Sextant => (0x1FB00, &[]),
            // one dot in a corner, two in the middle of a side: characters of another block,
            // which some terminals lack
            Dots::Octant => (0x1CD00, &[0x01, 0x02, 0x40, 0x80, 0x14, 0x28]),
        };
        out[count - 1] = Some('█');
        out[0] = Some(' ');
        for (quadrants, c) in QUADRANTS.iter().enumerate() {
            if let Some(dots) = self.like_quadrant(quadrants) {
                out[dots] = Some(*c);
            }
        }
        if self == Dots::Octant {
            // the lowest and highest one and three quarters
            (out[0xC0], out[0xFC]) = (Some('▂'), Some('▆'));
            (out[0x03], out[0x3F]) = (Some('\u{1FB82}'), Some('\u{1FB85}'));
        }
        // the new characters are in the order of the sets, without those above
        for (dots, c) in out.iter_mut().enumerate() {
            if c.is_none() && !skipped.contains(&dots) {
                *c = char::from_u32(next);
                next += 1;
            }
        }
        out
    }

    /// The set of dots a quadrant character covers, when it doesn't cut dots in half.
    fn like_quadrant(self, quadrants: usize) -> Option<usize> {
        let half = match self {
            Dots::Quadrant => 1,
            Dots::Octant => 2,
            // only the left and the right half
            Dots::Sextant => {
                return match quadrants {
                    0b0101 => Some(0b010101),
                    0b1010 => Some(0b101010),
                    _ => None,
                };
            }
        };
        let mut dots = 0;
        for row in 0..2 * half {
            let pair = quadrants >> (2 * (row / half)) & 3;
            dots |= pair << (2 * row);
        }
        Some(dots)
    }
}

/// Size in cells of a picture of `w`×`h` pixels; a cell is twice as high as wide.
pub fn size_in_cells(w: u32, h: u32, max_cols: u32, max_rows: u32) -> (u32, u32) {
    let (w, h) = (w as f64, h as f64);
    // tiny pictures are enlarged, but not beyond recognition
    let scale = (max_cols as f64 / w)
        .min(2.0 * max_rows as f64 / h)
        .min(1.0);
    let cols = (w * scale).round().max(1.0);
    let rows = (h * scale / 2.0).round().max(1.0);
    (cols as u32, rows as u32)
}

/// Draw with block characters. Groups are named `UraynusPx_<fg>_<bg>`; "none" is the
/// editor's own background, which shows wherever the picture is see-through.
pub fn draw(img: &RgbaImage, blocks: Blocks, page: Option<Page>) -> Vec<Line> {
    let (cols, rows) = size_in_cells(img.width(), img.height(), blocks.cols, blocks.rows);
    let characters = blocks.dots.characters();
    let dot_rows = blocks.dots.rows();
    let dots = resize(img, cols * 2, rows * dot_rows);
    let ground = page.map_or([255; 3], |p| p.bg);
    let on_page = |x: u32, y: u32| -> Rgb {
        let [r, g, b, a] = dots.get_pixel(x, y).0;
        // a line narrower than a dot covers it only partly: draw it stronger, or it fades
        let a = (1.0 - (1.0 - a as f32 / 255.0).powf(2.5)) * 255.0;
        let a = a as u16;
        let mix = |v: u8, g: u8| ((v as u16 * a + g as u16 * (255 - a)) / 255) as u8;
        [mix(r, ground[0]), mix(g, ground[1]), mix(b, ground[2])]
    };
    let name = |c: Rgb| match page {
        Some(p) if distance(c, p.bg) < 14 => "none".to_string(),
        _ => hex(c),
    };
    let mut lines = Vec::with_capacity(rows as usize);
    for row in 0..rows {
        let mut line = Line::new();
        for col in 0..cols {
            let cell: Vec<Rgb> = (0..dot_rows)
                .flat_map(|y| [(0, y), (1, y)])
                .map(|(x, y)| on_page(col * 2 + x, row * dot_rows + y))
                .collect();
            let (set, fg, bg) = two_colours(&cell, &characters, |c| name(c) == "none");
            let (fg, bg) = (name(fg), name(bg));
            let c = characters[set].unwrap_or(' ');
            let (c, hl) = if fg == bg {
                (' ', format!("UraynusPx_{bg}_{bg}"))
            } else {
                (c, format!("UraynusPx_{fg}_{bg}"))
            };
            super::text::push_chunk(&mut line, c.into(), &hl);
        }
        lines.push(line);
    }
    lines
}

/// Split a cell's dots in two groups so that drawing each in its average colour is as
/// close to the picture as possible. Returns (dots in the first colour, both colours).
/// The first colour is never the page: characters can't be drawn in "no colour".
fn two_colours(
    cell: &[Rgb],
    characters: &[Option<char>],
    is_page: impl Fn(Rgb) -> bool,
) -> (usize, Rgb, Rgb) {
    let value = |p: Rgb| p.map(i32::from);
    let all = cell.iter().fold([0; 3], |s, p| add(s, value(*p)));
    let average = |sum: [i32; 3], n: i32| sum.map(|s| ((s + n / 2) / n.max(1)) as u8);
    let mut best = (
        0,
        average(all, cell.len() as i32),
        average(all, cell.len() as i32),
    );
    let mut most = 0.0;
    for (set, c) in characters.iter().enumerate() {
        if c.is_none() || set == 0 || set == characters.len() - 1 {
            continue;
        }
        let (mut sum, mut n) = ([0; 3], 0);
        for (i, p) in cell.iter().enumerate() {
            if set & 1 << i != 0 {
                sum = add(sum, value(*p));
                n += 1;
            }
        }
        let rest = [0, 1, 2].map(|i| all[i] - sum[i]);
        let m = cell.len() as i32 - n;
        // least squared error = largest distance between the averages, by group size
        let square = |s: [i32; 3], n: i32| s.iter().map(|v| (v * v) as f32).sum::<f32>() / n as f32;
        let between = square(sum, n) + square(rest, m) - square(all, n + m);
        let ink = average(sum, n);
        if between > most + 0.5 && !is_page(ink) {
            most = between;
            best = (set, ink, average(rest, m));
        }
    }
    if distance(best.1, best.2) < 12 {
        let flat = average(all, cell.len() as i32);
        return (0, flat, flat);
    }
    best
}

fn add(a: [i32; 3], b: [i32; 3]) -> [i32; 3] {
    [a[0] + b[0], a[1] + b[1], a[2] + b[2]]
}

#[cfg(test)]
mod tests {
    use super::super::text::{line_text, line_width};
    use super::*;
    use image::Rgba;

    const PAGE: Page = Page {
        bg: [16, 16, 16],
        fg: [240, 230, 200],
    };

    fn blocks(cols: u32, rows: u32, dots: Dots) -> Blocks {
        Blocks { cols, rows, dots }
    }

    #[test]
    fn characters_match_unicode() {
        let sextants = Dots::Sextant.characters();
        assert!(sextants.iter().all(Option::is_some));
        assert_eq!(sextants[0b000001], Some('\u{1FB00}')); // BLOCK SEXTANT-1
        assert_eq!(sextants[0b010101], Some('▌'));
        assert_eq!(sextants[0b111110], Some('\u{1FB3B}')); // BLOCK SEXTANT-23456
        let octants = Dots::Octant.characters();
        assert_eq!(octants[0b0000_0100], Some('\u{1CD00}')); // BLOCK OCTANT-3
        assert_eq!(octants[0b0000_0110], Some('\u{1CD01}')); // BLOCK OCTANT-23
        assert_eq!(octants[0b0000_0111], Some('\u{1CD02}')); // BLOCK OCTANT-123
        assert_eq!(octants[0b1111_1110], Some('\u{1CDE5}')); // BLOCK OCTANT-2345678
        assert_eq!(octants[0b0000_1111], Some('▀'));
        assert_eq!(octants.iter().filter(|c| c.is_none()).count(), 6);
        assert!(
            octants
                .iter()
                .flatten()
                .all(|c| line_width(&vec![(c.to_string(), String::new())]) == 1)
        );
    }

    #[test]
    fn pictures_keep_their_shape() {
        let img = RgbaImage::from_pixel(200, 100, Rgba([255, 0, 0, 255]));
        let red = hex([255, 0, 0]);
        for dots in [Dots::Quadrant, Dots::Sextant, Dots::Octant] {
            let lines = draw(&img, blocks(80, 30, dots), None);
            assert_eq!(lines.len(), 20);
            assert_eq!(
                lines[0],
                [(" ".repeat(80), format!("UraynusPx_{red}_{red}"))]
            );
            // the height limit wins
            let lines = draw(&img, blocks(200, 10, dots), None);
            assert_eq!((lines.len(), line_width(&lines[0])), (10, 40));
        }
        assert_eq!(size_in_cells(28, 28, 80, 20), (28, 14));
        assert_eq!(size_in_cells(5000, 10, 80, 20), (80, 1));
        assert_eq!(size_in_cells(10, 5000, 80, 20), (1, 20));
    }

    #[test]
    fn ink_is_drawn_and_paper_is_not() {
        // one dot of ink per cell, in each place: the page never becomes a colour
        for dots in [Dots::Quadrant, Dots::Sextant, Dots::Octant] {
            for i in 0..2 * dots.rows() {
                let mut img = RgbaImage::new(2, dots.rows());
                img.put_pixel(i % 2, i / 2, Rgba([255, 255, 255, 255]));
                let cell: Vec<Rgb> = img
                    .pixels()
                    .map(|p| if p.0[3] > 0 { [255; 3] } else { PAGE.bg })
                    .collect();
                let page = |c| distance(c, PAGE.bg) < 10;
                let (set, ink, rest) = two_colours(&cell, &dots.characters(), page);
                assert!(set & 1 << i != 0, "{dots:?} {i}: {set:b}");
                assert!(ink[0] > 100 && page(rest), "{ink:?} {rest:?}");
            }
        }
        let empty = draw(
            &RgbaImage::new(40, 40),
            blocks(10, 5, Dots::Sextant),
            Some(PAGE),
        );
        assert_eq!(empty[0], [(" ".repeat(10), "UraynusPx_none_none".into())]);
        assert!(line_text(&empty[0]).trim().is_empty());
    }
}

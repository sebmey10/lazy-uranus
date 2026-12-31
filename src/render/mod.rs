//! Turn nbformat outputs into styled "virtual lines" for Neovim. This file picks the best
//! form of each output; the modules know how to draw one kind of thing each.

mod cells;
mod chart;
mod html;
mod image;
mod latex;
mod markdown;
mod screen;
mod sixel;
mod table;
mod text;
mod traceback;

pub use screen::append_stream;
pub use text::plain;

use base64::Engine;
use serde::Serialize;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::path::PathBuf;
use std::sync::{LazyLock, Mutex};
use text::{Row, dim};

/// Text and highlight group. The group may be a dynamic one, see docs/PROTOCOL.md.
pub type Chunk = (String, String);
pub type Line = Vec<Chunk>;
pub type Rgb = [u8; 3];

const OUTPUT: &str = "UraynusOutput";
const STDERR: &str = "UraynusStderr";
const DIM: &str = "UraynusDim";
const QUIET: &str = "UraynusQuiet";
const NOTE: &str = "UraynusImage";
const BOLD: &str = "UraynusMdBold";
const ITALIC: &str = "UraynusMdItalic";
const CODE: &str = "UraynusMdCode";
const LINK: &str = "UraynusMdLink";
const TABLE_RULE: &str = "UraynusMdTable";

#[derive(Debug, Default, Clone, Serialize)]
pub struct Rendered {
    pub lines: Vec<Line>,
    pub images: Vec<Image>,
    pub files: Vec<String>,
    pub truncated: usize,
    /// where in the notebook the cell failed, when the traceback says so
    pub error: Option<ErrorAt>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ErrorAt {
    /// execution count of the cell holding the line
    pub count: i64,
    /// 1-based line in that cell
    pub line: usize,
    /// what that line says: a formatter may have moved it since
    pub code: String,
    pub message: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct Image {
    pub path: String,
    pub mime: String,
    /// index into `lines` of the first line it takes (a placeholder when the editor shows
    /// the picture itself)
    pub line: usize,
    /// size it is meant to be shown at, in pixels of an ordinary screen
    pub width: u32,
    pub height: u32,
}

/// How to render outputs.
#[derive(Debug, Clone, Hash, PartialEq)]
pub struct Opts {
    /// about how many screen rows of text an output may take (0 = no limit)
    pub max_lines: usize,
    /// screen columns there are for outputs
    pub width: usize,
    pub image_dir: PathBuf,
    /// Draw images as coloured block characters.
    /// None = the editor shows the files itself.
    pub blocks: Option<Blocks>,
    /// Charts on white paper are recoloured to match. Display only: the notebook keeps
    /// the original image.
    pub page: Option<Page>,
}

/// Size limit of block images, in terminal cells.
#[derive(Debug, Clone, Copy, Hash, PartialEq)]
pub struct Blocks {
    pub cols: u32,
    pub rows: u32,
    pub dots: cells::Dots,
}

/// Background and text colour of the editor.
#[derive(Debug, Clone, Copy, Hash, PartialEq)]
pub struct Page {
    pub bg: Rgb,
    pub fg: Rgb,
}

impl Page {
    /// {"bg": "#rrggbb", "fg": "#rrggbb"}
    fn parse(p: &Value) -> Option<Self> {
        let color = |name: &str| -> Option<Rgb> {
            let hex = p[name].as_str()?.strip_prefix('#')?;
            let n = u32::from_str_radix(hex, 16)
                .ok()
                .filter(|_| hex.len() == 6)?;
            Some([(n >> 16) as u8, (n >> 8) as u8, n as u8])
        };
        Some(Page {
            bg: color("bg")?,
            fg: color("fg")?,
        })
    }
}

impl Default for Opts {
    fn default() -> Self {
        Opts {
            max_lines: 0,
            width: 100,
            image_dir: std::env::temp_dir().join("lazy-uraynus"),
            blocks: None,
            page: None,
        }
    }
}

impl Opts {
    /// Apply the parameters of a `configure` request; what it doesn't name stays.
    pub fn configure(&mut self, p: &Value) {
        if let Some(n) = p["max_lines"].as_u64() {
            self.max_lines = n as usize;
        }
        if let Some(n) = p["width"].as_u64() {
            self.width = n.max(20) as usize;
        }
        if let Some(blocks) = p.get("blocks") {
            let size = |name: &str, default| blocks[name].as_u64().unwrap_or(default) as u32;
            self.blocks = blocks.is_object().then(|| Blocks {
                cols: size("cols", 100),
                rows: size("rows", 28),
                dots: blocks["dots"]
                    .as_str()
                    .and_then(cells::Dots::parse)
                    .unwrap_or_default(),
            });
        }
        if let Some(page) = p.get("page") {
            self.page = Page::parse(page);
        }
    }

    /// Delete old files from the image cache.
    pub fn clean_cache(&self) {
        image::clean_cache(&self.image_dir);
    }
}

/// Render a cell's outputs.
pub fn render(outputs: &[Value], o: &Opts) -> Rendered {
    let mut r = Rendered::default();
    // text outputs in a row are folded together: a loop may print to stdout and stderr in
    // turn a thousand times
    let mut text: Vec<Row> = Vec::new();
    for out in outputs {
        match out["output_type"].as_str().unwrap_or("") {
            "stream" => text.extend(stream(out, o)),
            "error" => {
                r.push_text(&mut text, o);
                let (lines, at) = traceback::error_lines(out, o.width);
                r.push_text(&mut lines.into_iter().map(Row::Line).collect(), o);
                r.error = at;
            }
            "execute_result" | "display_data" => match display(&out["data"], &out["metadata"], o) {
                Display::Text(lines) => text.extend(lines.into_iter().map(Row::Line)),
                Display::Blocks(blocks) => {
                    r.push_text(&mut text, o);
                    r.push(blocks);
                }
            },
            _ => {}
        }
    }
    r.push_text(&mut text, o);
    r
}

impl Rendered {
    fn push_text(&mut self, rows: &mut Vec<Row>, o: &Opts) {
        let (lines, hidden) = text::fold(std::mem::take(rows), o);
        self.lines.extend(lines);
        self.truncated += hidden;
    }

    fn push(&mut self, other: Rendered) {
        // tables and pictures in a row need air between them
        let after_picture = self
            .images
            .last()
            .is_some_and(|i| i.line + 1 >= self.lines.len());
        if !self.lines.is_empty() && !after_picture && other.images.is_empty() {
            let blank = |l: &Line| l.iter().all(|c| c.0.trim().is_empty());
            if !self.lines.last().is_some_and(blank) && self.lines.len() > 1 {
                self.lines.push(Line::new());
            }
        }
        let start = self.lines.len();
        self.lines.extend(other.lines);
        self.images.extend(other.images.into_iter().map(|i| Image {
            line: i.line + start,
            ..i
        }));
        self.files.extend(other.files);
        self.truncated += other.truncated;
    }
}

pub fn data_text(v: &Value) -> String {
    crate::notebook::join_source(v)
}

fn stream(out: &Value, o: &Opts) -> Vec<Row> {
    let joined;
    let text = match &out["text"] {
        Value::String(s) => s,
        other => {
            joined = data_text(other);
            &joined
        }
    };
    if out["name"] != "stderr" {
        return text::stream_rows(text, OUTPUT, o);
    }
    traceback::readable_stderr(text::stream_rows(text, STDERR, o))
}

#[derive(Clone)]
enum Display {
    /// can be folded together with printed text
    Text(Vec<Line>),
    Blocks(Rendered),
}

/// Display outputs already rendered. They never change, while a cell that keeps printing
/// is rendered again and again.
static SEEN: LazyLock<Mutex<HashMap<u64, Display>>> = LazyLock::new(Mutex::default);

fn display(data: &Value, metadata: &Value, o: &Opts) -> Display {
    let mut key = DefaultHasher::new();
    (data, metadata, o).hash(&mut key);
    let key = key.finish();
    let mut seen = SEEN.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(done) = seen.get(&key) {
        let files_exist = match done {
            Display::Text(_) => true,
            Display::Blocks(r) => {
                let mut paths = r.images.iter().map(|i| &i.path).chain(&r.files);
                paths.all(|p| std::path::Path::new(p).exists())
            }
        };
        if files_exist {
            return done.clone();
        }
    }
    let done = draw(data, metadata, o);
    if seen.len() >= 500 {
        seen.clear();
    }
    seen.insert(key, done.clone());
    done
}

/// Pick the best of the forms an object offers.
fn draw(data: &Value, metadata: &Value, o: &Opts) -> Display {
    let get = |mime: &str| data.get(mime).map(data_text);
    let source = |mime: &str| get(mime).map(|s| text::clean_source(&s));
    let mut r = Rendered::default();
    for mime in ["image/png", "image/jpeg", "image/gif", "image/webp"] {
        if let Some(s) = get(mime) {
            let s: String = s.split_whitespace().collect();
            if let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(s)
                && picture(&mut r, &bytes, mime, metadata, o)
            {
                return Display::Blocks(r);
            }
        }
    }
    if let Some(svg) = get("image/svg+xml")
        && svg_picture(&mut r, &svg, o)
    {
        return Display::Blocks(r);
    }
    if let Some((page, title)) = chart::page(data) {
        r.files
            .extend(image::write_cached(&o.image_dir, page.as_bytes(), "html"));
        r.lines.push(vec![
            (format!("󰄧 {title}"), NOTE.into()),
            (
                " · <leader>jo opens it in your browser".into(),
                QUIET.into(),
            ),
        ]);
        return Display::Blocks(r);
    }

    let plain = get("text/plain");
    // "<IPython.core.display.HTML object>": the object has nothing to say as text
    let only_name = |s: &String| s.starts_with('<') && s.ends_with('>') && !s.contains('\n');
    let plain_says = plain.as_ref().filter(|s| !only_name(s));
    if let Some(html) = get("text/html") {
        r.files.extend(image::write_cached(
            &o.image_dir,
            chart::whole_page(&html).as_bytes(),
            "html",
        ));
        let is_table = html.contains("class=\"dataframe\"")
            && !plain_says.is_some_and(|s| s.starts_with("Empty DataFrame"));
        if plain_says.is_none() || is_table {
            draw_html(&mut r, &text::clean_source(&html), metadata, o);
            return Display::Blocks(r);
        }
    }
    let lines = if let Some(md) = source("text/markdown") {
        markdown::lines(&md, o.width)
    } else if let Some(s) = plain_says {
        text::ansi_lines(s.trim_end_matches('\n'), OUTPUT)
    } else if let Some(tex) = source("text/latex") {
        let math = latex::display(&tex);
        math.into_iter().map(|l| vec![(l, OUTPUT.into())]).collect()
    } else if let Some(v) = json_data(data) {
        text::ansi_lines(&pretty_json(v, 0, o.width), OUTPUT)
    } else if let Some(s) = plain {
        text::ansi_lines(&s, OUTPUT)
    } else {
        let mimes: Vec<&str> = data
            .as_object()
            .into_iter()
            .flatten()
            .map(|(k, _)| k.as_str())
            .collect();
        vec![dim(format!("[{}]", mimes.join(", ")))]
    };
    if r.files.is_empty() {
        return Display::Text(lines);
    }
    r.push_text(&mut lines.into_iter().map(Row::Line).collect(), o);
    Display::Blocks(r)
}

fn json_data(data: &Value) -> Option<&Value> {
    let mut entries = data.as_object()?.iter();
    entries
        .find(|(k, _)| k.contains("json") && !k.contains("widget"))
        .map(|(_, v)| v)
}

fn short_json(v: &Value) -> String {
    let join = |items: Vec<String>| items.join(", ");
    match v {
        Value::Array(a) => format!("[{}]", join(a.iter().map(short_json).collect())),
        Value::Object(o) => {
            let entry = |(k, v): (&String, &Value)| format!("{}: {}", json!(k), short_json(v));
            format!("{{{}}}", join(o.iter().map(entry).collect()))
        }
        _ => v.to_string(),
    }
}

/// Indented, but what fits on a line stays on one: a list of numbers isn't a column.
fn pretty_json(v: &Value, indent: usize, width: usize) -> String {
    let short = short_json(v);
    if indent + short.len() <= width.min(80) {
        return short;
    }
    let next = |v: &Value| pretty_json(v, indent + 2, width);
    let (items, open, close): (Vec<String>, _, _) = match v {
        Value::Array(a) => (a.iter().map(next).collect(), '[', ']'),
        Value::Object(o) => {
            let entry = |(k, v): (&String, &Value)| format!("{}: {}", json!(k), next(v));
            (o.iter().map(entry).collect(), '{', '}')
        }
        _ => return short,
    };
    let (inner, outer) = (" ".repeat(indent + 2), " ".repeat(indent));
    let items = items.join(&format!(",\n{inner}"));
    format!("{open}\n{inner}{items}\n{outer}{close}")
}

fn draw_html(r: &mut Rendered, html: &str, metadata: &Value, o: &Opts) {
    for block in html::blocks(html) {
        if !r.lines.is_empty() {
            r.lines.push(Line::new());
        }
        match block {
            html::Block::Lines(lines) => {
                r.push_text(&mut lines.into_iter().map(Row::Line).collect(), o)
            }
            html::Block::Table(t) => {
                let (lines, hidden) = table::layout(&t, o.width, o.max_lines);
                r.lines.extend(lines);
                r.truncated += hidden;
            }
            html::Block::Image(bytes) => {
                picture(r, &bytes, "image/png", metadata, o);
            }
        }
    }
    if r.lines.is_empty() {
        r.lines.push(vec![
            ("󰖟 web output".into(), NOTE.into()),
            (
                " · <leader>jo opens it in your browser".into(),
                QUIET.into(),
            ),
        ]);
    }
}

/// Add a picture. False when it can't be read.
fn picture(r: &mut Rendered, bytes: &[u8], mime: &str, metadata: &Value, o: &Opts) -> bool {
    let Some(img) = image::decode(bytes) else {
        return false;
    };
    // photos come as JPEG; matplotlib says when a see-through plot is meant for a dark page
    let recolor = mime == "image/png"
        && metadata["image/png"]["needs_background"] != "dark"
        && metadata["needs_background"] != "dark";
    let recolored = o
        .page
        .filter(|_| recolor)
        .and_then(|p| image::recolor(&img, p));
    let (bytes, mime) = match &recolored {
        Some(img) => (image::encode_png(img).unwrap_or_default(), "image/png"),
        None => (bytes.to_vec(), mime),
    };
    let shown = recolored.unwrap_or(img);
    // a sharper picture ("retina") says how large it is meant to be
    let meant = |side: &str| {
        metadata["image/png"][side]
            .as_f64()
            .or(metadata[side].as_f64())
    };
    let (w, h) = (shown.width() as f64, shown.height() as f64);
    let scale = match (meant("width"), meant("height")) {
        (Some(width), _) if width >= 1.0 => width / w,
        (_, Some(height)) if height >= 1.0 => height / h,
        _ => 1.0,
    };
    place(r, &shown, scale, &bytes, mime, o)
}

fn svg_picture(r: &mut Rendered, svg: &str, o: &Opts) -> bool {
    let Some((img, scale)) = image::draw_svg(svg) else {
        return false;
    };
    let img = o.page.and_then(|p| image::recolor(&img, p)).unwrap_or(img);
    let bytes = image::encode_png(&img).unwrap_or_default();
    place(r, &img, scale, &bytes, "image/png", o)
}

/// `scale`: how large it is meant to be shown, compared with its pixels.
fn place(
    r: &mut Rendered,
    img: &::image::RgbaImage,
    scale: f64,
    bytes: &[u8],
    mime: &str,
    o: &Opts,
) -> bool {
    let ext = mime.rsplit('/').next().unwrap_or("png");
    let Some(path) = image::write_cached(&o.image_dir, bytes, ext) else {
        return false;
    };
    let size = |pixels: u32| ((pixels as f64 * scale).round() as u32).max(1);
    let (width, height) = (size(img.width()), size(img.height()));
    r.images.push(Image {
        path,
        mime: mime.into(),
        line: r.lines.len(),
        width,
        height,
    });
    match o.blocks {
        Some(blocks) => {
            let cols = blocks.cols.min(o.width as u32);
            r.lines
                .extend(cells::draw(img, Blocks { cols, ..blocks }, o.page));
        }
        None => r
            .lines
            .push(vec![(format!("󰋩 picture {width}×{height}"), NOTE.into())]),
    }
    true
}

/// A picture file as the terminal gets it: `{path, width, height}` in pixels, and
/// - `canvas: [width, height]`: a PNG of that size with the picture at its top left, or
/// - `strip`: sixel pictures of that height which make up the whole; `bg` ("#rrggbb") is the
///   colour behind it, `from` and `to` the columns of pixels wanted.
pub fn for_terminal(p: &Value) -> Option<Value> {
    let size = |v: &Value| v.as_u64().filter(|n| (1..=10_000).contains(n));
    let (w, h) = (size(&p["width"])? as u32, size(&p["height"])? as u32);
    let img = image::decode(&std::fs::read(p["path"].as_str()?).ok()?)?;
    if let Some(strip) = size(&p["strip"]) {
        let bg = Page::parse(&json!({"bg": p["bg"], "fg": p["bg"]})).map_or([255; 3], |p| p.bg);
        let cut = sixel::Cut {
            strip: strip as u32,
            from: p["from"].as_u64().unwrap_or(0) as u32,
            to: p["to"].as_u64().unwrap_or(w as u64) as u32,
        };
        return Some(json!({"strips": sixel::encode(&img, w, h, bg, &cut)}));
    }
    let canvas = (size(&p["canvas"][0])? as u32, size(&p["canvas"][1])? as u32);
    let png = image::encode_png(&image::on_canvas(&img, w, h, canvas))?;
    let data = base64::engine::general_purpose::STANDARD.encode(png);
    Some(json!({ "png": data }))
}

/// Maths of a text cell, as lines to show: one, unless it stands on its own.
pub fn maths(source: &str) -> Value {
    let alone = ["$$", "\\[", "\\begin"]
        .iter()
        .any(|s| source.starts_with(s));
    match alone {
        true => json!(latex::display(source)),
        false => json!([latex::inline(source)]),
    }
}

/// A picture in a text cell, shown `width` pixels wide if given. None: not a picture.
pub fn text_picture(bytes: &[u8], width: Option<u32>, o: &Opts) -> Option<Rendered> {
    let mut o = o.clone();
    if let (Some(w), Some(blocks)) = (width, &mut o.blocks) {
        // a character is about 8 pixels wide in a browser
        blocks.cols = blocks.cols.min(w.div_ceil(8)).max(1);
    }
    let mut r = Rendered::default();
    let start = &bytes[..bytes.len().min(1000)];
    let ok = if String::from_utf8_lossy(start).contains("<svg") {
        svg_picture(&mut r, &String::from_utf8_lossy(bytes), &o)
    } else {
        let png = bytes.starts_with(b"\x89PNG");
        let mime = if png { "image/png" } else { "image/jpeg" };
        picture(&mut r, bytes, mime, &Value::Null, &o)
    };
    let img = r.images.first_mut().filter(|_| ok)?;
    if let Some(w) = width {
        img.height = (img.height * w).div_ceil(img.width);
        img.width = w;
    }
    Some(r)
}

/// Everything a cell printed, for the full-output viewer (`<leader>jo`): text without
/// limits, whole tracebacks, and the original pictures.
pub fn everything(outputs: &[Value], o: &Opts) -> Rendered {
    let full = Opts {
        max_lines: 0,
        width: 10_000,
        blocks: None,
        page: None,
        ..o.clone()
    };
    let mut all = Rendered::default();
    for out in outputs {
        if out["output_type"] == "error" {
            let traceback = out["traceback"].as_array().into_iter().flatten();
            let traceback: Vec<&str> = traceback.filter_map(Value::as_str).collect();
            if !traceback.is_empty() {
                all.lines
                    .extend(text::ansi_lines(&traceback.join("\n"), OUTPUT));
                continue;
            }
        }
        if out["name"] == "stderr" {
            // as it came: `render` shortens warnings
            all.lines
                .extend(text::ansi_lines(&data_text(&out["text"]), STDERR));
            continue;
        }
        let r = render(std::slice::from_ref(out), &full);
        let start = all.lines.len();
        all.lines.extend(r.lines);
        all.images.extend(r.images.into_iter().map(|i| Image {
            line: i.line + start,
            ..i
        }));
        all.files.extend(r.files);
    }
    all
}

impl Rendered {
    /// Bytes of text.
    pub fn size(&self) -> usize {
        self.lines.iter().map(line_size).sum()
    }

    pub fn text(&self) -> String {
        let lines: Vec<String> = self.lines.iter().map(text::line_text).collect();
        lines.join("\n")
    }

    /// Keep about `keep` bytes at each end, with a note in between. Pictures lose their
    /// place, so they go too.
    pub fn drop_middle(&mut self, keep: usize, note: &str) {
        fn fitting<'a>(lines: impl Iterator<Item = &'a Line>, mut room: usize) -> usize {
            lines
                .take_while(|l| {
                    let fits = line_size(l) <= room;
                    room = room.saturating_sub(line_size(l));
                    fits
                })
                .count()
        }
        let start = fitting(self.lines.iter(), keep);
        let end = self.lines.len() - fitting(self.lines.iter().rev(), keep);
        let note = dim(format!("[… {note} …]"));
        self.lines.splice(start..end.max(start), [note]);
        self.images.clear();
    }
}

fn line_size(line: &Line) -> usize {
    line.iter().map(|c| c.0.len()).sum::<usize>() + 1
}

#[cfg(test)]
mod tests {
    use super::*;
    use text::line_text;

    fn opts(name: &str) -> Opts {
        let dir = format!("uraynus-{name}-{}", std::process::id());
        Opts {
            image_dir: std::env::temp_dir().join(dir),
            ..Opts::default()
        }
    }

    fn display_data(data: Value) -> Value {
        json!({"output_type": "display_data", "data": data, "metadata": {}})
    }

    fn shown(data: Value, o: &Opts) -> Vec<String> {
        let r = render(&[display_data(data)], o);
        r.lines.iter().map(line_text).collect()
    }

    fn print(name: &str, text: &str) -> Value {
        json!({"output_type": "stream", "name": name, "text": text})
    }

    fn png(w: u32, h: u32, color: [u8; 4]) -> String {
        let img = ::image::RgbaImage::from_pixel(w, h, ::image::Rgba(color));
        base64::engine::general_purpose::STANDARD.encode(image::encode_png(&img).unwrap())
    }

    #[test]
    fn outputs_in_a_row_fold_together() {
        let outs: Vec<Value> = (0..1000)
            .map(|i| print(["stdout", "stderr"][i % 2], &format!("{i}\n")))
            .collect();
        let o = Opts {
            max_lines: 30,
            ..Opts::default()
        };
        let r = render(&outs, &o);
        assert_eq!((r.lines.len(), r.truncated), (30, 971));
        assert_eq!(line_text(&r.lines[29]), "999");
        // Jupyter saves streams as lists of lines
        let out = json!({"output_type": "stream", "name": "stdout", "text": ["a\n", "b"]});
        assert_eq!(render(&[out], &o).lines.len(), 2);
    }

    #[test]
    fn best_form_wins() {
        let o = opts("forms");
        let frame = "<table border=\"1\" class=\"dataframe\"><thead><tr><th></th><th>a</th></tr>\
                     </thead><tbody><tr><th>0</th><td>1</td></tr></tbody></table>";
        for (data, text) in [
            (json!({"text/plain": "42"}), "42"),
            (
                json!({"text/plain": "   a\n0  1", "text/html": frame}),
                "   a|────|0  1",
            ),
            (
                json!({"text/plain": "Tree()", "text/html": "<div>big</div>"}),
                "Tree()",
            ),
            (
                json!({"text/plain": "<X object>", "text/html": "<b>hi</b>"}),
                "hi",
            ),
            (json!({"text/plain": "<X object>"}), "<X object>"),
            (json!({"text/plain": "<M>", "text/latex": "$x^2$"}), "x²"),
            (json!({"text/plain": "<M>", "text/markdown": "**b**"}), "b"),
            (
                json!({"text/plain": "<J>", "application/json": {"a": [1, 2]}}),
                r#"{"a": [1, 2]}"#,
            ),
            (
                json!({"text/plain": "bar", "application/vnd.jupyter.widget-view+json": {}}),
                "bar",
            ),
            (json!({"application/x-other": "?"}), "[application/x-other]"),
            (
                json!({"image/png": "not base64!", "text/plain": "fig"}),
                "fig",
            ),
        ] {
            assert_eq!(shown(data.clone(), &o).join("|"), text, "{data}");
        }
        std::fs::remove_dir_all(&o.image_dir).unwrap();
    }

    #[test]
    fn charts_become_pages() {
        let o = opts("charts");
        let title = "\u{1b}[31mLoss\u{7}</script><!--";
        let spec = json!({"data": [{"y": [1, 2]}], "layout": {"title": {"text": title}}});
        let data = json!({"application/vnd.plotly.v1+json": spec, "text/plain": "Figure()"});
        let r = render(&[display_data(data)], &o);
        let html = std::fs::read_to_string(&r.files[0]).unwrap();
        assert!(html.contains("Plotly.newPlot") && html.contains("\"y\":[1,2]"));
        assert!(!html.contains("Loss\u{7}<"), "a title can't end the script");
        let label = "interactive plotly chart “Loss</script><!--” · <leader>jo";
        assert!(line_text(&r.lines[0]).contains(label), "{:?}", r.lines);
        // the library's own page is used when there is one
        let altair =
            json!({"text/html": "<script>vegaEmbed()</script>", "text/plain": "alt.Chart(...)"});
        assert!(shown(altair, &o)[0].contains("interactive vega chart"));
        std::fs::remove_dir_all(&o.image_dir).unwrap();
    }

    #[test]
    fn pictures_are_saved_once_and_drawn() {
        let mut o = opts("pictures");
        let out = display_data(json!({"image/png": png(8, 4, [255, 0, 0, 255])}));
        let r = render(&[print("stdout", "a\n"), out.clone(), out.clone()], &o);
        assert_eq!((r.images[0].line, r.images[1].line), (1, 2));
        assert_eq!((r.images[0].width, r.images[0].height), (8, 4));
        assert_eq!(r.images[0].path, r.images[1].path);
        assert_eq!(line_text(&r.lines[1]), "󰋩 picture 8×4");
        // deleted behind our back: written again
        std::fs::remove_file(&r.images[0].path).unwrap();
        let r = render(std::slice::from_ref(&out), &o);
        assert!(std::path::Path::new(&r.images[0].path).exists());
        // block characters instead of the placeholder
        o.configure(&json!({"blocks": {"dots": "octant"}}));
        let r = render(&[out], &o);
        assert_eq!(r.lines.len(), 2);
        assert!(r.lines[0][0].1.starts_with("UraynusPx_"));
        std::fs::remove_dir_all(&o.image_dir).unwrap();
    }

    #[test]
    fn viewer_gets_everything_as_it_was() {
        let mut o = opts("viewer");
        o.configure(&json!({"max_lines": 5, "page": {"bg": "#101010", "fg": "#eeeeee"}}));
        let white = display_data(json!({"image/png": png(20, 20, [255; 4])}));
        let long = print("stdout", &"x\n".repeat(50));
        let error = json!({"output_type": "error", "ename": "E", "evalue": "m", "traceback": [
            "E  Traceback (most recent call last)", "Cell In[1], line 1\n----> 1 f()"]});
        let shown = render(&[white.clone(), long.clone()], &o);
        let mut all = everything(&[white, long, error], &o);
        assert_ne!(shown.images[0].path, all.images[0].path, "not recoloured");
        let text = all.text();
        assert_eq!(text.matches("x\n").count(), 50);
        assert!(text.ends_with("----> 1 f()"));
        all.drop_middle(15, "cut");
        assert_eq!(all.text(), "[… cut …]\n----> 1 f()");
        std::fs::remove_dir_all(&o.image_dir).unwrap();
    }

    /// The engine must never go down because of an output.
    #[test]
    fn nothing_panics() {
        const PIECES: &[&str] = &[
            "\x1b[",
            "\x1b]",
            "\x1b",
            "31",
            ";",
            "m",
            "A",
            "K",
            "9999999999",
            "\r",
            "\n",
            "\x08",
            "\t",
            "é",
            "日",
            "👩\u{200d}💻",
            "\u{301}",
            "\0",
            " ",
            "x",
            "<",
            ">",
            "</",
            "table",
            "tr",
            "td",
            " colspan=",
            "'",
            "\"",
            "=",
            "style",
            "{",
            "}",
            "#",
            "&",
            "&#x",
            "p",
            "pre",
            "!--",
            "\\frac",
            "\\",
            "^",
            "_",
            "$",
            "$$",
            "[",
            "](",
            ")",
            "*",
            "**",
            "`",
            "```",
            "|",
            "|--|",
            "- ",
            "1. ",
            ":",
            "-",
            "---> 5",
            "Cell In[",
            "], line ",
            "File ",
            "Traceback (most recent call last)",
            "Error: ",
            "Warning: ",
            "/a.py:3: ",
            "  + Exception Group Traceback",
            "  | ",
            "...",
        ];
        let o = Opts {
            max_lines: 10,
            width: 20,
            ..opts("fuzz")
        };
        let mut seed = 1u64;
        let mut random = |n: usize| {
            seed = seed
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            (seed >> 33) as usize % n
        };
        for _ in 0..3000 {
            let text: String = (0..random(60))
                .map(|_| PIECES[random(PIECES.len())])
                .collect();
            let outs = [
                print("stdout", &text),
                print("stderr", &text),
                json!({"output_type": "error", "ename": "E", "evalue": text, "traceback": [text, text]}),
                display_data(json!({"text/plain": "<x>", "text/markdown": text})),
                display_data(json!({"text/plain": "<x>", "text/latex": text})),
                display_data(json!({"text/plain": "<x>", "text/html": text})),
                display_data(json!({"image/svg+xml": text, "image/png": text})),
            ];
            for line in render(&outs, &o).lines {
                assert!(
                    line.iter().all(|c| !c.0.contains(char::is_control)),
                    "{text:?}"
                );
            }
            everything(&outs, &o);
        }
        std::fs::remove_dir_all(&o.image_dir).unwrap();
    }

    #[test]
    fn options_change_one_by_one() {
        let mut o = Opts::default();
        let page = json!({"bg": "#1a1b26", "fg": "#c0caf5"});
        o.configure(&json!({"width": 80, "blocks": {}, "page": page}));
        assert_eq!(o.page.unwrap().bg, [26, 27, 38]);
        o.configure(&json!({"max_lines": 7}));
        assert!(o.blocks.is_some() && o.page.is_some() && o.width == 80 && o.max_lines == 7);
        o.configure(&json!({"blocks": false, "page": false}));
        assert!(o.blocks.is_none() && o.page.is_none());
    }

    #[test]
    fn json_stays_compact_where_it_fits() {
        let v = json!({"betas": [0.9, 0.95], "ids": (0..40).collect::<Vec<_>>()});
        let text = pretty_json(&v, 0, 100);
        assert!(
            text.starts_with("{\n  \"betas\": [0.9, 0.95],\n  \"ids\": [\n    0,\n"),
            "{text}"
        );
    }
}

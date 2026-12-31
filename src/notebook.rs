//! The .ipynb model: loading and saving without changing anything that wasn't edited,
//! and conversion to and from the editable buffer text, which uses the "percent" cell
//! format:
//!
//! ```text
//! # %% [markdown]
//! # # A heading
//! # Some prose.
//!
//! # %% an optional title
//! import numpy as np
//! ```
//!
//! A marker is a comment that starts with `%%`, alone or followed by a blank or `[`.
//! Text *inside* a cell that happens to look like one gets a backslash in the buffer
//! (`# \%%`), which is taken off again on the way back.

mod disk;
mod json;
mod legacy;

use anyhow::{Context, Result, bail};
use serde::Serialize;
use serde_json::{Map, Value, json};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

pub use disk::write_private;

/// Removed cells are kept for undo and paste, up to this much.
const REMOVED_BYTES: usize = 64 << 20;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum CellKind {
    Code,
    Markdown,
    Raw,
}

impl CellKind {
    fn as_str(self) -> &'static str {
        match self {
            CellKind::Code => "code",
            CellKind::Markdown => "markdown",
            CellKind::Raw => "raw",
        }
    }
    fn parse(s: &str) -> Self {
        match s {
            "markdown" => CellKind::Markdown,
            "raw" => CellKind::Raw,
            _ => CellKind::Code,
        }
    }
}

#[derive(Debug, Clone)]
pub struct Cell {
    pub id: String,
    pub kind: CellKind,
    pub source: String,
    pub execution_count: Option<i64>,
    pub outputs: Vec<Value>,
    /// The cell as it stands in the file, with `outputs` left empty. Saving starts from
    /// this and replaces only what changed, so unknown keys, key order and unusual forms
    /// (a source that is one string, say) stay as they were.
    pub extra: Map<String, Value>,
    /// The outputs as they stand in the file, when we would write them differently.
    odd_outputs: Option<Vec<Value>>,
}

impl Cell {
    pub fn new(kind: CellKind, source: String) -> Self {
        let mut extra = Map::new();
        extra.insert("cell_type".into(), json!(kind.as_str()));
        if kind == CellKind::Code {
            extra.insert("execution_count".into(), Value::Null);
        }
        extra.insert("metadata".into(), json!({}));
        if kind == CellKind::Code {
            extra.insert("outputs".into(), json!([]));
        }
        extra.insert("source".into(), split_source(&source));
        Cell {
            id: new_id(),
            kind,
            source,
            execution_count: None,
            outputs: vec![],
            extra,
            odd_outputs: None,
        }
    }

    /// What Jupyter had folded: "section" (all below a heading), "source" or "output".
    pub fn folded(&self) -> Option<&'static str> {
        let meta = self.extra.get("metadata")?;
        let jupyter = &meta["jupyter"];
        match self.kind {
            CellKind::Markdown => {
                (meta["jp-MarkdownHeadingCollapsed"] == true).then_some("section")
            }
            _ if jupyter["source_hidden"] == true => Some("source"),
            _ => {
                (meta["collapsed"] == true || jupyter["outputs_hidden"] == true).then_some("output")
            }
        }
    }

    fn from_json(v: Value) -> Result<Self> {
        let Value::Object(mut extra) = v else {
            bail!("it is not an object");
        };
        let kind = extra.get("cell_type").and_then(Value::as_str);
        let kind = CellKind::parse(kind.unwrap_or("code"));
        let outputs = match extra.get_mut("outputs") {
            Some(Value::Array(a)) if kind == CellKind::Code => std::mem::take(a),
            Some(v) if kind == CellKind::Code && !v.is_null() => {
                bail!("its outputs are not a list")
            }
            _ => vec![],
        };
        if !outputs.iter().all(Value::is_object) {
            bail!("one of its outputs is not an object");
        }
        let odd = outputs.iter().any(|o| output_for_save(o) != *o);
        let id = extra.get("id").and_then(Value::as_str);
        Ok(Cell {
            id: id.unwrap_or_default().to_string(),
            kind,
            source: extra.get("source").map(join_source).unwrap_or_default(),
            execution_count: extra.get("execution_count").and_then(Value::as_i64),
            odd_outputs: odd.then(|| outputs.clone()),
            outputs,
            extra,
        })
    }

    fn to_json(&self, with_id: bool) -> Value {
        let mut m = self.extra.clone();
        let saved_kind = m.get("cell_type").and_then(Value::as_str).unwrap_or("code");
        let converted = CellKind::parse(saved_kind) != self.kind;
        if converted {
            m.insert("cell_type".into(), json!(self.kind.as_str()));
            let foreign: &[&str] = match self.kind {
                CellKind::Code => &["attachments"],
                _ => &["execution_count", "outputs"],
            };
            for key in foreign {
                m.shift_remove(*key);
            }
        }
        if with_id || m.contains_key("id") {
            m.insert("id".into(), json!(self.id));
        }
        if m.get("source").map(join_source).as_ref() != Some(&self.source) {
            m.insert("source".into(), split_source(&self.source));
        }
        if self.kind == CellKind::Code {
            if converted || m.get("execution_count").and_then(Value::as_i64) != self.execution_count
            {
                m.insert("execution_count".into(), json!(self.execution_count));
            }
            if converted || !self.outputs.is_empty() {
                let outputs: Vec<Value> = self.outputs.iter().map(output_for_save).collect();
                let outputs = match &self.odd_outputs {
                    Some(odd) if odd.iter().map(output_for_save).eq(outputs.iter().cloned()) => {
                        odd.clone()
                    }
                    _ => outputs,
                };
                m.insert("outputs".into(), Value::Array(outputs));
            }
        }
        Value::Object(m)
    }

    /// The text after `# %%`, kept in the metadata like jupytext does. Empty when there is
    /// none or when it wouldn't survive being written on a marker line.
    fn title(&self) -> &str {
        let title = self.extra.get("metadata").and_then(|m| m["title"].as_str());
        let fits = |t: &&str| match self.kind {
            CellKind::Code => parse_tag(t) == (CellKind::Code, *t),
            _ => t.trim() == *t,
        };
        title
            .filter(|t| !t.contains('\n'))
            .filter(fits)
            .unwrap_or("")
    }

    fn set_title(&mut self, title: &str) {
        if title == self.title() {
            return;
        }
        let metadata = self.extra.entry("metadata").or_insert_with(|| json!({}));
        if let Value::Object(m) = metadata {
            if title.is_empty() {
                m.shift_remove("title");
            } else {
                m.insert("title".into(), json!(title));
            }
        }
    }

    /// Rough size in memory.
    fn weight(&self) -> usize {
        fn of(v: &Value) -> usize {
            16 + match v {
                Value::String(s) => s.len(),
                Value::Array(a) => a.iter().map(of).sum(),
                Value::Object(m) => m.iter().map(|(k, v)| k.len() + of(v)).sum(),
                _ => 0,
            }
        }
        let odd = self.odd_outputs.iter().flatten();
        self.source.len()
            + self.extra.values().map(of).sum::<usize>()
            + self.outputs.iter().chain(odd).map(of).sum::<usize>()
    }
}

#[derive(Debug, Clone)]
pub struct Notebook {
    pub path: PathBuf,
    pub cells: Vec<Cell>,
    pub metadata: Value,
    /// Something the user should know about how the file was read.
    pub notice: Option<String>,
    /// Goes up with every change to the cells or their outputs.
    pub revision: u64,
    /// The file's top level, with `cells` and `metadata` left empty.
    root: Map<String, Value>,
    style: json::Style,
    /// The file as we last read or wrote it.
    disk: Option<disk::Stamp>,
    /// Cells that left the buffer, oldest first: undo and paste bring them back with
    /// their outputs.
    removed: Vec<Cell>,
    /// The empty cell shown for a notebook that has none.
    filler: Option<String>,
    /// Code that was run without being a cell, with its output. Never saved.
    pub selection: Option<Cell>,
}

/// Id of [`Notebook::selection`].
pub const SELECTION: &str = "selection";

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Marker {
    pub line: usize,
    pub id: String,
}

pub fn new_id() -> String {
    uuid::Uuid::new_v4().simple().to_string()[..8].to_string()
}

pub fn join_source(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Array(a) => a.iter().filter_map(|x| x.as_str()).collect(),
        _ => String::new(),
    }
}

/// nbformat stores multi-line strings as a list of lines, each keeping its line ending.
/// Jupyter cuts them with Python's `splitlines`, which knows more line endings than `\n`.
pub fn split_source(s: &str) -> Value {
    let mut lines = Vec::new();
    let mut start = 0;
    let mut chars = s.char_indices().peekable();
    while let Some((i, c)) = chars.next() {
        let ends = match c {
            '\r' => !matches!(chars.peek(), Some((_, '\n'))),
            '\n' | '\x0b' | '\x0c' | '\x1c'..='\x1e' | '\u{85}' | '\u{2028}' | '\u{2029}' => true,
            _ => false,
        };
        if ends {
            let end = i + c.len_utf8();
            lines.push(json!(s[start..end]));
            start = end;
        }
    }
    if start < s.len() {
        lines.push(json!(s[start..]));
    }
    Value::Array(lines)
}

/// An output the way Jupyter writes it: text as a list of lines, everything else as one
/// string.
fn output_for_save(out: &Value) -> Value {
    let mut o = out.clone();
    if let Some(t) = o.get("text").map(join_source) {
        o["text"] = split_source(&t);
    }
    if let Some(Value::Object(data)) = o.get_mut("data") {
        for (mime, v) in data.iter_mut() {
            let text = mime.starts_with("text/")
                || matches!(mime.as_str(), "image/svg+xml" | "application/javascript");
            if text && (v.is_string() || v.is_array()) {
                *v = split_source(&join_source(v));
            } else if !mime.contains("json") && v.is_array() {
                *v = Value::String(join_source(v));
            }
        }
    }
    o
}

impl Notebook {
    pub fn empty(path: PathBuf) -> Self {
        Notebook {
            path,
            cells: vec![Cell::new(CellKind::Code, String::new())],
            metadata: json!({
                "kernelspec": {
                    "name": "python3", "display_name": "Python 3 (ipykernel)", "language": "python",
                },
                "language_info": { "name": "python" },
            }),
            notice: None,
            revision: 0,
            root: [("nbformat", 4), ("nbformat_minor", 5)]
                .map(|(k, v)| (k.to_string(), json!(v)))
                .into_iter()
                .collect(),
            style: json::Style::default(),
            disk: None,
            removed: vec![],
            filler: None,
            selection: None,
        }
    }

    pub fn from_json(path: PathBuf, text: &str) -> Result<Self> {
        let (v, style) = json::parse(text).map_err(|e| {
            if text.lines().any(|l| l.starts_with("<<<<<<< ")) {
                anyhow::anyhow!("it has unresolved merge conflicts")
            } else {
                anyhow::anyhow!("not valid JSON: {e}")
            }
        })?;
        let Value::Object(mut root) = v else {
            bail!("not a notebook: the file is JSON, but not an object");
        };
        let mut notice = None;
        match root.get("nbformat").map(Value::as_i64) {
            None | Some(Some(4)) => {}
            Some(Some(old @ (2 | 3))) => {
                legacy::upgrade(&mut root);
                notice = Some(format!(
                    "this notebook is in the old format {old}; saving writes it in format 4, like Jupyter does"
                ));
            }
            Some(other) => bail!(
                "notebook format {} is not supported",
                other.map_or("?".into(), |n| n.to_string())
            ),
        }
        let Some(Value::Array(raw_cells)) = root.get_mut("cells").map(Value::take) else {
            bail!("not a notebook: it has no list of cells");
        };
        let metadata = root
            .get_mut("metadata")
            .map(Value::take)
            .unwrap_or_default();
        if !metadata.is_object() && !metadata.is_null() {
            bail!("not a notebook: its metadata is not an object");
        }
        let mut cells = Vec::with_capacity(raw_cells.len());
        let mut seen = HashSet::new();
        for (i, c) in raw_cells.into_iter().enumerate() {
            let mut cell = Cell::from_json(c).with_context(|| format!("cell {}", i + 1))?;
            if cell.id.is_empty() || seen.contains(&cell.id) {
                cell.id = new_id();
            }
            seen.insert(cell.id.clone());
            cells.push(cell);
        }
        let mut filler = None;
        if cells.is_empty() {
            let cell = Cell::new(CellKind::Code, String::new());
            filler = Some(cell.id.clone());
            cells.push(cell);
        }
        Ok(Notebook {
            path,
            cells,
            metadata,
            notice,
            revision: 0,
            root,
            style,
            disk: None,
            removed: vec![],
            filler,
            selection: None,
        })
    }

    /// A file with the text of a notebook in it: `:noautocmd write` goes past the plugin,
    /// or it is a script that was renamed.
    fn from_script(path: PathBuf, text: &str) -> Self {
        let mut nb = Self::empty(path);
        let lines: Vec<String> = text.lines().map(String::from).collect();
        nb.apply_buffer(&lines, &[], "#");
        nb.removed.clear();
        nb.notice = Some(
            "this file only had the text of a notebook; saving makes it one, without outputs"
                .into(),
        );
        nb
    }

    pub fn load(path: &Path) -> Result<Self> {
        let bytes = std::fs::read(path).with_context(|| format!("reading {}", path.display()))?;
        let text = std::str::from_utf8(&bytes).context("the file is not UTF-8 text")?;
        let first = text.lines().find(|l| !l.trim().is_empty()).unwrap_or("");
        let mut nb = match parse_marker(first, "#") {
            Some(_) => Self::from_script(path.to_path_buf(), text),
            None => Self::from_json(path.to_path_buf(), text)?,
        };
        nb.disk = disk::Stamp::of(path, &bytes);
        Ok(nb)
    }

    fn is_filler(&self, c: &Cell) -> bool {
        self.filler.as_ref() == Some(&c.id)
            && c.kind == CellKind::Code
            && c.source.is_empty()
            && c.title().is_empty()
            && c.outputs.is_empty()
    }

    /// Cell ids came with nbformat 4.5; older files only keep those they have.
    fn has_ids(&self) -> bool {
        let minor = self.root.get("nbformat_minor").and_then(Value::as_i64);
        minor.is_some_and(|m| m >= 5)
    }

    pub fn to_json(&self) -> Value {
        self.to_json_with(self.has_ids())
    }

    fn to_json_with(&self, with_ids: bool) -> Value {
        let cells = match self.cells.as_slice() {
            [only] if self.is_filler(only) => vec![],
            cells => cells.iter().map(|c| c.to_json(with_ids)).collect(),
        };
        let mut root = self.root.clone();
        root.insert("cells".into(), Value::Array(cells));
        if !self.metadata.is_null() {
            root.insert("metadata".into(), self.metadata.clone());
        }
        Value::Object(root)
    }

    pub fn to_string(&self) -> Result<String> {
        json::write(self.to_json(), &self.style)
    }

    /// The notebook for a recovery copy: with the cell ids, so an editor that is still
    /// running finds its cells again.
    pub fn to_copy(&self) -> Result<String> {
        json::write(self.to_json_with(true), &self.style)
    }

    /// Write the notebook. Unless `force`, this refuses to replace a file that is not the
    /// one we last saw: changed by another program, read-only, or somebody else's.
    /// With `rename` (`:saveas`) the notebook lives at `path` from now on.
    pub fn save(&mut self, path: &Path, force: bool, rename: bool) -> Result<()> {
        let own = path == self.path;
        if !force {
            disk::check(path, self.disk.as_ref().filter(|_| own))?;
        }
        let text = self.to_string()?;
        disk::write(path, text.as_bytes())?;
        if own || rename {
            self.path = path.to_path_buf();
            self.disk = disk::Stamp::of(path, text.as_bytes());
            self.notice = None;
        }
        Ok(())
    }

    /// Does the file hold something else than what we last read or wrote? (A `touch`, or
    /// `git checkout` there and back, doesn't count.)
    pub fn changed_on_disk(&self) -> bool {
        let meta = std::fs::metadata(&self.path);
        match (&self.disk, meta) {
            (Some(stamp), Ok(meta)) => stamp.differs(&self.path, &meta),
            _ => true,
        }
    }

    /// Write the cells as a script in the percent format.
    pub fn export(&self, path: &Path, comment: &str, force: bool) -> Result<()> {
        if !force {
            disk::check(path, None)?;
        }
        let (lines, _) = self.to_buffer(comment);
        disk::write(path, (lines.join("\n") + "\n").as_bytes())
    }

    /// Take over the cells of a recovery copy, but keep what we know about the file.
    pub fn restore(&mut self, copy: Notebook) {
        self.cells = copy.cells;
        if !self.has_ids() {
            for c in &mut self.cells {
                c.extra.shift_remove("id");
            }
        }
        self.metadata = copy.metadata;
        self.filler = copy.filler;
        self.revision += 1;
    }

    /// The file was read again. Where it has no ids, its cells keep those they had.
    pub fn take_ids(&mut self, old: &Notebook) {
        let mut old: Vec<&Cell> = old.cells.iter().collect();
        for c in &mut self.cells {
            let same = |o: &&Cell| o.kind == c.kind && o.source == c.source;
            if !c.extra.contains_key("id")
                && let Some(i) = old.iter().position(same)
            {
                c.id = old.remove(i).id.clone();
            }
        }
    }

    /// Do both notebooks hold the same cells and outputs? (Ids may differ: files older
    /// than nbformat 4.5 have none.)
    pub fn same_cells(&self, other: &Notebook) -> bool {
        let content = |c: &Cell| {
            let mut v = c.to_json(false);
            v.as_object_mut().unwrap().shift_remove("id");
            v
        };
        self.cells
            .iter()
            .map(content)
            .eq(other.cells.iter().map(content))
    }

    pub fn language(&self) -> String {
        let m = &self.metadata;
        m["language_info"]["name"]
            .as_str()
            .or_else(|| m["kernelspec"]["language"].as_str())
            .unwrap_or("python")
            .to_lowercase()
    }

    pub fn kernel_name(&self) -> Option<String> {
        self.metadata["kernelspec"]["name"]
            .as_str()
            .map(String::from)
    }

    /// The notebook's cells, then those that were removed: undo can bring them back.
    pub fn known_cells(&self) -> impl Iterator<Item = &Cell> {
        self.cells.iter().chain(self.removed.iter().rev())
    }

    /// A cell by id, also one that was just removed: it may be running.
    pub fn cell(&self, id: &str) -> Option<&Cell> {
        self.known_cells()
            .chain(&self.selection)
            .find(|c| c.id == id)
    }

    pub fn cell_mut(&mut self, id: &str) -> Option<&mut Cell> {
        if id == SELECTION {
            return self.selection.as_mut();
        }
        self.revision += 1;
        self.cells
            .iter_mut()
            .chain(self.removed.iter_mut().rev())
            .find(|c| c.id == id)
    }

    /// Render to buffer lines + marker positions.
    pub fn to_buffer(&self, comment: &str) -> (Vec<String>, Vec<Marker>) {
        let mut lines = Vec::new();
        let mut markers = Vec::new();
        for (i, c) in self.cells.iter().enumerate() {
            if i > 0 {
                lines.push(String::new());
            }
            markers.push(Marker {
                line: lines.len(),
                id: c.id.clone(),
            });
            let mut marker = match c.kind {
                CellKind::Code => format!("{comment} %%"),
                kind => format!("{comment} %% [{}]", kind.as_str()),
            };
            if !c.title().is_empty() {
                marker = format!("{marker} {}", c.title());
            }
            lines.push(marker);
            lines.extend(to_lines(c.kind, &c.source, comment));
        }
        (lines, markers)
    }

    /// Replace cell sources/order from the buffer. `known` maps marker lines to the
    /// cell ids the editor tracked (via extmarks); outputs follow their ids.
    ///
    /// A marker without a known id that is followed by exactly the text of a cell that is
    /// gone is that cell, moved by cut and paste. Everything else is a new cell.
    pub fn apply_buffer(
        &mut self,
        lines: &[String],
        known: &[Marker],
        comment: &str,
    ) -> Vec<Marker> {
        let known: HashMap<usize, &str> = known.iter().map(|m| (m.line, m.id.as_str())).collect();
        let before: Vec<String> = self.cells.iter().map(|c| c.id.clone()).collect();
        let mut pool = std::mem::take(&mut self.removed);
        pool.append(&mut self.cells);

        let parsed = parse_buffer(lines, comment);
        let mut used = HashSet::new();
        let mut found: Vec<Option<Cell>> = Vec::with_capacity(parsed.len());
        let mut by_id: HashMap<String, usize> = pool
            .iter()
            .enumerate()
            .map(|(i, c)| (c.id.clone(), i))
            .collect();
        let mut pool: Vec<Option<Cell>> = pool.into_iter().map(Some).collect();
        for p in &parsed {
            let id = p.line.and_then(|l| known.get(&l).copied());
            let cell = id
                .and_then(|id| by_id.remove(id))
                .and_then(|i| pool[i].take());
            used.extend(cell.as_ref().map(|c| c.id.clone()));
            found.push(cell);
        }

        let mut changed = false;
        let mut markers = Vec::new();
        for (p, cell) in parsed.into_iter().zip(found) {
            let mut cell = cell
                .or_else(|| {
                    let same = |c: &Cell| c.kind == p.kind && canonical(c, comment) == p.source;
                    pool.iter_mut()
                        .rev()
                        .filter(|_| !p.source.is_empty())
                        .find(|c| c.as_ref().is_some_and(same))?
                        .take()
                })
                .unwrap_or_else(|| Cell::new(p.kind, p.source.clone()));
            // an id the editor knows and we don't is as good as ours
            let id = p.line.and_then(|l| known.get(&l).copied());
            if let Some(id) = id.filter(|id| !id.is_empty() && !used.contains(*id)) {
                cell.id = id.to_string();
            }
            used.insert(cell.id.clone());
            if canonical(&cell, comment) != p.source {
                cell.source = p.source;
                changed = true;
            }
            if cell.kind != p.kind || cell.title() != p.title {
                // outputs and attachments stay with the cell, but are only saved with
                // the kind they belong to: changing the kind back restores them
                cell.kind = p.kind;
                cell.set_title(&p.title);
                changed = true;
            }
            if let Some(line) = p.line {
                markers.push(Marker {
                    line,
                    id: cell.id.clone(),
                });
            }
            self.cells.push(cell);
        }
        if self.cells.is_empty() {
            let filler = pool
                .iter_mut()
                .find(|c| c.as_ref().is_some_and(|c| self.is_filler(c)));
            let cell = filler
                .and_then(Option::take)
                .unwrap_or_else(|| Cell::new(CellKind::Code, String::new()));
            self.filler = Some(cell.id.clone());
            self.cells.push(cell);
        }
        self.removed = pool.into_iter().flatten().collect();
        self.trim_removed();
        self.share_attachments();
        if changed || !self.cells.iter().map(|c| &c.id).eq(&before) {
            self.revision += 1;
        }
        markers
    }

    fn trim_removed(&mut self) {
        let mut room = REMOVED_BYTES;
        let keep = self.removed.iter().rev().take_while(|c| {
            let weight = c.weight();
            let fits = weight <= room;
            room = room.saturating_sub(weight);
            fits
        });
        let drop = self.removed.len() - keep.count();
        self.removed.drain(..drop);
    }

    /// A pasted, split or merged markdown cell may show an image attached to the cell its
    /// text came from: give it a copy of the image.
    fn share_attachments(&mut self) {
        let mut wanted = Vec::new();
        for (i, c) in self.cells.iter().enumerate() {
            if c.kind == CellKind::Code {
                continue;
            }
            for name in attachment_names(&c.source) {
                if c.attachment(&name).is_none() {
                    wanted.push((i, name));
                }
            }
        }
        for (i, name) in wanted {
            let all = self.cells.iter().chain(&self.removed);
            let Some(image) = all.filter_map(|c| c.attachment(&name)).next().cloned() else {
                continue;
            };
            let slot = self.cells[i]
                .extra
                .entry("attachments")
                .or_insert_with(|| json!({}));
            if let Value::Object(m) = slot {
                m.insert(name, image);
            }
        }
    }
}

impl Cell {
    /// A picture kept in the cell, by mime type.
    pub fn attachment(&self, name: &str) -> Option<&Value> {
        self.extra.get("attachments")?.get(name)
    }
}

/// The names in a cell's `![…](attachment:name.png)` links.
fn attachment_names(source: &str) -> impl Iterator<Item = String> {
    source.split("attachment:").skip(1).map(|rest| {
        let end = rest.find([')', '"', '\'', '>', '\n']).unwrap_or(rest.len());
        rest[..end].trim().replace("%20", " ")
    })
}

pub struct ParsedCell {
    pub line: Option<usize>,
    pub kind: CellKind,
    pub title: String,
    pub source: String,
}

/// White space as Lua's `%s` sees it: both sides must agree on which lines are blank.
fn is_blank(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\r' | '\x0b' | '\x0c')
}

/// Cut a comment that starts with `%%`, or with backslashes and `%%`, in front of those:
/// `# \%% x` → (`# `, `\%% x`). `# %%time`, a commented-out magic, is not one.
/// The same rule as in lua/uraynus/cells.lua.
fn split_marker<'a>(line: &'a str, comment: &str) -> Option<(&'a str, &'a str)> {
    const BLANK: [char; 2] = [' ', '\t'];
    let body = line
        .trim_start_matches(BLANK)
        .strip_prefix(comment)?
        .trim_start_matches(BLANK);
    let after = body.trim_start_matches('\\').strip_prefix("%%")?;
    let marker = after.is_empty() || after.starts_with([' ', '\t', '[']);
    marker.then(|| line.split_at(line.len() - body.len()))
}

fn escape(line: String, comment: &str) -> String {
    match split_marker(&line, comment) {
        Some((head, body)) => format!("{head}\\{body}"),
        None => line,
    }
}

fn unescape(line: &str, comment: &str) -> String {
    match split_marker(line, comment) {
        Some((head, body)) => format!("{head}{}", body.strip_prefix('\\').unwrap_or(body)),
        None => line.to_string(),
    }
}

/// What follows `# %%` → the cell's kind and title.
fn parse_tag(rest: &str) -> (CellKind, &str) {
    let rest = rest.trim();
    let tag = rest.strip_prefix('[').and_then(|r| r.split_once(']'));
    if let Some((tag, title)) = tag {
        let kind = match tag.to_lowercase().as_str() {
            "markdown" | "md" => Some(CellKind::Markdown),
            "raw" => Some(CellKind::Raw),
            "code" => Some(CellKind::Code),
            _ => None,
        };
        if let Some(kind) = kind {
            return (kind, title.trim());
        }
    }
    (CellKind::Code, rest)
}

/// Is this line a cell marker? Returns the cell's kind and title.
fn parse_marker<'a>(line: &'a str, comment: &str) -> Option<(CellKind, &'a str)> {
    let (_, body) = split_marker(line, comment)?;
    body.strip_prefix("%%").map(parse_tag)
}

/// A cell's source as buffer lines.
fn to_lines(kind: CellKind, source: &str, comment: &str) -> Vec<String> {
    if source.is_empty() {
        return vec![];
    }
    let text = source.strip_suffix('\n').unwrap_or(source);
    text.split('\n')
        .map(|l| {
            let l = l.strip_suffix('\r').unwrap_or(l);
            let line = match kind {
                CellKind::Code => l.to_string(),
                _ if l.is_empty() => comment.to_string(),
                _ => format!("{comment} {l}"),
            };
            escape(line, comment)
        })
        .collect()
}

/// Buffer lines as a cell's source. Blank lines at the end only separate cells.
fn to_source(kind: CellKind, lines: &[String], comment: &str) -> String {
    let mut text: Vec<String> = lines
        .iter()
        .map(|l| {
            let l = unescape(l, comment);
            match (kind, l.strip_prefix(comment)) {
                (CellKind::Code, _) | (_, None) => l,
                (_, Some(prose)) => prose.strip_prefix(' ').unwrap_or(prose).to_string(),
            }
        })
        .collect();
    while text.pop_if(|l| l.chars().all(is_blank)).is_some() {}
    text.join("\n")
}

/// A cell's source as it comes back from an unedited buffer. Where that isn't exactly
/// what the file has (blank lines at the end, `\r\n`), the file's version is kept.
fn canonical(c: &Cell, comment: &str) -> String {
    to_source(c.kind, &to_lines(c.kind, &c.source, comment), comment)
}

pub fn parse_buffer(lines: &[String], comment: &str) -> Vec<ParsedCell> {
    let mut starts: Vec<(usize, CellKind, &str)> = lines
        .iter()
        .enumerate()
        .filter_map(|(i, l)| parse_marker(l, comment).map(|(kind, title)| (i, kind, title)))
        .collect();
    starts.push((lines.len(), CellKind::Code, ""));

    let mut out = Vec::new();
    let above = to_source(CellKind::Code, &lines[..starts[0].0], comment);
    if !above.is_empty() {
        out.push(ParsedCell {
            line: None,
            kind: CellKind::Code,
            title: String::new(),
            source: above,
        });
    }
    for w in starts.windows(2) {
        let (line, kind, title) = w[0];
        out.push(ParsedCell {
            line: Some(line),
            kind,
            title: title.to_string(),
            source: to_source(kind, &lines[line + 1..w[1].0], comment),
        });
    }
    out
}

/// Line-comment leader for a kernel language.
pub fn comment_for(language: &str) -> &'static str {
    match language {
        "rust" | "c" | "c++" | "cpp" | "java" | "javascript" | "typescript" | "go" | "scala"
        | "kotlin" | "csharp" | "c#" | "swift" | "dart" | "groovy" | "zig" => "//",
        "matlab" | "octave" | "erlang" | "prolog" => "%",
        "haskell" | "lua" | "sql" | "ada" => "--",
        "lisp" | "scheme" | "clojure" | "racket" => ";;",
        "fsharp" | "f#" | "ocaml" => "//",
        _ => "#",
    }
}

/// Neovim filetype for a kernel language.
pub fn filetype_for(language: &str) -> String {
    match language {
        "c++" => "cpp".into(),
        "c#" | "csharp" => "cs".into(),
        "f#" | "fsharp" => "fsharp".into(),
        "bash" | "sh" => "sh".into(),
        "wolfram language" | "mathematica" => "mma".into(),
        other => {
            // Neovim takes no other characters
            let allowed = |c: &char| c.is_ascii_alphanumeric() || "._-".contains(*c);
            other.chars().filter(allowed).collect()
        }
    }
}

#[cfg(test)]
mod tests;

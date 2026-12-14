//! The .ipynb model: lossless load / save (nbformat 4) and conversion to and from
//! the editable buffer text, which uses the "percent" cell format:
//!
//! ```text
//! # %% [markdown]
//! # # A heading
//! # Some prose.
//!
//! # %%
//! import numpy as np
//! ```

use anyhow::{Context, Result};
use serde::Serialize;
use serde_json::{Map, Value, json};
use std::path::{Path, PathBuf};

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
            "markdown" | "md" => CellKind::Markdown,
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
    /// Everything else (metadata, attachments, unknown keys) is preserved verbatim.
    pub extra: Map<String, Value>,
}

impl Cell {
    pub fn new(kind: CellKind, source: String) -> Self {
        Cell {
            id: new_id(),
            kind,
            source,
            execution_count: None,
            outputs: vec![],
            extra: Map::new(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct Notebook {
    pub path: PathBuf,
    pub cells: Vec<Cell>,
    pub metadata: Value,
    pub nbformat: i64,
    pub nbformat_minor: i64,
    pub extra: Map<String, Value>,
}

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

/// nbformat stores multi-line strings as a list of lines, each keeping its "\n".
pub fn split_source(s: &str) -> Value {
    if s.is_empty() {
        return json!([]);
    }
    Value::Array(
        s.split_inclusive('\n')
            .map(|l| Value::String(l.to_string()))
            .collect(),
    )
}

/// Normalise multiline string fields inside an output (text, data mime bundles).
fn normalize_output_for_save(out: &Value) -> Value {
    let mut o = out.clone();
    if let Some(t) = o.get("text").map(join_source) {
        o["text"] = split_source(&t);
    }
    if let Some(Value::Object(data)) = o.get_mut("data") {
        for (k, v) in data.iter_mut() {
            let textual = k.starts_with("text/") || k == "image/svg+xml" || k.ends_with("+xml");
            if textual && (v.is_string() || v.is_array()) {
                *v = split_source(&join_source(v));
            } else if !k.contains("json") && v.is_array() {
                // base64 images may be split into lines too
                *v = Value::String(join_source(v));
            }
        }
    }
    o
}

impl Notebook {
    pub fn empty(path: PathBuf, kernel_name: &str, display: &str, language: &str) -> Self {
        Notebook {
            path,
            cells: vec![Cell::new(CellKind::Code, String::new())],
            metadata: json!({
                "kernelspec": { "name": kernel_name, "display_name": display, "language": language },
                "language_info": { "name": language },
            }),
            nbformat: 4,
            nbformat_minor: 5,
            extra: Map::new(),
        }
    }

    pub fn from_json(path: PathBuf, text: &str) -> Result<Self> {
        let v: Value = serde_json::from_str(text)
            .with_context(|| format!("{} is not valid JSON", path.display()))?;
        let Value::Object(mut root) = v else {
            anyhow::bail!("notebook root is not an object")
        };
        let nbformat = root
            .remove("nbformat")
            .and_then(|v| v.as_i64())
            .unwrap_or(4);
        if nbformat < 4 {
            anyhow::bail!(
                "nbformat {nbformat} notebooks are not supported (convert with `jupyter nbconvert --to notebook`)"
            );
        }
        let nbformat_minor = root
            .remove("nbformat_minor")
            .and_then(|v| v.as_i64())
            .unwrap_or(5);
        let metadata = root.remove("metadata").unwrap_or_else(|| json!({}));
        let raw_cells = root
            .remove("cells")
            .and_then(|c| {
                if let Value::Array(a) = c {
                    Some(a)
                } else {
                    None
                }
            })
            .unwrap_or_default();
        let mut cells = Vec::with_capacity(raw_cells.len());
        let mut seen = std::collections::HashSet::new();
        for c in raw_cells {
            let Value::Object(mut m) = c else { continue };
            let kind = CellKind::parse(
                m.remove("cell_type")
                    .and_then(|v| v.as_str().map(String::from))
                    .as_deref()
                    .unwrap_or("code"),
            );
            let source = m
                .remove("source")
                .map(|s| join_source(&s))
                .unwrap_or_default();
            let mut id = m
                .remove("id")
                .and_then(|v| v.as_str().map(String::from))
                .unwrap_or_default();
            if id.is_empty() || !seen.insert(id.clone()) {
                id = new_id();
                seen.insert(id.clone());
            }
            let execution_count = m.remove("execution_count").and_then(|v| v.as_i64());
            let outputs = m
                .remove("outputs")
                .and_then(|o| {
                    if let Value::Array(a) = o {
                        Some(a)
                    } else {
                        None
                    }
                })
                .unwrap_or_default();
            if !m.contains_key("metadata") {
                m.insert("metadata".into(), json!({}));
            }
            cells.push(Cell {
                id,
                kind,
                source,
                execution_count,
                outputs,
                extra: m,
            });
        }
        if cells.is_empty() {
            cells.push(Cell::new(CellKind::Code, String::new()));
        }
        Ok(Notebook {
            path,
            cells,
            metadata,
            nbformat,
            nbformat_minor: nbformat_minor.max(5),
            extra: root,
        })
    }

    pub fn load(path: &Path) -> Result<Self> {
        let text =
            std::fs::read_to_string(path).with_context(|| format!("reading {}", path.display()))?;
        Self::from_json(path.to_path_buf(), &text)
    }

    pub fn to_json(&self) -> Value {
        let cells: Vec<Value> = self
            .cells
            .iter()
            .map(|c| {
                let mut m = c.extra.clone();
                m.insert("id".into(), json!(c.id));
                m.insert("cell_type".into(), json!(c.kind.as_str()));
                m.insert("source".into(), split_source(&c.source));
                if !m.contains_key("metadata") {
                    m.insert("metadata".into(), json!({}));
                }
                if c.kind == CellKind::Code {
                    m.insert(
                        "execution_count".into(),
                        c.execution_count.map(Value::from).unwrap_or(Value::Null),
                    );
                    m.insert(
                        "outputs".into(),
                        Value::Array(c.outputs.iter().map(normalize_output_for_save).collect()),
                    );
                } else {
                    m.remove("outputs");
                    m.remove("execution_count");
                }
                Value::Object(m)
            })
            .collect();
        let mut root = self.extra.clone();
        root.insert("cells".into(), Value::Array(cells));
        root.insert("metadata".into(), self.metadata.clone());
        root.insert("nbformat".into(), json!(self.nbformat));
        root.insert("nbformat_minor".into(), json!(self.nbformat_minor));
        Value::Object(root)
    }

    /// Serialize exactly like Jupyter does: sorted keys, one-space indent, trailing newline.
    pub fn to_string(&self) -> Result<String> {
        let mut buf = Vec::new();
        let fmt = serde_json::ser::PrettyFormatter::with_indent(b" ");
        let mut ser = serde_json::Serializer::with_formatter(&mut buf, fmt);
        self.to_json().serialize(&mut ser)?;
        buf.push(b'\n');
        Ok(String::from_utf8(buf)?)
    }

    /// Atomic write (temp file + rename) so a crash never leaves a half-written notebook.
    pub fn save(&self, path: &Path) -> Result<()> {
        let text = self.to_string()?;
        if let Some(dir) = path.parent()
            && !dir.as_os_str().is_empty()
        {
            std::fs::create_dir_all(dir)?;
        }
        let tmp = path.with_extension(format!("ipynb.uraynus-{}.tmp", std::process::id()));
        std::fs::write(&tmp, text)?;
        std::fs::rename(&tmp, path).or_else(|_| {
            // rename across devices / locked files on Windows
            std::fs::copy(&tmp, path)
                .map(|_| ())
                .and_then(|_| std::fs::remove_file(&tmp))
        })?;
        Ok(())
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

    pub fn cell(&self, id: &str) -> Option<&Cell> {
        self.cells.iter().find(|c| c.id == id)
    }
    pub fn cell_mut(&mut self, id: &str) -> Option<&mut Cell> {
        self.cells.iter_mut().find(|c| c.id == id)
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
            lines.push(match c.kind {
                CellKind::Code => format!("{comment} %%"),
                CellKind::Markdown => format!("{comment} %% [markdown]"),
                CellKind::Raw => format!("{comment} %% [raw]"),
            });
            let src = c.source.strip_suffix('\n').unwrap_or(&c.source);
            if src.is_empty() && c.source.is_empty() {
                continue;
            }
            for l in src.split('\n') {
                let l = l.strip_suffix('\r').unwrap_or(l);
                match c.kind {
                    CellKind::Code => lines.push(l.to_string()),
                    _ => lines.push(if l.is_empty() {
                        comment.to_string()
                    } else {
                        format!("{comment} {l}")
                    }),
                }
            }
        }
        (lines, markers)
    }

    /// Replace cell sources/order from the buffer. `known` maps marker lines to the
    /// cell ids the editor tracked (via extmarks); outputs follow their ids.
    pub fn apply_buffer(
        &mut self,
        lines: &[String],
        known: &[Marker],
        comment: &str,
    ) -> Vec<Marker> {
        let parsed = parse_buffer(lines, comment);
        let mut old: std::collections::HashMap<String, Cell> =
            self.cells.drain(..).map(|c| (c.id.clone(), c)).collect();
        let mut used = std::collections::HashSet::new();
        let mut markers = Vec::new();
        for p in parsed {
            let wanted = p
                .line
                .and_then(|l| known.iter().find(|m| m.line == l))
                .map(|m| m.id.clone());
            let mut cell = match wanted
                .filter(|id| !used.contains(id))
                .and_then(|id| old.remove(&id))
            {
                Some(mut c) => {
                    if c.kind != p.kind {
                        // switching type: outputs no longer apply
                        c.outputs.clear();
                        c.execution_count = None;
                        c.extra.remove("attachments");
                    }
                    c.kind = p.kind;
                    c.source = p.source;
                    c
                }
                None => Cell::new(p.kind, p.source),
            };
            if used.contains(&cell.id) {
                cell.id = new_id();
            }
            used.insert(cell.id.clone());
            if let Some(l) = p.line {
                markers.push(Marker {
                    line: l,
                    id: cell.id.clone(),
                });
            }
            self.cells.push(cell);
        }
        if self.cells.is_empty() {
            self.cells.push(Cell::new(CellKind::Code, String::new()));
        }
        markers
    }
}

pub struct ParsedCell {
    pub line: Option<usize>,
    pub kind: CellKind,
    pub source: String,
}

/// Is this line a cell marker? Returns the cell kind.
pub fn marker_kind(line: &str, comment: &str) -> Option<CellKind> {
    let t = line.trim_start();
    let rest = t.strip_prefix(comment)?.trim_start().strip_prefix("%%")?;
    let rest = rest.trim();
    if rest.is_empty() {
        return Some(CellKind::Code);
    }
    if let Some(inner) = rest.strip_prefix('[') {
        let tag = inner.split(']').next().unwrap_or("").trim().to_lowercase();
        return Some(CellKind::parse(&tag));
    }
    // "# %% some title" is still a code cell
    Some(CellKind::Code)
}

pub fn parse_buffer(lines: &[String], comment: &str) -> Vec<ParsedCell> {
    let mut out: Vec<ParsedCell> = Vec::new();
    let mut cur: Option<(Option<usize>, CellKind, Vec<&str>)> = None;
    let finish = |c: (Option<usize>, CellKind, Vec<&str>), out: &mut Vec<ParsedCell>| {
        let (line, kind, mut body) = c;
        while body.last().is_some_and(|l| l.trim().is_empty()) {
            body.pop();
        }
        if line.is_none() && body.iter().all(|l| l.trim().is_empty()) {
            return;
        }
        let text: Vec<String> = body
            .iter()
            .map(|l| match kind {
                CellKind::Code => l.to_string(),
                _ => uncomment(l, comment),
            })
            .collect();
        out.push(ParsedCell {
            line,
            kind,
            source: text.join("\n"),
        });
    };
    for (i, l) in lines.iter().enumerate() {
        if let Some(kind) = marker_kind(l, comment) {
            if let Some(c) = cur.take() {
                finish(c, &mut out);
            }
            cur = Some((Some(i), kind, Vec::new()));
        } else {
            match &mut cur {
                Some((_, _, body)) => body.push(l),
                None => cur = Some((None, CellKind::Code, vec![l])),
            }
        }
    }
    if let Some(c) = cur.take() {
        finish(c, &mut out);
    }
    out
}

fn uncomment(l: &str, comment: &str) -> String {
    if let Some(r) = l.strip_prefix(comment) {
        r.strip_prefix(' ').unwrap_or(r).to_string()
    } else {
        l.to_string()
    }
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
        other => other.into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const NB: &str = r##"{
 "cells": [
  {"cell_type": "markdown", "id": "m1", "metadata": {}, "source": ["# Title\n", "\n", "Some text"]},
  {"cell_type": "code", "execution_count": 3, "id": "c1", "metadata": {"tags": ["x"]}, "outputs": [
    {"name": "stdout", "output_type": "stream", "text": ["hi\n"]}
  ], "source": ["import os\n", "print('hi')"]}
 ],
 "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}, "custom": 1},
 "nbformat": 4,
 "nbformat_minor": 5
}"##;

    #[test]
    fn buffer_roundtrip_is_lossless() {
        let nb = Notebook::from_json("a.ipynb".into(), NB).unwrap();
        let (lines, markers) = nb.to_buffer("#");
        assert_eq!(
            lines,
            vec![
                "# %% [markdown]",
                "# # Title",
                "#",
                "# Some text",
                "",
                "# %%",
                "import os",
                "print('hi')"
            ]
        );
        assert_eq!(
            markers,
            vec![
                Marker {
                    line: 0,
                    id: "m1".into()
                },
                Marker {
                    line: 5,
                    id: "c1".into()
                }
            ]
        );
        let mut nb2 = nb.clone();
        let m = nb2.apply_buffer(&lines, &markers, "#");
        assert_eq!(m, markers);
        assert_eq!(nb2.to_json(), nb.to_json());
        assert_eq!(nb2.cells[1].outputs.len(), 1);
        assert_eq!(nb2.cells[1].extra["metadata"]["tags"][0], "x");
    }

    #[test]
    fn json_output_matches_jupyter_style() {
        let nb = Notebook::from_json("a.ipynb".into(), NB).unwrap();
        let s = nb.to_string().unwrap();
        assert!(s.starts_with("{\n \"cells\": [\n  {\n   \"cell_type\": \"markdown\""));
        assert!(s.ends_with("}\n"));
        assert!(s.contains("\"custom\": 1"));
        let again = Notebook::from_json("a.ipynb".into(), &s).unwrap();
        assert_eq!(again.to_string().unwrap(), s);
    }

    #[test]
    fn new_cells_and_reordering_keep_ids() {
        let nb0 = Notebook::from_json("a.ipynb".into(), NB).unwrap();
        let mut nb = nb0.clone();
        let lines: Vec<String> = [
            "# %%",
            "import os",
            "print('hi')",
            "",
            "# %%",
            "x = 1",
            "# %% [markdown]",
            "# # Title",
        ]
        .iter()
        .map(|s| s.to_string())
        .collect();
        let known = vec![
            Marker {
                line: 0,
                id: "c1".into(),
            },
            Marker {
                line: 6,
                id: "m1".into(),
            },
        ];
        let m = nb.apply_buffer(&lines, &known, "#");
        assert_eq!(m.len(), 3);
        assert_eq!(m[0].id, "c1");
        assert_eq!(m[2].id, "m1");
        assert_eq!(nb.cells[1].source, "x = 1");
        assert_eq!(nb.cells[0].outputs.len(), 1);
        assert_eq!(nb.cells[2].source, "# Title");
    }

    #[test]
    fn preamble_without_marker_becomes_cell() {
        let lines: Vec<String> = vec!["x = 1".into(), "# %%".into(), "y".into()];
        let p = parse_buffer(&lines, "#");
        assert_eq!(p.len(), 2);
        assert_eq!(p[0].line, None);
        assert_eq!(p[0].source, "x = 1");
    }

    #[test]
    fn marker_variants() {
        assert_eq!(marker_kind("# %%", "#"), Some(CellKind::Code));
        assert_eq!(marker_kind("#%% [markdown]", "#"), Some(CellKind::Markdown));
        assert_eq!(marker_kind("# %% [md]", "#"), Some(CellKind::Markdown));
        assert_eq!(marker_kind("// %% [raw]", "//"), Some(CellKind::Raw));
        assert_eq!(marker_kind("# %%timeit", "#"), Some(CellKind::Code));
        assert_eq!(marker_kind("%%timeit", "#"), None);
        assert_eq!(marker_kind("x = 1 # %%", "#"), None);
    }
}

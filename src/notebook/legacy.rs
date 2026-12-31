//! nbformat 2 and 3 notebooks (IPython 0.12 to 2.x, before 2015) → nbformat 4, the way
//! `nbformat.v4.convert.upgrade` does it.

use super::{join_source, split_source};
use serde_json::{Map, Value, json};

pub fn upgrade(root: &mut Map<String, Value>) {
    let mut cells = Vec::new();
    for sheet in take_array(root, "worksheets") {
        if let Value::Object(mut sheet) = sheet {
            cells.extend(
                take_array(&mut sheet, "cells")
                    .into_iter()
                    .map(upgrade_cell),
            );
        }
    }
    if let Some(Value::Object(meta)) = root.get_mut("metadata") {
        meta.shift_remove("name");
        meta.shift_remove("signature");
    }
    root.entry("metadata").or_insert_with(|| json!({}));
    root.insert("cells".into(), Value::Array(cells));
    root.insert("nbformat".into(), json!(4));
    root.insert("nbformat_minor".into(), json!(4));
}

fn take_array(m: &mut Map<String, Value>, key: &str) -> Vec<Value> {
    match m.shift_remove(key) {
        Some(Value::Array(a)) => a,
        _ => Vec::new(),
    }
}

fn upgrade_cell(cell: Value) -> Value {
    let Value::Object(mut c) = cell else {
        return cell;
    };
    let mut metadata = match c.shift_remove("metadata") {
        Some(Value::Object(m)) => m,
        _ => Map::new(),
    };
    match c.get("cell_type").and_then(Value::as_str) {
        Some("code") => {
            if let Some(collapsed) = c.shift_remove("collapsed") {
                metadata.insert("collapsed".into(), collapsed);
            }
            c.shift_remove("language");
            let source = c.shift_remove("input").unwrap_or_else(|| json!([]));
            c.insert("source".into(), source);
            let count = c.shift_remove("prompt_number").unwrap_or(Value::Null);
            c.insert("execution_count".into(), count);
            let outputs = take_array(&mut c, "outputs");
            c.insert(
                "outputs".into(),
                outputs.into_iter().map(upgrade_output).collect(),
            );
        }
        Some("heading") => {
            let level = c
                .shift_remove("level")
                .and_then(|l| l.as_u64())
                .unwrap_or(1)
                .clamp(1, 6);
            let title = join_source(c.get("source").unwrap_or(&Value::Null)).replace('\n', " ");
            c.insert("cell_type".into(), json!("markdown"));
            c.insert(
                "source".into(),
                split_source(&format!("{} {title}", "#".repeat(level as usize))),
            );
        }
        Some("html") => {
            c.insert("cell_type".into(), json!("markdown"));
        }
        _ => {}
    }
    c.insert("metadata".into(), Value::Object(metadata));
    Value::Object(c)
}

fn upgrade_output(out: Value) -> Value {
    let Value::Object(mut o) = out else {
        return out;
    };
    match o.get("output_type").and_then(Value::as_str) {
        Some("stream") => {
            let name = o.shift_remove("stream").unwrap_or_else(|| json!("stdout"));
            o.insert("name".into(), name);
            o.shift_remove("metadata");
        }
        Some("pyerr") => {
            o.insert("output_type".into(), json!("error"));
            o.shift_remove("metadata");
        }
        Some(kind @ ("pyout" | "display_data")) => {
            let result = kind == "pyout";
            let metadata = o.shift_remove("metadata").unwrap_or_else(|| json!({}));
            let count = o.shift_remove("prompt_number").unwrap_or(Value::Null);
            o.shift_remove("output_type");
            // what is left are the representations, under short names
            let data: Map<String, Value> = o
                .into_iter()
                .map(|(k, v)| {
                    let mime = match k.as_str() {
                        "text" => "text/plain",
                        "html" => "text/html",
                        "svg" => "image/svg+xml",
                        "png" => "image/png",
                        "jpeg" => "image/jpeg",
                        "latex" => "text/latex",
                        "json" => "application/json",
                        "javascript" => "application/javascript",
                        other => other,
                    };
                    let v = match v.as_str().map(serde_json::from_str) {
                        Some(Ok(parsed)) if k == "json" => parsed,
                        _ => v,
                    };
                    (mime.to_string(), v)
                })
                .collect();
            let mut new = json!({ "data": data, "metadata": metadata });
            new["output_type"] = json!(if result {
                "execute_result"
            } else {
                "display_data"
            });
            if result {
                new["execution_count"] = count;
            }
            return new;
        }
        _ => {}
    }
    Value::Object(o)
}

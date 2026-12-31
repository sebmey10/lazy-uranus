//! ipywidgets, read-only: progress bars that move, and a line of text for everything else.
//!
//! A widget lives in the kernel as a set of models that send their state over "comms". A
//! display only names a model. We follow the state and draw it as text; the notebook
//! keeps the display as it came, like Jupyter's.

use crate::outputs;
use serde_json::{Map, Value, json};
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};

const VIEW: &str = "application/vnd.jupyter.widget-view+json";

/// What we need of a widget's state; the rest (styles, view classes) is left out.
const KEYS: &[&str] = &[
    "_model_name",
    "_options_labels",
    "_titles",
    "bar_style",
    "button_style",
    "children",
    "description",
    "display",
    "index",
    "layout",
    "max",
    "min",
    "msg_id",
    "outputs",
    "selected_index",
    "titles",
    "value",
    "visibility",
];

type State = Map<String, Value>;

#[derive(Default)]
pub struct Widgets {
    models: HashMap<String, State>,
    /// model → the models that contain it
    parents: HashMap<String, HashSet<String>>,
    /// model → the cells that display it
    cells: HashMap<String, HashSet<String>>,
    /// Output widgets that take what an execution prints: its msg_id and the model
    capturing: Vec<(String, String)>,
}

/// A piece of a drawn widget.
enum Piece {
    Line(String),
    /// something an Output widget captured
    Output(Value),
}

fn model_in(output: &Value) -> Option<&str> {
    output["data"][VIEW]["model_id"].as_str()
}

fn reference(v: &Value) -> Option<&str> {
    v.as_str()?.strip_prefix("IPY_MODEL_")
}

impl Widgets {
    /// Follow a `comm_open` / `comm_msg` / `comm_close` message. Returns the cells that
    /// look different now.
    pub fn on_comm(&mut self, msg_type: &str, content: &Value) -> HashSet<String> {
        let id = content["comm_id"].as_str().unwrap_or("").to_string();
        let state = content["data"]["state"].as_object();
        match msg_type {
            "comm_open" if content["target_name"] == "jupyter.widget" => {
                self.models.insert(id.clone(), State::new());
                self.update(&id, state);
            }
            "comm_msg" if self.models.contains_key(&id) => self.update(&id, state),
            "comm_close" => {
                // a closed widget disappears from where it is shown
                if let Some(model) = self.models.get_mut(&id) {
                    model.clear();
                }
                self.capturing.retain(|(_, model)| *model != id);
            }
            _ => return HashSet::new(),
        }
        self.shown_in(&id)
    }

    fn update(&mut self, id: &str, state: Option<&State>) {
        let Some(state) = state else { return };
        if let Some(captures) = state.get("msg_id").and_then(Value::as_str) {
            self.capturing.retain(|(_, model)| model != id);
            if !captures.is_empty() {
                self.capturing.push((captures.to_string(), id.to_string()));
            }
        }
        let children = state.get("children").and_then(Value::as_array);
        for part in children
            .into_iter()
            .flatten()
            .chain(state.get("layout"))
            .filter_map(reference)
        {
            let parents = self.parents.entry(part.to_string()).or_default();
            parents.insert(id.to_string());
        }
        let model = self.models.entry(id.to_string()).or_default();
        for (key, value) in state {
            if KEYS.contains(&key.as_str()) {
                model.insert(key.clone(), value.clone());
            }
        }
    }

    /// The cells that show a model, directly or as a part of another one.
    fn shown_in(&self, id: &str) -> HashSet<String> {
        let mut cells = HashSet::new();
        let mut seen = HashSet::new();
        let mut look_at = vec![id];
        while let Some(id) = look_at.pop() {
            if seen.insert(id) {
                cells.extend(self.cells.get(id).into_iter().flatten().cloned());
                look_at.extend(
                    self.parents
                        .get(id)
                        .into_iter()
                        .flatten()
                        .map(String::as_str),
                );
            }
        }
        cells
    }

    /// Remember that a cell shows this output, if it is a widget.
    pub fn displayed(&mut self, output: &Value, cell: &str) {
        if let Some(model) = model_in(output) {
            let cells = self.cells.entry(model.to_string()).or_default();
            cells.insert(cell.to_string());
        }
    }

    /// Give an output to the Output widget that captures this execution, if there is one.
    /// Returns the cells that look different now.
    pub fn capture(&mut self, msg_id: &str, output: &Value) -> Option<HashSet<String>> {
        let id = self.capturer(msg_id)?;
        let captured = self.models.get_mut(&id)?.entry("outputs");
        let captured = captured.or_insert_with(|| json!([]));
        if !captured.is_array() {
            *captured = json!([]);
        }
        outputs::push(captured.as_array_mut()?, output.clone());
        // a widget inside an Output widget is a part of it
        if let Some(inner) = model_in(output) {
            let parents = self.parents.entry(inner.to_string()).or_default();
            parents.insert(id.clone());
        }
        Some(self.shown_in(&id))
    }

    /// `clear_output()` inside an Output widget.
    pub fn clear_captured(&mut self, msg_id: &str) -> Option<HashSet<String>> {
        let id = self.capturer(msg_id)?;
        self.models
            .get_mut(&id)?
            .insert("outputs".into(), json!([]));
        Some(self.shown_in(&id))
    }

    fn capturer(&self, msg_id: &str) -> Option<String> {
        let mut capturing = self.capturing.iter().rev();
        Some(capturing.find(|(m, _)| m == msg_id)?.1.clone())
    }

    /// A cell's outputs with widgets as text, for drawing.
    pub fn as_text<'a>(&self, outputs: &'a [Value]) -> Cow<'a, [Value]> {
        let known = |o: &Value| model_in(o).is_some_and(|id| self.models.contains_key(id));
        if !outputs.iter().any(known) {
            return outputs.into();
        }
        let mut shown = Vec::new();
        for output in outputs {
            match model_in(output).filter(|_| known(output)) {
                Some(id) => self.push_widget(id, &mut shown),
                None => shown.push(output.clone()),
            }
        }
        shown.into()
    }

    fn push_widget(&self, id: &str, shown: &mut Vec<Value>) {
        for piece in self.draw(id, 0) {
            let (text, output) = match piece {
                Piece::Line(line) => (line, None),
                Piece::Output(output) => (String::new(), Some(output)),
            };
            match output {
                Some(o) if model_in(&o).is_some_and(|id| self.models.contains_key(id)) => {
                    self.push_widget(model_in(&o).unwrap_or(""), shown);
                }
                Some(o) => shown.push(o),
                // as a stream: rows of text without any decoration
                None => outputs::push(
                    shown,
                    json!({ "output_type": "stream", "name": "stdout", "text": text + "\n" }),
                ),
            }
        }
    }

    fn draw(&self, id: &str, depth: usize) -> Vec<Piece> {
        const DEEPEST: usize = 20; // a widget can contain itself
        let Some(model) = self.models.get(id).filter(|_| depth < DEEPEST) else {
            return Vec::new();
        };
        if self.is_hidden(model) {
            return Vec::new();
        }
        let children = || {
            let list = model.get("children").and_then(Value::as_array);
            list.into_iter().flatten().filter_map(reference)
        };
        let kind = text(model, "_model_name");
        match kind.strip_suffix("Model").unwrap_or(&kind) {
            "" => Vec::new(), // closed
            "HBox" => {
                let parts = children().map(|c| self.draw(c, depth + 1)).collect();
                let bar = |id: &str| self.models.get(id).is_some_and(is_progress);
                side_by_side(parts, children().any(bar))
            }
            "VBox" | "Box" | "GridBox" | "Stack" => {
                children().flat_map(|c| self.draw(c, depth + 1)).collect()
            }
            kind @ ("Tab" | "Accordion") => {
                let open = model.get("selected_index").and_then(Value::as_u64);
                let mut pieces = Vec::new();
                for (i, child) in children().enumerate() {
                    let title = title(model, i);
                    let is_open = open == Some(i as u64);
                    if kind == "Tab" && !is_open {
                        continue; // like a tab in the background
                    }
                    let mark = if is_open { "▾" } else { "▸" };
                    pieces.push(Piece::Line(format!("{mark} {title}")));
                    if is_open {
                        pieces.extend(self.draw(child, depth + 1));
                    }
                }
                pieces
            }
            "Output" => {
                let list = model.get("outputs").and_then(Value::as_array);
                let list = list.into_iter().flatten().cloned();
                list.map(Piece::Output).collect()
            }
            kind => {
                let text = readout(kind, model);
                text.lines().map(|l| Piece::Line(l.to_string())).collect()
            }
        }
    }

    fn is_hidden(&self, model: &State) -> bool {
        let layout = model.get("layout").and_then(reference);
        let layout = layout.and_then(|id| self.models.get(id));
        layout.is_some_and(|l| text(l, "visibility") == "hidden" || text(l, "display") == "none")
    }
}

fn text(model: &State, key: &str) -> String {
    match model.get(key) {
        Some(Value::String(s)) => s.clone(),
        None | Some(Value::Null) => String::new(),
        Some(Value::Array(a)) => {
            let parts: Vec<String> = a.iter().map(plain).collect();
            parts.join(" – ")
        }
        Some(v) => plain(v),
    }
}

fn plain(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        // 3.0000000000000004 → 3
        Value::Number(n) if n.is_f64() => {
            let rounded = format!("{:.6}", n.as_f64().unwrap_or(0.0));
            rounded.trim_end_matches('0').trim_end_matches('.').into()
        }
        v => v.to_string(),
    }
}

fn title(model: &State, i: usize) -> String {
    let named = model.get("titles").and_then(|t| t.get(i)); // ipywidgets 8
    let named = named.or_else(|| model.get("_titles")?.get(i.to_string())); // 7
    let title = named.and_then(Value::as_str).unwrap_or("");
    if title.is_empty() {
        (i + 1).to_string()
    } else {
        title.into()
    }
}

fn is_progress(model: &State) -> bool {
    text(model, "_model_name").ends_with("ProgressModel")
}

/// The parts of an HBox on one line. The text around a progress bar belongs to it.
fn side_by_side(parts: Vec<Vec<Piece>>, has_bar: bool) -> Vec<Piece> {
    let single = |p: &Vec<Piece>| matches!(p.as_slice(), [] | [Piece::Line(_)]);
    if !parts.iter().all(single) {
        return parts.into_iter().flatten().collect();
    }
    let lines = parts.into_iter().flatten().filter_map(|p| match p {
        Piece::Line(line) => Some(line),
        Piece::Output(_) => None,
    });
    let lines: Vec<String> = lines.collect();
    let line = lines.join(if has_bar { "" } else { "  " });
    vec![Piece::Line(line)]
}

/// One widget as text.
fn readout(kind: &str, model: &State) -> String {
    let value = || text(model, "value");
    let name = html_to_text(&text(model, "description"));
    let named = |value: String| {
        if name.is_empty() {
            value
        } else {
            format!("{}: {value}", name.trim_end_matches(':'))
        }
    };
    let label = |i: &Value| {
        let labels = model.get("_options_labels");
        let label = labels.and_then(|l| l.get(i.as_u64()? as usize));
        label.map(plain).unwrap_or_default()
    };
    match kind {
        "FloatProgress" | "IntProgress" => {
            let bar = bar(model);
            if name.is_empty() {
                bar
            } else {
                format!("{name} {bar}")
            }
        }
        "HTML" | "HTMLMath" | "Label" => {
            let shown = if kind == "Label" {
                value()
            } else {
                html_to_text(&value())
            };
            if name.is_empty() { shown } else { named(shown) }
        }
        "Checkbox" | "ToggleButton" | "Valid" => {
            let mark = if model.get("value") == Some(&json!(true)) {
                "[x]"
            } else {
                "[ ]"
            };
            format!("{mark} {name}")
        }
        "Button" => format!("[ {name} ]"),
        "Password" => named("•".repeat(value().chars().count())),
        kind if kind.ends_with("Slider") && model.contains_key("max") => {
            let (min, max) = (text(model, "min"), text(model, "max"));
            named(format!("{}  ({min} … {max})", value()))
        }
        _ if model.contains_key("_options_labels") => match model.get("index") {
            Some(Value::Array(picked)) => {
                let labels: Vec<String> = picked.iter().map(label).collect();
                let range = kind.ends_with("Slider");
                named(labels.join(if range { " – " } else { ", " }))
            }
            Some(i) => named(label(i)),
            None => named(String::new()),
        },
        _ if model.get("value").is_some_and(|v| !v.is_object()) => named(value()),
        kind => format!("[{kind}: interactive, can't be shown in a terminal]"),
    }
}

/// Like tqdm draws it in a terminal.
fn bar(model: &State) -> String {
    const WIDTH: f64 = 10.0;
    const PARTS: [&str; 8] = ["", "▏", "▎", "▍", "▌", "▋", "▊", "▉"];
    let number = |key| model.get(key).and_then(Value::as_f64);
    let (min, max) = (number("min").unwrap_or(0.0), number("max").unwrap_or(100.0));
    let done = (number("value").unwrap_or(0.0) - min) / (max - min);
    let done = if done.is_finite() {
        done.clamp(0.0, 1.0)
    } else {
        0.0
    };
    let eighths = (done * WIDTH * 8.0) as usize;
    let filled = "█".repeat(eighths / 8) + PARTS[eighths % 8];
    format!("|{filled:<width$}|", width = WIDTH as usize)
}

/// The text of an HTML widget: they hold short labels, not documents.
fn html_to_text(html: &str) -> String {
    let mut out = String::new();
    let mut rest = html;
    while let Some(start) = rest.find('<') {
        out.push_str(&rest[..start]);
        let tag = &rest[start..];
        let Some(end) = tag.find('>') else {
            rest = tag;
            break;
        };
        let name = tag[1..end].trim_start_matches('/').to_lowercase();
        let breaks = ["br", "p", "div", "li", "tr", "h1", "h2", "h3", "h4"];
        let name = name.split([' ', '/']).next().unwrap_or("");
        if breaks.contains(&name) && !out.is_empty() && !out.ends_with('\n') {
            out.push('\n');
        }
        rest = &tag[end + 1..];
    }
    out.push_str(rest);
    let entities = [
        ("&nbsp;", " "),
        ("\u{2007}", " "),
        ("&lt;", "<"),
        ("&gt;", ">"),
        ("&quot;", "\""),
        ("&#39;", "'"),
        ("&amp;", "&"),
    ];
    for (entity, character) in entities {
        out = out.replace(entity, character);
    }
    out.trim_end_matches('\n').to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn open(w: &mut Widgets, id: &str, model: &str, mut state: Value) {
        state["_model_name"] = json!(format!("{model}Model"));
        let content = json!({
            "comm_id": id, "target_name": "jupyter.widget", "data": { "state": state },
        });
        w.on_comm("comm_open", &content);
    }

    fn set(w: &mut Widgets, id: &str, state: Value) -> HashSet<String> {
        let data = json!({ "method": "update", "state": state });
        w.on_comm("comm_msg", &json!({ "comm_id": id, "data": data }))
    }

    fn display(id: &str) -> Value {
        json!({
            "output_type": "display_data", "metadata": {},
            "data": { "text/plain": "Widget(…)", VIEW: { "model_id": id } },
        })
    }

    fn shown(w: &Widgets, id: &str) -> String {
        let outputs = [display(id)];
        let shown = w.as_text(&outputs);
        shown
            .iter()
            .map(|o| o["text"].as_str().unwrap_or("<output>\n"))
            .collect()
    }

    #[test]
    fn a_tqdm_bar_moves_and_goes() {
        let mut w = Widgets::default();
        open(&mut w, "left", "HTML", json!({ "value": "  0%" }));
        open(
            &mut w,
            "bar",
            "FloatProgress",
            json!({ "value": 0.0, "max": 8.0 }),
        );
        open(
            &mut w,
            "right",
            "HTML",
            json!({ "value": " 0/8 [00:00&lt;?, ?it/s]" }),
        );
        open(&mut w, "layout", "Layout", json!({}));
        let children = json!(["IPY_MODEL_left", "IPY_MODEL_bar", "IPY_MODEL_right"]);
        let state = json!({ "children": children, "layout": "IPY_MODEL_layout" });
        open(&mut w, "box", "HBox", state);
        w.displayed(&display("box"), "c1");
        assert_eq!(shown(&w, "box"), "  0%|          | 0/8 [00:00<?, ?it/s]\n");
        assert_eq!(
            set(&mut w, "bar", json!({ "value": 3.5 })),
            ["c1".to_string()].into()
        );
        assert_eq!(shown(&w, "box"), "  0%|████▍     | 0/8 [00:00<?, ?it/s]\n");
        assert_eq!(
            set(&mut w, "layout", json!({ "visibility": "hidden" })).len(),
            1
        );
        assert_eq!(shown(&w, "box"), "");
        w.on_comm("comm_close", &json!({ "comm_id": "box" }));
        assert_eq!(shown(&w, "box"), "");
    }

    #[test]
    fn readouts() {
        let mut w = Widgets::default();
        let mut check = |model: &str, state: Value, text: &str| {
            open(&mut w, model, model, state);
            assert_eq!(shown(&w, model), format!("{text}\n"));
        };
        let slider =
            json!({ "description": "x", "value": 0.30000000000000004, "min": 0.0, "max": 1.0 });
        check("FloatSlider", slider, "x: 0.3  (0 … 1)");
        let range = json!({ "description": "r:", "value": [2, 5], "min": 0, "max": 10 });
        check("IntRangeSlider", range, "r: 2 – 5  (0 … 10)");
        check(
            "Checkbox",
            json!({ "description": "shuffle", "value": true }),
            "[x] shuffle",
        );
        let options =
            json!({ "description": "opt", "_options_labels": ["sgd", "adam"], "index": 1 });
        check("Dropdown", options, "opt: adam");
        check("Button", json!({ "description": "Go" }), "[ Go ]");
        check(
            "HTML",
            json!({ "value": "<b>a</b> &amp; b<br>c" }),
            "a & b\nc",
        );
        check("Password", json!({ "value": "abc" }), "•••");
        check(
            "Map",
            json!({}),
            "[Map: interactive, can't be shown in a terminal]",
        );
    }

    #[test]
    fn output_widgets_capture() {
        let mut w = Widgets::default();
        open(
            &mut w,
            "out",
            "Output",
            json!({ "msg_id": "", "outputs": [] }),
        );
        w.displayed(&display("out"), "c1");
        let print = json!({ "output_type": "stream", "name": "stdout", "text": "hi\n" });
        assert_eq!(w.capture("m1", &print), None);
        set(&mut w, "out", json!({ "msg_id": "m1" }));
        assert_eq!(w.capture("m1", &print).unwrap().len(), 1);
        assert_eq!(w.capture("m2", &print), None);
        set(&mut w, "out", json!({ "msg_id": "" }));
        assert_eq!(w.capture("m1", &print), None);
        assert_eq!(shown(&w, "out"), "hi\n");
    }

    #[test]
    fn unknown_models_are_left_alone() {
        let w = Widgets::default();
        let outputs = [display("from an earlier session")];
        assert_eq!(w.as_text(&outputs).as_ref(), &outputs);
    }
}

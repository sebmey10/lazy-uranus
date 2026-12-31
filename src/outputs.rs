//! A cell's outputs as a notebook stores them.

use crate::notebook::join_source;
use crate::render::append_stream;
use serde_json::{Value, json};

/// A cell that prints for ever must not fill the memory: past this size the middle of
/// its text goes.
const MAX_STREAM: usize = 64 << 20;
const KEEP_START: usize = 8 << 20;
const KEEP_END: usize = 16 << 20;

/// Append an output following the nbformat conventions: text that continues the last
/// stream is merged into it, and cursor codes do what they do in a terminal.
pub fn push(outputs: &mut Vec<Value>, mut output: Value) {
    if output["output_type"] != "stream" {
        outputs.push(output);
        return;
    }
    let new = match output["text"].take() {
        Value::String(s) => s,
        other => join_source(&other),
    };
    if let Some(last) = outputs.last_mut()
        && last["output_type"] == "stream"
        && last["name"] == output["name"]
    {
        let mut text = match last["text"].take() {
            Value::String(s) => s,
            other => join_source(&other), // loaded from a file
        };
        append(&mut text, &new);
        last["text"] = Value::String(text);
        return;
    }
    let mut text = String::new();
    append(&mut text, &new);
    output["text"] = Value::String(text);
    outputs.push(output);
}

fn append(text: &mut String, new: &str) {
    append_stream(text, new);
    if text.len() > MAX_STREAM {
        let note = "lazy-uraynus dropped the middle of this very long output";
        drop_middle(text, KEEP_START, KEEP_END, note);
        text.shrink_to_fit(); // one message can be hundreds of MB
    }
}

/// Keep about `start` bytes at the start and `end` at the end, with a note in between.
pub fn drop_middle(text: &mut String, start: usize, end: usize, note: &str) {
    let from = boundary(text, start);
    let to = boundary(text, text.len() - end);
    text.replace_range(from..to, &format!("\n[… {note} …]\n"));
}

fn boundary(text: &str, mut at: usize) -> usize {
    while !text.is_char_boundary(at) {
        at -= 1;
    }
    at
}

/// The output for a `stream`, `display_data`, `execute_result` or `error` message.
pub fn from_message(msg_type: &str, content: &Value) -> Value {
    if !content.is_object() {
        // JSON nested deeper than serde_json reads: the notebook must stay a valid one
        return json!({
            "output_type": "stream", "name": "stderr",
            "text": "[an output that lazy-uraynus can't read]\n",
        });
    }
    let mut output = content.clone();
    if let Some(fields) = output.as_object_mut() {
        fields.remove("transient");
        if msg_type == "error" {
            fields.retain(|k, _| matches!(k.as_str(), "ename" | "evalue" | "traceback"));
        }
        if matches!(msg_type, "display_data" | "execute_result") {
            fields.entry("metadata").or_insert_with(|| json!({}));
        }
    }
    output["output_type"] = json!(msg_type);
    output
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stream(text: &str) -> Value {
        json!({"output_type": "stream", "name": "stdout", "text": text})
    }

    #[test]
    fn streams_merge_and_carriage_returns_overwrite() {
        let mut outputs = Vec::new();
        for text in ["start\n 10%", "\r 20%", "\r", " 30%", "\ndone\n"] {
            push(&mut outputs, stream(text));
        }
        assert_eq!(outputs, [stream("start\n 30%\ndone\n")]);
        push(
            &mut outputs,
            json!({"output_type": "stream", "name": "stderr", "text": "!"}),
        );
        assert_eq!(outputs.len(), 2);
    }

    #[test]
    fn a_stream_loaded_from_a_file_goes_on() {
        let mut outputs =
            vec![json!({"output_type": "stream", "name": "stdout", "text": ["a\n", "b"]})];
        push(&mut outputs, stream("c"));
        assert_eq!(outputs, [stream("a\nbc")]);
    }

    #[test]
    fn an_unreadable_message_is_still_a_valid_output() {
        let output = from_message("display_data", &Value::Null);
        assert_eq!(output["output_type"], "stream");
    }

    #[test]
    fn endless_output_loses_its_middle() {
        let mut text = "first\n".to_string();
        let chunk = "é".repeat(1 << 20);
        for _ in 0..40 {
            append(&mut text, &chunk);
        }
        append(&mut text, "last");
        assert!(text.len() < MAX_STREAM);
        assert!(text.starts_with("first\n") && text.ends_with("last"));
        assert!(text.contains("dropped the middle"));
    }
}

//! Short tracebacks: the message first, then the lines the user wrote. Also makes
//! warnings and exception groups on stderr readable.

use super::text::{Row, ansi_lines, dim, ellipsize, line_text, plain, thousands};
use super::{DIM, ErrorAt, Line, OUTPUT};
use serde_json::Value;

const ERROR: &str = "UraynusError";
const ERROR_TITLE: &str = "UraynusErrorTitle";
const WARNING: &str = "UraynusWarning";

/// The lines of an "error" output, and where in the notebook the cell failed.
pub fn error_lines(out: &Value, width: usize) -> (Vec<Line>, Option<ErrorAt>) {
    let (mut lines, at) = lines_and_place(out);
    // the code is a reminder of where it was: one row will do
    for line in lines.iter_mut().filter(|l| l.len() == 2 && l[0].1 == DIM) {
        *line = ellipsize(line, width);
    }
    (lines, at)
}

fn lines_and_place(out: &Value) -> (Vec<Line>, Option<ErrorAt>) {
    let ename = out["ename"].as_str().unwrap_or("Error");
    let evalue = out["evalue"].as_str().unwrap_or("");
    let tb: Vec<&str> = out["traceback"]
        .as_array()
        .map(|a| a.iter().filter_map(Value::as_str).collect())
        .unwrap_or_default();
    let items: Vec<String> = tb.iter().map(|t| plain(t)).collect();
    if ename == "KeyboardInterrupt" {
        return (stopped(&items), None);
    }
    if ename == "SystemExit" {
        return (title(&format!("SystemExit: {evalue}")), None);
    }
    if let Some(short) = syntax_error(&items).or_else(|| short_traceback(ename, evalue, &items)) {
        return short;
    }
    let text = if tb.is_empty() {
        format!("{ename}: {evalue}")
    } else {
        tb.join("\n")
    };
    (ansi_lines(&text, ERROR), None)
}

/// One frame of an IPython traceback.
enum Frame {
    /// A line of the notebook: execution count, line number, code.
    Cell(i64, usize, String),
    /// A line of one of the user's own files: "helpers.py:12", code.
    File(String, String),
    Library,
}

/// "----> 5 mean_of('west')" → (5, "mean_of('west')")
fn arrow_line(frame: &str) -> Option<(usize, String)> {
    frame.lines().find_map(|l| {
        let rest = l.trim_start().strip_prefix('-')?;
        let rest = rest.trim_start_matches('-').strip_prefix('>')?.trim_start();
        let digits = rest.chars().take_while(char::is_ascii_digit).count();
        let n = rest[..digits].parse().ok()?;
        Some((n, rest[digits..].trim().to_string()))
    })
}

fn is_library(path: &str) -> bool {
    [
        "site-packages/",
        "dist-packages/",
        "/lib/python",
        "/Lib/",
        "<",
    ]
    .iter()
    .any(|m| path.contains(m))
        || path.ends_with(".pyx")
        || path.ends_with(".pxi")
}

fn file_name(path: &str) -> &str {
    path.rsplit(['/', '\\']).next().unwrap_or(path)
}

fn parse_frame(text: &str) -> Option<Frame> {
    let head = text.trim_start().lines().next()?;
    if let Some(rest) = head.strip_prefix("Cell In[") {
        let count = rest.split(']').next()?.parse().ok()?;
        let (line, code) = arrow_line(text)?;
        return Some(Frame::Cell(count, line, code));
    }
    if head.starts_with("[... skipping") {
        return Some(Frame::Library);
    }
    let path = head.strip_prefix("File ")?;
    let path = path.split(", in ").next()?;
    let file = path.rsplit_once(':').map_or(path, |(f, _)| f);
    match arrow_line(text) {
        Some((line, code)) if !is_library(&file.replace('\\', "/")) => {
            Some(Frame::File(format!("{}:{line}", file_name(file)), code))
        }
        _ => Some(Frame::Library),
    }
}

/// An interrupted cell didn't fail: the user stopped it. Say where it was, quietly.
fn stopped(items: &[String]) -> Vec<Line> {
    let own = items
        .iter()
        .filter_map(|t| parse_frame(t))
        .find_map(|f| match f {
            Frame::Cell(_, line, code) => Some((line, code)),
            _ => None,
        });
    vec![match own {
        Some((line, code)) => vec![
            (format!("stopped at line {line}  "), DIM.into()),
            (code, DIM.into()),
        ],
        None => dim("stopped"),
    }]
}

/// The code didn't even parse:
/// "  Cell In[5], line 1\n    x =\n       ^\nSyntaxError: invalid syntax"
fn syntax_error(items: &[String]) -> Option<(Vec<Line>, Option<ErrorAt>)> {
    let [text] = items else { return None };
    let mut lines = text.trim_end().lines();
    let (count, line) = lines
        .next()?
        .trim_start()
        .strip_prefix("Cell In[")?
        .split_once("], line ")?;
    let (count, line) = (count.parse().ok()?, line.trim().parse().ok()?);
    let mut body: Vec<&str> = lines.collect();
    let start = body.iter().position(|l| {
        l.split_once(':')
            .is_some_and(|(name, _)| name.ends_with("Error") && !name.contains(' '))
    })?;
    let message = body.split_off(start);
    let mut out = title(&message.join("\n"));
    let label = format!("line {line}  ");
    // code and caret keep their columns relative to each other
    let indent = body.first().map_or(0, |l| l.len() - l.trim_start().len());
    for (i, l) in body.iter().enumerate() {
        let lead = if i == 0 {
            label.clone()
        } else {
            " ".repeat(label.len())
        };
        let hl = if l.trim().chars().all(|c| "^~".contains(c)) {
            ERROR
        } else {
            OUTPUT
        };
        let code = l.get(indent..).unwrap_or_else(|| l.trim_start());
        out.push(vec![(lead, DIM.into()), (code.to_string(), hl.into())]);
    }
    let at = ErrorAt {
        count,
        line,
        code: body.first().map_or("", |l| l.trim()).to_string(),
        message: message[0].to_string(),
    };
    Some((out, Some(at)))
}

fn title(message: &str) -> Vec<Line> {
    message
        .lines()
        .map(|l| vec![(l.to_string(), ERROR_TITLE.into())])
        .collect()
}

/// The message first, then the lines the user wrote; runs of library frames become one
/// dim line. None when the traceback isn't one we understand (other kernels): the caller
/// shows it as it came.
fn short_traceback(
    ename: &str,
    evalue: &str,
    items: &[String],
) -> Option<(Vec<Line>, Option<ErrorAt>)> {
    // chained exceptions: the last section is the one that stopped the cell
    let start = items
        .iter()
        .rposition(|t| t.contains("Traceback (most recent call last)"))?;
    let frames: Vec<Frame> = items[start + 1..]
        .iter()
        .filter_map(|t| parse_frame(t))
        .collect();
    if frames.is_empty() {
        return None;
    }
    let own = frames.iter().find_map(|f| match f {
        Frame::Cell(n, line, code) => Some((*n, *line, code)),
        _ => None,
    });

    let message = if evalue.is_empty() {
        ename.to_string()
    } else {
        format!("{ename}: {}", plain(evalue))
    };
    let mut lines = title(&message);
    let label = |f: &Frame| match f {
        Frame::Cell(n, line, _) if own.is_some_and(|o| o.0 == *n) => format!("line {line}"),
        Frame::Cell(n, line, _) => format!("cell [{n}] line {line}"),
        Frame::File(at, _) => at.clone(),
        Frame::Library => String::new(),
    };
    let pad = frames.iter().map(|f| label(f).chars().count()).max()?;
    let mut steps: Vec<(Line, usize)> = Vec::new();
    let mut library = 0;
    for f in &frames {
        let step = match f {
            Frame::Library => {
                library += 1;
                let s = if library == 1 { "" } else { "s" };
                if library > 1 {
                    steps.pop();
                }
                dim(format!("… {library} library frame{s}"))
            }
            Frame::Cell(_, _, code) | Frame::File(_, code) => {
                library = 0;
                vec![
                    (format!("{:<pad$}  ", label(f)), DIM.into()),
                    (code.clone(), OUTPUT.into()),
                ]
            }
        };
        match steps.last_mut() {
            // endless recursion: a thousand times the same line
            Some((last, times)) if *last == step => *times += 1,
            _ => steps.push((step, 1)),
        }
    }
    for (step, times) in steps {
        lines.push(step);
        if times > 1 {
            let again = format!("… the same line {} more times", thousands(times - 1));
            lines.push(dim(again));
        }
    }
    // what the last exception was raised from / during
    if let Some(i) = items[..start]
        .iter()
        .rposition(|t| t.contains("The above exception was") || t.contains("During handling of"))
        && let Some(cause) = items[..i].iter().rev().find(|t| !t.trim().is_empty())
        && let Some(first) = cause.trim().lines().next()
        && Some(first) != message.lines().next()
    {
        lines.push(dim(format!("caused by {first}")));
    }
    if frames.len() > 1 || own.is_none() {
        lines.push(dim("<leader>jo shows the full traceback"));
    }
    let at = own.map(|(count, line, code)| ErrorAt {
        count,
        line,
        code: code.trim().to_string(),
        message: message.lines().next().unwrap_or(ename).to_string(),
    });
    Some((lines, at))
}

/// What Python prints to stderr, with the message in front.
pub fn readable_stderr(rows: Vec<Row>) -> Vec<Row> {
    let mut out = Vec::with_capacity(rows.len());
    let mut lines = Vec::new();
    for row in rows {
        match row {
            Row::Line(line) => lines.push(line),
            Row::More(_) => {
                out.extend(readable(std::mem::take(&mut lines)).map(Row::Line));
                out.push(row);
            }
        }
    }
    out.extend(readable(lines).map(Row::Line));
    out
}

fn readable(mut lines: Vec<Line>) -> impl Iterator<Item = Line> {
    let start = lines
        .iter()
        .position(|l| line_text(l).starts_with("  + Exception Group Traceback"));
    if let Some(start) = start {
        let text: Vec<String> = lines[start..].iter().map(line_text).collect();
        if let Some((group, n)) = exception_group(&text) {
            lines.splice(start..start + n, group);
        }
    }
    readable_warnings(lines).into_iter()
}

/// IPython prints exception groups the way Python does, as a tree. Keep the messages and
/// the lines from the notebook. Returns the lines and how many they replace.
fn exception_group(text: &[String]) -> Option<(Vec<Line>, usize)> {
    let mut out: Vec<Line> = Vec::new();
    let mut used = 0;
    let mut lines = text.iter().enumerate().peekable();
    while let Some((i, line)) = lines.next() {
        let Some(bar) = line.find(['|', '+']) else {
            break;
        };
        used = i + 1;
        let content = line[bar + 1..].strip_prefix(' ').unwrap_or("");
        if let Some(place) = content.trim_start().strip_prefix("File ") {
            let number = place
                .split(", line ")
                .nth(1)
                .and_then(|n| n.split(',').next());
            if place.contains("ipykernel_")
                && let (Some(n), Some((_, code))) = (number, lines.next())
            {
                let code = code.trim_start_matches([' ', '|']).to_string();
                out.push(vec![
                    (format!("line {n}  "), DIM.into()),
                    (code, OUTPUT.into()),
                ]);
            }
            continue;
        }
        let name = content.split(": ").next().unwrap_or("");
        let is_message = name.len() < content.len()
            && !name.is_empty()
            && name
                .chars()
                .all(|c| c.is_alphanumeric() || "._".contains(c));
        if is_message {
            let indent = " ".repeat(bar.saturating_sub(2));
            let hl = if indent.is_empty() {
                ERROR_TITLE
            } else {
                ERROR
            };
            out.push(vec![(format!("{indent}{content}"), hl.into())]);
        }
    }
    // the message comes last in a traceback: it goes first here
    let first = out.iter().position(|l| l[0].1 == ERROR_TITLE)?;
    out[..=first].rotate_right(1);
    Some((out, used))
}

/// Python warnings lead with a long path; the message is what matters. Turns
/// "/tmp/ipykernel_1/2.py:5: UserWarning: text" and the code line that follows into
/// "UserWarning: text" and "line 5  code".
fn readable_warnings(lines: Vec<Line>) -> Vec<Line> {
    let mut out = Vec::with_capacity(lines.len());
    let mut lines = lines.into_iter().peekable();
    while let Some(line) = lines.next() {
        let text = line_text(&line);
        let Some((place, message)) = warning(&text) else {
            out.push(match log_level(&text) {
                Some(hl) => vec![(text, hl.into())],
                None => line,
            });
            continue;
        };
        let mut head = vec![(message.to_string(), WARNING.into())];
        match lines.next_if(|l| line_text(l).starts_with("  ")) {
            Some(code) => {
                out.push(head);
                out.push(dim(format!("{place}  {}", line_text(&code).trim())));
            }
            // a message of several lines, or no source at hand
            None => {
                head.push((format!("  {place}"), DIM.into()));
                out.push(head);
            }
        }
    }
    out
}

/// Highlight for a line of Python's logging ("ERROR:root:text") or an IPython complaint
/// that is worth seeing.
fn log_level(line: &str) -> Option<&'static str> {
    match line.split_once(':')?.0 {
        "WARNING" => Some(WARNING),
        "ERROR" | "CRITICAL" | "UsageError" => Some(ERROR),
        _ => None,
    }
}

/// "/a/b/module.py:12: FutureWarning: text" → ("module.py:12", "FutureWarning: text")
fn warning(line: &str) -> Option<(String, &str)> {
    let at = line.find("Warning: ")?;
    let start = line[..at].rfind(": ")? + 2;
    let (path, number) = line[..start - 2].rsplit_once(':')?;
    let number: usize = number.parse().ok()?;
    let place = if path.contains("ipykernel_") {
        format!("line {number}")
    } else {
        format!("{}:{number}", file_name(path))
    };
    Some((place, &line[start..]))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn error(ename: &str, evalue: &str, tb: &[&str]) -> (Vec<String>, Option<ErrorAt>) {
        let (lines, at) = error_lines(
            &json!({"ename": ename, "evalue": evalue, "traceback": tb}),
            60,
        );
        (lines.iter().map(line_text).collect(), at)
    }

    #[test]
    fn errors_lead_with_the_message_and_your_lines() {
        let (lines, at) = error(
            "KeyError",
            "'west'",
            &[
                "\x1b[31m-------\x1b[39m",
                "\x1b[31mKeyError\x1b[39m      Traceback (most recent call last)",
                "File \x1b[32m~/.venv/lib/python3.13/site-packages/pandas/base.py:38\x1b[39m, in get_loc(self)\n     37 try:\n\x1b[32m---> 38\x1b[39m     return x",
                "\x1b[31mKeyError\x1b[39m: 'inner'",
                "\nThe above exception was the direct cause of the following exception:\n",
                "\x1b[31mKeyError\x1b[39m      Traceback (most recent call last)",
                "\x1b[36mCell\x1b[39m\x1b[36m \x1b[39m\x1b[32mIn[4]\x1b[39m\x1b[32m, line 5\x1b[39m\n      2     return 1\n\x1b[32m----> 5\x1b[39m mean_of('west')",
                "\x1b[36mCell\x1b[39m\x1b[36m \x1b[39m\x1b[32mIn[3]\x1b[39m\x1b[32m, line 2\x1b[39m, in mean_of(col)\n      1 def mean_of(col):\n\x1b[32m----> 2\x1b[39m     return df[col].mean()",
                "File ~/work/helpers.py:12, in f()\n---> 12 g()",
                "File ~/.venv/lib/python3.13/site-packages/pandas/frame.py:43, in g()\n---> 43 x",
                "File pandas/_libs/index.pyx:172, in h()",
                "\x1b[31mKeyError\x1b[39m: 'west'",
            ],
        );
        assert_eq!(
            lines,
            [
                "KeyError: 'west'",
                "line 5           mean_of('west')",
                "cell [3] line 2  return df[col].mean()",
                "helpers.py:12    g()",
                "… 2 library frames",
                "caused by KeyError: 'inner'",
                "<leader>jo shows the full traceback",
            ]
        );
        let at = at.unwrap();
        assert_eq!((at.count, at.line), (4, 5));
        assert_eq!(at.message, "KeyError: 'west'");
    }

    #[test]
    fn syntax_errors_point_at_the_character() {
        let (lines, at) = error(
            "SyntaxError",
            "invalid syntax (1.py, line 2)",
            &[
                "  Cell In[5], line 2\n    return x +\n              ^\nSyntaxError: invalid syntax\n",
            ],
        );
        assert_eq!(
            lines,
            [
                "SyntaxError: invalid syntax",
                "line 2  return x +",
                "                  ^",
            ]
        );
        let at = at.unwrap();
        assert_eq!((at.count, at.line), (5, 2));
        assert_eq!(at.message, "SyntaxError: invalid syntax");
    }

    #[test]
    fn recursion_is_counted_not_listed() {
        let again = "Cell In[1], line 2, in down(n)\n----> 2 return down(n + 1)";
        let mut tb = vec![
            "RecursionError  Traceback (most recent call last)",
            "Cell In[1], line 3\n----> 3 down(0)",
        ];
        tb.extend([again; 2970]);
        let (lines, _) = error("RecursionError", "maximum recursion depth exceeded", &tb);
        assert_eq!(
            lines[1..4],
            [
                "line 3  down(0)",
                "line 2  return down(n + 1)",
                "… the same line 2,969 more times",
            ]
        );
    }

    #[test]
    fn stopping_a_cell_is_not_an_error() {
        let (lines, at) = error(
            "KeyboardInterrupt",
            "",
            &[
                "KeyboardInterrupt  Traceback (most recent call last)",
                "Cell In[2], line 4\n      3 for x in loader:\n----> 4     step(x)",
                "KeyboardInterrupt: ",
            ],
        );
        assert_eq!(lines, ["stopped at line 4  step(x)"]);
        assert!(at.is_none());
    }

    #[test]
    fn errors_without_a_line_of_yours() {
        let (lines, at) = error(
            "ValueError",
            "no renderer",
            &[
                "ValueError  Traceback (most recent call last)",
                "File /x/site-packages/plotly/base.py:850, in show(self)\n--> 850 pio.show(self)",
                "ValueError: no renderer",
            ],
        );
        assert_eq!(
            lines,
            [
                "ValueError: no renderer",
                "… 1 library frame",
                "<leader>jo shows the full traceback"
            ]
        );
        assert!(at.is_none());
        assert_eq!(
            error("SystemExit", "1", &["An exception", "x"]).0,
            ["SystemExit: 1"]
        );
    }

    #[test]
    fn unknown_tracebacks_are_shown_as_they_come() {
        let (lines, at) = error("Error", "boom", &["Error in f(): boom", "at g()"]);
        assert_eq!(lines, ["Error in f(): boom", "at g()"]);
        assert!(at.is_none());
        assert_eq!(error("Error", "boom", &[]).0, ["Error: boom"]);
    }

    #[test]
    fn exception_groups_list_their_members() {
        let text = r#"before
  + Exception Group Traceback (most recent call last):
  |   File "/x/site-packages/IPython/core/interactiveshell.py", line 3823, in run_code
  |     exec(code_obj, self.user_global_ns, self.user_ns)
  |   File "/tmp/ipykernel_8889/3023786301.py", line 1, in <module>
  |     raise ExceptionGroup("failed", errors)
  | ExceptionGroup: failed (2 sub-exceptions)
  +-+---------------- 1 ----------------
    | ValueError: worker 0: bad batch
    +---------------- 2 ----------------
    | RuntimeError: worker 1: no memory
    +------------------------------------
after"#;
        let lines: Vec<String> = readable(ansi_lines(text, "UraynusStderr"))
            .map(|l| line_text(&l))
            .collect();
        assert_eq!(
            lines,
            [
                "before",
                "ExceptionGroup: failed (2 sub-exceptions)",
                "line 1  raise ExceptionGroup(\"failed\", errors)",
                "  ValueError: worker 0: bad batch",
                "  RuntimeError: worker 1: no memory",
                "after",
            ]
        );
    }

    #[test]
    fn warnings_lead_with_the_message() {
        let text = "/tmp/ipykernel_12/345.py:2: UserWarning: no mask\n  warnings.warn('no mask')\n\
                    /x/site-packages/torch/nn/module.py:77: FutureWarning: old\nINFO: Warning: 3";
        let lines: Vec<String> = readable_warnings(ansi_lines(text, "UraynusStderr"))
            .iter()
            .map(line_text)
            .collect();
        assert_eq!(
            lines,
            [
                "UserWarning: no mask",
                "line 2  warnings.warn('no mask')",
                "FutureWarning: old  module.py:77",
                "INFO: Warning: 3",
            ]
        );
    }
}

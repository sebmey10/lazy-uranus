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

fn strings(lines: &[&str]) -> Vec<String> {
    lines.iter().map(|s| s.to_string()).collect()
}

fn notebook(cells: Value) -> Notebook {
    let v = json!({"cells": cells, "metadata": {}, "nbformat": 4, "nbformat_minor": 5});
    Notebook::from_json("a.ipynb".into(), &v.to_string()).unwrap()
}

fn code(id: &str, source: &str, output: &str) -> Value {
    json!({"cell_type": "code", "execution_count": 1, "id": id, "metadata": {}, "source": source,
           "outputs": [{"output_type": "stream", "name": "stdout", "text": output}]})
}

/// Hand the engine a buffer; returns the ids of the cells it makes of it.
fn sync(nb: &mut Notebook, text: &[&str], known: &[(usize, &str)]) -> Vec<String> {
    let marker = |(line, id): &(usize, &str)| Marker {
        line: *line,
        id: id.to_string(),
    };
    let known: Vec<Marker> = known.iter().map(marker).collect();
    nb.apply_buffer(&strings(text), &known, "#");
    nb.cells.iter().map(|c| c.id.clone()).collect()
}

fn output(c: &Cell) -> String {
    c.outputs.iter().map(|o| join_source(&o["text"])).collect()
}

/// Open, edit nothing, save: the file must not change by a single byte.
#[track_caller]
fn unchanged(text: &str) {
    let mut nb = Notebook::from_json("a.ipynb".into(), text).unwrap();
    for comment in ["#", "//", "%", "--", ";;"] {
        let (lines, markers) = nb.to_buffer(comment);
        assert_eq!(nb.apply_buffer(&lines, &markers, comment), markers);
        assert_eq!(nb.to_buffer(comment).0, lines);
        assert_eq!(nb.to_string().unwrap(), text);
    }
    assert_eq!(nb.revision, 0);
}

#[test]
fn a_notebook_as_buffer_text() {
    let nb = Notebook::from_json("a.ipynb".into(), NB).unwrap();
    let (lines, markers) = nb.to_buffer("#");
    let text = [
        "# %% [markdown]",
        "# # Title",
        "#",
        "# Some text",
        "",
        "# %%",
        "import os",
        "print('hi')",
    ];
    assert_eq!(lines, text);
    let ids: Vec<(usize, &str)> = markers.iter().map(|m| (m.line, m.id.as_str())).collect();
    assert_eq!(ids, [(0, "m1"), (5, "c1")]);
}

#[test]
fn unedited_notebooks_are_saved_byte_for_byte() {
    for source in [
        json!([]),
        json!(""),
        json!("one string\nof two lines"),
        json!(["a\n"]),
        json!(["a\n", "\n", "\n"]),
        json!(["\n"]),
        json!(["  \n", "\t"]),
        json!(["a  \n", "  "]),
        json!(["a\r\n", "b\r\n"]),
        json!(["a\r", "b\u{c}\n", "\tc\u{a0}\n", "\u{a0}"]),
        json!(["# %%\n", "x"]),
        json!([
            "s = '''\n",
            "# %% [markdown]\n",
            "#%%\n",
            "    # %% x\n",
            "'''"
        ]),
        json!(["# \\%%\n", "# \\\\%% [raw]\n", "// %%\n", "%%%\n", "% %% x"]),
        json!(["%%time\n", "x = 1"]),
        json!(["%% x\n", "%%\n", "\\%% x\n", "  %% y\n", "%%[z"]),
        json!(["%%bash\n", "# %%time\n", "# %%% deep"]),
        json!(["#\n", "# a\n", "#  b\n", " c\n", " \n", "d"]),
        json!(["\n", "\n", "leading"]),
        json!(["\u{1b}[0m \u{0} é 😀 \u{2028}\n", "x"]),
    ] {
        let v = json!({"metadata": {}, "nbformat": 4, "nbformat_minor": 5, "cells": [
            {"cell_type": "code", "execution_count": null, "id": "a", "metadata": {}, "outputs": [], "source": source},
            {"cell_type": "markdown", "id": "b", "metadata": {}, "source": source},
            {"cell_type": "raw", "id": "c", "metadata": {}, "source": source},
        ]});
        unchanged(&json::write(v, &json::Style::default()).unwrap());
    }
    // files that aren't quite what the format says keep their quirks
    unchanged(r#"{"cells":[],"metadata":{},"nbformat":4,"nbformat_minor":5}"#);
    unchanged(r#"{"nbformat":4,"nbformat_minor":0,"cells":[{"source":["x"],"cell_type":"code"}]}"#);
    unchanged(
        r#"{"cells":[{"cell_type":"heading","source":"x","level":2,"outputs":null},{"cell_type":"raw","source":"","outputs":[]}]}"#,
    );
    unchanged(
        r#"{"cells":[{"cell_type":"code","source":"a = 1","execution_count":1.0,"metadata":{"collapsed":true,"scrolled":false,"y":1e-05,"title":"two\nlines"},"outputs":[{"output_type":"display_data","metadata":{},"data":{"text/plain":"one string","image/png":["aGk=\n","aGk=\n"],"application/json":[1,NaN]}}]},{"cell_type":"markdown","attachments":{"a.png":{"image/png":"aGk="}},"metadata":{"title":" odd"},"source":["![](attachment:a.png)"]}],"metadata":{"widgets":{"application/vnd.jupyter.widget-state+json":{"state":{},"version_major":2}},"signature":"sha256:0"}}"#,
    );
}

/// `URAYNUS_CORPUS=<folder> cargo test` opens and saves every notebook in it.
#[test]
fn corpus_is_saved_byte_for_byte() {
    fn walk(dir: &Path, count: &mut usize) {
        for e in std::fs::read_dir(dir).unwrap() {
            let p = e.unwrap().path();
            if p.is_dir() {
                walk(&p, count);
            } else if p.extension().is_some_and(|x| x == "ipynb") {
                unchanged(&std::fs::read_to_string(&p).unwrap());
                *count += 1;
            }
        }
    }
    if let Some(dir) = std::env::var_os("URAYNUS_CORPUS") {
        let mut count = 0;
        walk(Path::new(&dir), &mut count);
        println!("{count} notebooks");
    }
}

#[test]
fn an_edit_changes_only_its_own_lines() {
    let text = r#"{
  "nbformat": 4,
  "nbformat_minor": 0,
  "cells": [
    {
      "cell_type": "code",
      "source": [
        "a = 1\n",
        "\n"
      ],
      "metadata": {
        "id": "colab1"
      },
      "execution_count": 1.0,
      "outputs": []
    },
    {
      "cell_type": "code",
      "source": [
        "b = 2"
      ],
      "metadata": {},
      "execution_count": null,
      "outputs": []
    }
  ],
  "metadata": {}
}"#;
    let mut nb = Notebook::from_json("a.ipynb".into(), text).unwrap();
    let (mut lines, markers) = nb.to_buffer("#");
    *lines.last_mut().unwrap() = "b = 3".into();
    nb.apply_buffer(&lines, &markers, "#");
    assert_eq!(nb.to_string().unwrap(), text.replace("b = 2", "b = 3"));
    assert_eq!(nb.revision, 1);
    // running it: count and output appear, nothing else moves
    let id = nb.cells[1].id.clone();
    let c = nb.cell_mut(&id).unwrap();
    c.execution_count = Some(7);
    c.outputs
        .push(json!({"output_type": "stream", "name": "stdout", "text": "x\ny"}));
    let saved = nb.to_string().unwrap();
    assert!(saved.contains("\"execution_count\": 7"));
    assert!(saved.contains("\"x\\n\",\n            \"y\""));
    assert!(saved.contains("\"execution_count\": 1.0"));
}

#[test]
fn ids_are_only_written_where_the_format_has_them() {
    let cells = json!([{"cell_type": "raw", "metadata": {}, "source": []}]);
    for (minor, ids) in [(4, false), (5, true)] {
        let v = json!({"cells": cells, "metadata": {}, "nbformat": 4, "nbformat_minor": minor});
        let nb = Notebook::from_json("a.ipynb".into(), &v.to_string()).unwrap();
        assert_eq!(nb.to_json()["cells"][0].get("id").is_some(), ids);
        assert_eq!(nb.to_json()["nbformat_minor"], json!(minor));
    }
    let nb = notebook(json!([code("a", "1", ""), code("a", "2", "")]));
    assert_eq!(nb.cells[0].id, "a");
    assert_ne!(nb.cells[1].id, "a");
}

#[test]
fn what_is_not_a_notebook_is_refused() {
    for (text, why) in [
        ("", "not valid JSON"),
        ("{\"cells\": [", "not valid JSON"),
        ("{\n<<<<<<< HEAD\n}", "merge conflicts"),
        ("[]", "not an object"),
        ("{}", "no list of cells"),
        ("{\"cells\": {}}", "no list of cells"),
        ("{\"cells\": [1]}", "cell 1"),
        ("{\"cells\": [{\"outputs\": [1]}]}", "outputs"),
        ("{\"cells\": [], \"metadata\": []}", "metadata"),
        ("{\"cells\": [], \"nbformat\": 5}", "format 5"),
        ("{\"cells\": [], \"nbformat\": 1}", "format 1"),
    ] {
        let e = format!(
            "{:#}",
            Notebook::from_json("a".into(), text).expect_err(text)
        );
        assert!(e.contains(why), "{text}: {e}");
    }
}

#[test]
fn a_script_under_a_notebooks_name_becomes_one() {
    let path = std::env::temp_dir().join(format!("uraynus-{}.ipynb", new_id()));
    std::fs::write(&path, "\n# %% [markdown]\n# Hi\n\n# %%\nx = 1\n").unwrap();
    let mut nb = Notebook::load(&path).unwrap();
    assert!(nb.notice.is_some());
    nb.save(&path, false, false).unwrap();
    let nb = Notebook::load(&path).unwrap();
    std::fs::remove_file(&path).unwrap();
    let cells: Vec<_> = nb
        .cells
        .iter()
        .map(|c| (c.kind, c.source.as_str()))
        .collect();
    assert_eq!(
        cells,
        [(CellKind::Markdown, "Hi"), (CellKind::Code, "x = 1")]
    );
}

#[test]
fn old_formats_are_converted() {
    let text = r#"{"metadata": {"name": "old"}, "nbformat": 3, "nbformat_minor": 0, "worksheets": [{"metadata": {}, "cells": [
        {"cell_type": "heading", "level": 2, "metadata": {}, "source": ["Hello"]},
        {"cell_type": "markdown", "metadata": {}, "source": ["text"]},
        {"cell_type": "code", "collapsed": false, "input": ["1/0\n", "2"], "language": "python", "metadata": {}, "prompt_number": 3, "outputs": [
            {"output_type": "stream", "stream": "stderr", "text": ["hi"]},
            {"output_type": "pyout", "prompt_number": 3, "metadata": {}, "text": ["2"], "html": ["<b>2</b>"], "json": "[1]"},
            {"output_type": "display_data", "metadata": {}, "png": "aGk="},
            {"output_type": "pyerr", "ename": "E", "evalue": "v", "traceback": ["t"]}]}]}]}"#;
    let mut nb = Notebook::from_json("a.ipynb".into(), text).unwrap();
    assert!(nb.notice.as_ref().unwrap().contains("old format 3"));
    let saved = nb.to_json();
    assert_eq!(saved["nbformat"], json!(4));
    assert_eq!(saved["metadata"], json!({}));
    assert!(saved.get("worksheets").is_none());
    assert_eq!(nb.cells[0].source, "## Hello");
    let c = &saved["cells"][2];
    assert_eq!(c["source"], json!(["1/0\n", "2"]));
    assert_eq!(c["execution_count"].as_i64(), Some(3));
    assert_eq!(c["metadata"]["collapsed"], false);
    assert_eq!(c["outputs"][0]["name"], "stderr");
    assert_eq!(c["outputs"][1]["output_type"], "execute_result");
    assert_eq!(c["outputs"][1]["data"]["text/html"], json!(["<b>2</b>"]));
    assert_eq!(
        c["outputs"][1]["data"]["application/json"][0].as_i64(),
        Some(1)
    );
    assert_eq!(c["outputs"][2]["data"]["image/png"], "aGk=");
    assert_eq!(c["outputs"][3]["output_type"], "error");
    let (lines, markers) = nb.to_buffer("#");
    nb.apply_buffer(&lines, &markers, "#");
    assert_eq!(nb.to_json(), saved);
}

#[test]
fn text_above_the_first_marker_is_a_cell() {
    let p = parse_buffer(&strings(&["x = 1", "# %%", "y"]), "#");
    assert_eq!(p.len(), 2);
    assert_eq!((p[0].line, p[0].source.as_str()), (None, "x = 1"));
    assert_eq!(parse_buffer(&strings(&["", " ", "# %%"]), "#").len(), 1);
}

#[test]
fn new_and_moved_cells() {
    let mut nb = Notebook::from_json("a.ipynb".into(), NB).unwrap();
    let text = [
        "# %%",
        "import os",
        "print('hi')",
        "",
        "# %%",
        "x = 1",
        "# %% [markdown]",
        "# # Title",
    ];
    let ids = sync(&mut nb, &text, &[(0, "c1"), (6, "m1")]);
    assert_eq!((ids[0].as_str(), ids[2].as_str()), ("c1", "m1"));
    assert_eq!(nb.cells[1].source, "x = 1");
    assert_eq!(nb.cells[0].outputs.len(), 1);
    assert_eq!(nb.cells[2].source, "# Title");
}

#[test]
fn removed_cells_come_back_with_their_outputs() {
    let nb0 = notebook(json!([code("a", "1", "one"), code("b", "2", "two")]));
    // deleted, synced, undone
    let mut nb = nb0.clone();
    assert_eq!(sync(&mut nb, &["# %%", "2"], &[(0, "b")]), ["b"]);
    nb.cell_mut("a").unwrap().execution_count = Some(9); // it was still running
    let both = ["# %%", "1", "", "# %%", "2"];
    assert_eq!(sync(&mut nb, &both, &[(0, "a"), (3, "b")]), ["a", "b"]);
    assert_eq!(output(&nb.cells[0]), "one");
    assert_eq!(nb.cells[0].execution_count, Some(9));
    // cut and pasted below, with a sync in between or not; the editor has lost the id
    for step in [true, false] {
        let mut nb = nb0.clone();
        if step {
            sync(&mut nb, &["# %%", "2"], &[(0, "b")]);
        }
        let moved = ["# %%", "2", "# %%", "1", "", ""];
        assert_eq!(sync(&mut nb, &moved, &[(0, "b")]), ["b", "a"]);
        assert_eq!(output(&nb.cells[1]), "one");
    }
    // the first marker deleted: its text is still the same cell
    let mut nb = nb0.clone();
    assert_eq!(sync(&mut nb, &["1", "# %%", "2"], &[(1, "b")]), ["a", "b"]);
    // different text or kind, or nothing at all: a new cell
    let mut nb = nb0.clone();
    for other in [["# %%", "1 "], ["# %% [raw]", "# 1"], ["# %%", ""]] {
        let ids = sync(&mut nb, &other, &[]);
        assert!(!["a", "b"].contains(&ids[0].as_str()), "{other:?}");
        assert!(nb.cells[0].outputs.is_empty());
    }
}

#[test]
fn ids_survive_a_reload_of_a_file_without_ids() {
    let text = r#"{"cells":[{"cell_type":"code","source":"1"},{"cell_type":"code","source":"2"},{"cell_type":"code","source":"2"}]}"#;
    let old = Notebook::from_json("a".into(), text).unwrap();
    let mut new = Notebook::from_json("a".into(), &text.replace("\"1\"", "\"9\"")).unwrap();
    new.take_ids(&old);
    let ids = |nb: &Notebook| -> Vec<String> { nb.cells.iter().map(|c| c.id.clone()).collect() };
    assert_eq!(ids(&new)[1..], ids(&old)[1..]);
    assert_ne!(ids(&new)[0], ids(&old)[0]);
}

#[test]
fn the_editors_ids_are_kept() {
    // the engine was restarted: it has other ids for the same cells
    let mut nb = notebook(json!([code("a", "1", "one"), code("b", "2", "two")]));
    let text = ["# %%", "1", "", "# %%", "2", "", "# %%", "3"];
    let ids = sync(&mut nb, &text, &[(0, "x"), (3, "y"), (6, "z")]);
    assert_eq!(ids, ["x", "y", "z"]);
    assert_eq!(output(&nb.cells[1]), "two");
}

#[test]
fn a_copy_gets_its_own_id_and_no_outputs() {
    let mut nb = notebook(json!([code("a", "1", "one")]));
    let twice = ["# %%", "1", "", "# %%", "1"];
    for known in [&[(0, "a")][..], &[(0, "a"), (3, "a")]] {
        let ids = sync(&mut nb, &twice, known);
        assert_eq!(ids[0], "a");
        assert_ne!(ids[1], "a");
        assert_eq!(output(&nb.cells[0]), "one");
        assert!(nb.cells[1].outputs.is_empty());
    }
}

#[test]
fn removed_cells_do_not_pile_up() {
    let big = "x".repeat(REMOVED_BYTES / 4);
    let cells: Vec<Value> = (0..6)
        .map(|i| {
            let mut c = code(&format!("c{i}"), &format!("{i}"), "");
            c["outputs"][0]["text"] = json!([big]);
            c
        })
        .collect();
    let mut nb = notebook(json!(cells));
    sync(&mut nb, &["# %%"], &[]);
    assert_eq!(nb.removed.len(), 3);
    assert_eq!(nb.removed.last().unwrap().id, "c5");
}

#[test]
fn changing_the_kind_and_back_loses_nothing() {
    let image = json!({"x.png": {"image/png": "aGk="}});
    let mut nb = notebook(json!([code("a", "1", "one"),
        {"cell_type": "markdown", "id": "m", "metadata": {}, "attachments": image,
         "source": "![](attachment:x.png)"}]));
    let before = nb.to_json();
    let text = nb.to_buffer("#").0;
    let known = [(0, "a"), (3, "m")];
    let other = [
        "# %% [markdown]",
        "# 1",
        "",
        "# %%",
        "![](attachment:x.png)",
    ];
    sync(&mut nb, &other, &known);
    let saved = nb.to_json();
    assert!(saved["cells"][0].get("outputs").is_none());
    assert!(saved["cells"][0].get("execution_count").is_none());
    assert!(saved["cells"][1].get("attachments").is_none());
    assert_eq!(saved["cells"][1]["outputs"], json!([]));
    assert_eq!(saved["cells"][1].get("execution_count"), Some(&Value::Null));
    let text: Vec<&str> = text.iter().map(String::as_str).collect();
    sync(&mut nb, &text, &known);
    assert_eq!(nb.to_json(), before);
}

#[test]
fn images_follow_markdown_text() {
    let mut nb = notebook(json!([{"cell_type": "markdown", "id": "m", "metadata": {},
        "source": "a\n![b](attachment:my%20pic.png)",
        "attachments": {"my pic.png": {"image/png": "aGk="}}}]));
    // split in two: the image is shown in the second half
    let split = [
        "# %% [markdown]",
        "# a",
        "# %% [markdown]",
        "# ![b](attachment:my%20pic.png)",
    ];
    sync(&mut nb, &split, &[(0, "m")]);
    assert_eq!(
        nb.to_json()["cells"][1]["attachments"]["my pic.png"]["image/png"],
        "aGk="
    );
}

#[test]
fn titles_are_kept_in_the_metadata() {
    let mut nb = notebook(json!([code("a", "1", ""),
        {"cell_type": "markdown", "metadata": {}, "source": "x", "id": "m"}]));
    let text = ["# %% Load data", "1", "", "# %% [markdown] Intro", "# x"];
    sync(&mut nb, &text, &[(0, "a"), (3, "m")]);
    assert_eq!(nb.cells[0].extra["metadata"]["title"], "Load data");
    assert_eq!(nb.to_buffer("#").0, text);
    sync(&mut nb, &["# %%", "1"], &[(0, "a")]);
    assert_eq!(nb.cells[0].extra["metadata"], json!({}));
}

#[test]
fn saving_refuses_to_destroy_what_others_wrote() {
    let dir = std::env::temp_dir().join(format!("uraynus-save-{}", new_id()));
    std::fs::create_dir_all(&dir).unwrap();
    let [a, b, c] = ["a", "b", "c"].map(|n| dir.join(format!("{n}.ipynb")));
    std::fs::write(&a, NB).unwrap();
    std::fs::write(&b, "mine").unwrap();
    let mut nb = Notebook::load(&a).unwrap();
    nb.save(&a, false, false).unwrap();
    nb.save(&a, false, false).unwrap();
    // a copy elsewhere doesn't change where the notebook lives
    assert!(nb.save(&b, false, false).is_err());
    assert_eq!(std::fs::read_to_string(&b).unwrap(), "mine");
    nb.save(&b, true, false).unwrap();
    assert_eq!(nb.path, a);
    nb.save(&c, false, true).unwrap(); // :saveas
    nb.save(&c, false, false).unwrap();
    std::fs::write(&c, "theirs").unwrap();
    assert!(nb.save(&c, false, false).is_err());
    nb.save(&c, true, false).unwrap();
    nb.save(&c, false, false).unwrap();
    std::fs::remove_dir_all(dir).unwrap();
}

/// xorshift: the same edits on every run.
struct Random(u64);
impl Random {
    fn below(&mut self, n: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 >> 33) as usize % n
    }
}

const LINES: [&str; 22] = [
    "",
    "  ",
    "x = 1",
    "x = 1",
    "print('é')",
    "# %%",
    "#%%",
    "# %% [markdown]",
    "# %% [raw]",
    "# %% a title",
    "# %%time",
    "%%bash",
    "%% x",
    "# \\%% x",
    "# text",
    "#",
    "#  two",
    "# %%[odd] y",
    "    # %%",
    "'''",
    "\t",
    "# \u{a0}%%",
];

/// Random edits: every line stays in exactly one cell, outputs stay with their cell, and
/// what is saved opens as the same buffer.
#[test]
fn random_edits_lose_nothing() {
    let mut random = Random(0x9e37_79b9_7f4a_7c15);
    // blank lines, and `#` for one in markdown, may go when they end a cell
    let is_text = |l: &str, comment: &str| {
        let bare = l.strip_prefix(comment).unwrap_or(l);
        !bare.chars().all(is_blank)
    };
    for round in 0..400 {
        let comment = ["#", "#", "%", "//"][round % 4];
        let mut nb = notebook(json!([code("a", "1\n", "a|1"), code("b", "2", "b|2")]));
        // the buffer as an editor holds it: each line with the cell id its mark carries
        type Line = (String, Option<String>);
        let mut buf: Vec<Line> = Vec::new();
        let mut cut: Vec<Line> = Vec::new();
        for _ in 0..25 {
            if buf.is_empty() || random.below(6) == 0 {
                let (lines, markers) = nb.to_buffer(comment);
                buf = lines.into_iter().map(|l| (l, None)).collect();
                for m in markers {
                    buf[m.line].1 = Some(m.id);
                }
            }
            let at = random.below(buf.len());
            let some_line = LINES[random.below(LINES.len())].to_string();
            match random.below(5) {
                0 | 1 => buf.insert(at, (some_line, None)),
                2 => buf[at].0 = some_line,
                3 => {
                    let end = (at + 1 + random.below(5)).min(buf.len());
                    cut = buf.drain(at..end).collect();
                }
                _ => {
                    buf.splice(at..at, cut.iter().cloned());
                }
            }
            let lines: Vec<String> = buf.iter().map(|l| l.0.clone()).collect();
            let mut known = Vec::new();
            for (line, (text, id)) in buf.iter().enumerate() {
                if parse_marker(text, comment).is_some()
                    && let Some(id) = id.clone()
                {
                    known.push(Marker { line, id });
                }
            }
            let markers = nb.apply_buffer(&lines, &known, comment);

            // the cells hold the buffer's lines, in order, each once
            let marker_lines: HashSet<usize> = markers.iter().map(|m| m.line).collect();
            let mut left = 0;
            let mut held = nb.cells.iter().flat_map(|c| {
                let lines = to_lines(c.kind, &c.source, comment);
                lines.into_iter().map(move |l| (c.kind, l))
            });
            for (i, line) in lines.iter().enumerate() {
                if marker_lines.contains(&i) || !is_text(line, comment) {
                    continue;
                }
                assert_eq!(parse_marker(line, comment), None);
                left += 1;
                let found = held.any(|(kind, l)| {
                    let source = |l: &String| to_source(kind, std::slice::from_ref(l), comment);
                    l == *line || source(&l) == source(line)
                });
                assert!(found, "lost {line:?} of {lines:#?}");
            }
            drop(held);
            let all: usize = nb
                .cells
                .iter()
                .flat_map(|c| to_lines(c.kind, &c.source, comment))
                .filter(|l| is_text(l, comment))
                .count();
            assert!(all <= left, "doubled a line of {lines:#?}");

            // ids are unique, and the editor is told about each marker
            let ids: HashSet<&String> = nb.cells.iter().map(|c| &c.id).collect();
            assert_eq!(ids.len(), nb.cells.len());
            let expected = lines
                .iter()
                .filter(|l| parse_marker(l, comment).is_some())
                .count();
            assert_eq!(markers.len(), expected);
            assert!(markers.iter().all(|m| ids.contains(&m.id)));
            for c in nb.cells.iter().filter(|c| !c.outputs.is_empty()) {
                assert_eq!(output(c).split('|').next(), Some(c.id.as_str()));
            }
            // a second sync changes nothing
            let (cells, revision) = (nb.to_json(), nb.revision);
            assert_eq!(nb.apply_buffer(&lines, &markers, comment), markers);
            assert_eq!((nb.to_json(), nb.revision), (cells, revision));
            // saved and opened again it is the same buffer
            let saved = nb.to_string().unwrap();
            let again = Notebook::from_json("a.ipynb".into(), &saved).unwrap();
            assert_eq!(again.to_buffer(comment).0, nb.to_buffer(comment).0);
            assert_eq!(again.to_string().unwrap(), saved);

            for l in buf.iter_mut() {
                l.1 = None;
            }
            for m in markers {
                buf[m.line].1 = Some(m.id);
            }
        }
    }
}

#[test]
fn marker_variants() {
    use CellKind::*;
    let hash = |l| parse_marker(l, "#");
    assert_eq!(hash("# %%"), Some((Code, "")));
    assert_eq!(hash("#%% [markdown]"), Some((Markdown, "")));
    assert_eq!(hash("  # %% [md] Intro"), Some((Markdown, "Intro")));
    assert_eq!(hash("# %%[raw]"), Some((Raw, "")));
    assert_eq!(hash("# %% [later] plot"), Some((Code, "[later] plot")));
    assert_eq!(parse_marker("// %% [raw]", "//"), Some((Raw, "")));
    // commented-out magics and text are not markers
    for l in [
        "# %%timeit",
        "%%timeit",
        "x = 1 # %%",
        "# %%% x",
        "# \\%%",
        "# a %%",
        "#\u{a0}%%",
    ] {
        assert_eq!(hash(l), None, "{l}");
    }
}

#[test]
fn what_jupyter_had_folded() {
    let cell = |kind: &str, meta: Value| {
        let v = json!({"cell_type": kind, "metadata": meta, "source": "", "outputs": []});
        Cell::from_json(v).unwrap().folded()
    };
    assert_eq!(cell("code", json!({})), None);
    assert_eq!(cell("code", json!({"collapsed": false})), None);
    assert_eq!(cell("code", json!({"collapsed": true})), Some("output"));
    let hidden = json!({"jupyter": {"outputs_hidden": true}});
    assert_eq!(cell("code", hidden), Some("output"));
    let hidden = json!({"jupyter": {"source_hidden": true}});
    assert_eq!(cell("code", hidden), Some("source"));
    let heading = json!({"jp-MarkdownHeadingCollapsed": true});
    assert_eq!(cell("markdown", heading), Some("section"));
}

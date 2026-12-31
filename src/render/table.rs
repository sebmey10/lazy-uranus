//! Tables as text: aligned columns, one quiet rule under the header, and what doesn't
//! fit left out of the middle, like pandas does.

use super::text::{ellipsize, line_text, line_width, push_chunk, thousands, trim_end};
use super::{BOLD, DIM, Line, OUTPUT, QUIET, TABLE_RULE};

#[derive(Debug, Clone, Default)]
pub struct Cell {
    pub text: Line,
    /// a header cell (`<th>`): column names and the index
    pub head: bool,
    pub colspan: usize,
    pub rowspan: usize,
    /// None: numbers go right, text left
    pub align: Option<Align>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Align {
    Left,
    Center,
    Right,
}

#[derive(Debug, Default)]
pub struct Table {
    pub rows: Vec<Vec<Cell>>,
    /// how many of `rows` are column headers
    pub head_rows: usize,
    pub caption: Option<Line>,
    /// "500 rows × 3 columns", when the table is only a part
    pub size: Option<String>,
}

/// Space between columns.
const GAP: usize = 2;
/// Cells that are looked at: with spans a few KB of HTML can ask for billions.
const MOST_CELLS: usize = 4_000_000;
/// Text columns are shortened to these widths, in turn, to make a table fit.
const TEXT_WIDTHS: [usize; 5] = [60, 45, 32, 24, 16];

/// A table with spans resolved: every row has every column.
struct Grid {
    rows: Vec<Vec<Cell>>,
    head: usize,
    columns: usize,
    /// leading columns that name the row
    index: usize,
}

/// A column to draw.
struct Column {
    /// index in the grid
    at: usize,
    width: usize,
    /// not the column itself but a "…", for this one and maybe more after it
    gap: bool,
}

impl Grid {
    fn new(table: &Table) -> Self {
        let mut rows: Vec<Vec<Option<Cell>>> = vec![Vec::new(); table.rows.len()];
        let widest = MOST_CELLS / rows.len().max(1);
        for (r, row) in table.rows.iter().enumerate() {
            let mut c = 0;
            for cell in row {
                while rows[r].get(c).is_some_and(Option::is_some) {
                    c += 1;
                }
                if c >= widest {
                    break;
                }
                let (down, right) = (cell.rowspan.max(1), cell.colspan.max(1));
                let right = right.min(widest - c);
                for (i, below) in rows.iter_mut().skip(r).take(down).enumerate() {
                    if below.len() < c + right {
                        below.resize(c + right, None);
                    }
                    for (j, slot) in below[c..c + right].iter_mut().enumerate() {
                        let covered = Cell {
                            head: cell.head,
                            ..Cell::default()
                        };
                        *slot = Some(if (i, j) == (0, 0) {
                            cell.clone()
                        } else {
                            covered
                        });
                    }
                }
                c += right;
            }
        }
        let columns = rows.iter().map(Vec::len).max().unwrap_or(0);
        let mut rows: Vec<Vec<Cell>> = rows
            .into_iter()
            .map(|mut row| {
                row.resize(columns, None);
                row.into_iter().map(Option::unwrap_or_default).collect()
            })
            .collect();
        let mut head = table.head_rows.min(rows.len());
        let index = (0..columns)
            .take_while(|&c| rows.len() > head && rows[head..].iter().all(|row| row[c].head))
            .count();
        // pandas gives the index names a header row of their own: join it with the one above
        let blank = |cells: &[Cell]| cells.iter().all(|c| line_text(&c.text).trim().is_empty());
        if head >= 2 && blank(&rows[head - 1][index..]) && blank(&rows[head - 2][..index]) {
            let names = rows.remove(head - 1);
            head -= 1;
            for (cell, name) in rows[head - 1].iter_mut().zip(names).take(index) {
                *cell = name;
            }
        }
        Grid {
            rows,
            head,
            columns,
            index,
        }
    }

    fn body(&self) -> &[Vec<Cell>] {
        &self.rows[self.head..]
    }

    fn is_numeric(&self, column: usize) -> bool {
        let mut numbers = 0;
        for row in self.body() {
            let text = line_text(&row[column].text);
            match text.trim() {
                "" | "..." | "…" | "NaN" | "nan" | "None" | "NaT" | "<NA>" | "null" | "-" | "—" =>
                    {}
                t if looks_like_number(t) => numbers += 1,
                _ => return false,
            }
        }
        numbers > 0
    }

    /// pandas' own "columns left out" column
    fn is_gap(&self, column: usize) -> bool {
        !self.body().is_empty()
            && self
                .rows
                .iter()
                .all(|row| matches!(line_text(&row[column].text).trim(), "..." | "…" | ""))
            && self
                .rows
                .iter()
                .any(|row| line_text(&row[column].text).contains(['.', '…']))
    }

    /// Width a column needs, not counting headers that span several.
    fn width(&self, column: usize) -> usize {
        let cells = self.rows.iter().map(|row| &row[column]);
        cells
            .filter(|c| c.colspan <= 1)
            .map(|c| line_width(&c.text))
            .max()
            .unwrap_or(0)
    }

    /// Which columns fit in `room`, and how wide each is. The index always stays; the
    /// others are taken from both ends in turn.
    fn fit(&self, room: usize) -> Vec<Column> {
        let numeric: Vec<bool> = (0..self.columns).map(|c| self.is_numeric(c)).collect();
        let natural: Vec<usize> = (0..self.columns).map(|c| self.width(c)).collect();
        let total =
            |widths: &[usize]| widths.iter().sum::<usize>() + GAP * self.columns.max(1) - GAP;
        let shorten = |cap: usize| -> Vec<usize> {
            (0..self.columns)
                .map(|c| {
                    if numeric[c] {
                        natural[c]
                    } else {
                        natural[c].min(cap)
                    }
                })
                .collect()
        };
        let gap = (self.index..self.columns).find(|&c| self.is_gap(c));
        let left_out = |at: usize| Column {
            at,
            width: 1,
            gap: true,
        };
        let all = |widths: Vec<usize>| -> Vec<Column> {
            let column = |(at, width)| match gap {
                Some(g) if g == at => left_out(at),
                _ => Column {
                    at,
                    width,
                    gap: false,
                },
            };
            widths.into_iter().enumerate().map(column).collect()
        };
        if total(&natural) <= room {
            return all(natural);
        }
        if let Some(widths) = TEXT_WIDTHS
            .iter()
            .map(|w| shorten(*w))
            .find(|w| total(w) <= room)
        {
            return all(widths);
        }
        let widths = shorten(32);
        let index: usize = widths[..self.index].iter().map(|w| w + GAP).sum();
        let mut left_over = room.saturating_sub(index + 1);
        let (mut from, mut to) = (self.index, self.columns);
        let (stop_left, stop_right) = gap.map_or((self.columns, 0), |g| (g, g + 1));
        let mut take = |c: usize| {
            let fits = left_over >= widths[c] + GAP;
            if fits {
                left_over -= widths[c] + GAP;
            }
            fits
        };
        loop {
            let left = from < to.min(stop_left) && take(from);
            from += left as usize;
            let right = to > from.max(stop_right) && take(to - 1);
            to -= right as usize;
            if !left && !right {
                break;
            }
        }
        if from == self.index && to == self.columns && self.index < self.columns {
            // not even one: show what fits of the first
            let mut columns = all(widths);
            columns.truncate(from + 1);
            columns[from].width = room.saturating_sub(index + 1 + GAP).max(8);
            if self.columns > from + 1 {
                columns.push(left_out(from + 1));
            }
            return columns;
        }
        let mut columns = all(widths);
        let right = columns.split_off(to);
        columns.truncate(from);
        columns.push(left_out(from));
        columns.extend(right);
        columns
    }
}

fn looks_like_number(s: &str) -> bool {
    let s = s
        .trim_end_matches('%')
        .trim_start_matches(['$', '€', '£', '+']);
    let s = s.replace([',', '_', ' '], "");
    // "inf", "1e-5" and "-0.5" parse; "infinity" and "nan" as words are fine too
    s.parse::<f64>().is_ok()
}

/// Draw the table at most `width` columns wide and about `max_lines` lines high (0 = no
/// limit). Returns the lines and how many rows are left out.
pub fn layout(table: &Table, width: usize, max_lines: usize) -> (Vec<Line>, usize) {
    let grid = Grid::new(table);
    let mut lines: Vec<Line> = table.caption.iter().cloned().collect();
    if grid.columns == 0 {
        return (lines, 0);
    }
    let columns = grid.fit(width);
    let aligns: Vec<Align> = columns
        .iter()
        .map(|c| {
            let given = grid.body().first().and_then(|row| row[c.at].align);
            let right = !c.gap && grid.is_numeric(c.at);
            given.unwrap_or(if right { Align::Right } else { Align::Left })
        })
        .collect();

    let draw = |row: &[Cell], head: bool| -> Line {
        let mut line = Line::new();
        let mut i = 0;
        while i < columns.len() {
            let Column { at, mut width, gap } = columns[i];
            let mut align = aligns[i];
            i += 1;
            let text = if gap {
                vec![("…".to_string(), DIM.to_string())]
            } else {
                // a header over several columns has their width together
                let end = at + row[at].colspan.max(1);
                while let Some(next) = columns.get(i).filter(|next| next.at < end) {
                    width += GAP + next.width;
                    align = Align::Center;
                    i += 1;
                }
                styled(&row[at], head, at < grid.index)
            };
            let text = ellipsize(&text, width);
            let blank = width - line_width(&text).min(width);
            let before = match align {
                Align::Left => 0,
                Align::Center => blank / 2,
                Align::Right => blank,
            };
            // a coloured cell (Styler) is coloured all over
            let ground = match text.first() {
                Some((_, hl)) if hl.starts_with("UraynusSgr_") => hl.clone(),
                _ => OUTPUT.into(),
            };
            push_chunk(&mut line, " ".repeat(before), &ground);
            for (t, hl) in text {
                push_chunk(&mut line, t, &hl);
            }
            push_chunk(&mut line, " ".repeat(blank - before), &ground);
            if i < columns.len() {
                push_chunk(&mut line, " ".repeat(GAP), OUTPUT);
            }
        }
        trim_end(&mut line, OUTPUT);
        line
    };

    for row in &grid.rows[..grid.head] {
        lines.push(draw(row, true));
    }
    let table_width = columns.iter().map(|c| c.width + GAP).sum::<usize>() - GAP;
    if grid.head > 0 {
        lines.push(vec![("─".repeat(table_width), TABLE_RULE.into())]);
    }
    let body = grid.body();
    let room = max_lines.saturating_sub(lines.len() + 2).max(4);
    let hidden = if max_lines > 0 && body.len() > room + 1 {
        body.len() - room
    } else {
        0
    };
    let top = (body.len() - hidden).div_ceil(2);
    for (i, row) in body.iter().enumerate() {
        if hidden > 0 && i == top {
            let dots = |_: &Cell| Cell {
                text: vec![("…".into(), DIM.into())],
                ..Cell::default()
            };
            let dots: Vec<Cell> = row.iter().map(dots).collect();
            lines.push(draw(&dots, false));
        }
        if hidden == 0 || i < top || i >= top + hidden {
            lines.push(draw(row, false));
        }
    }
    let left_out = columns.len() < grid.columns;
    let size = table.size.clone().or_else(|| {
        (hidden > 0 || left_out).then(|| {
            let (rows, columns) = (body.len(), grid.columns - grid.index);
            format!("{} × {}", count(rows, "row"), count(columns, "column"))
        })
    });
    if let Some(size) = size {
        let more = if hidden > 0 || left_out {
            " · <leader>jo shows everything"
        } else {
            ""
        };
        lines.push(vec![(format!("{size}{more}"), DIM.into())]);
    }
    (lines, hidden)
}

/// "1 row", "2,000 rows"
fn count(n: usize, what: &str) -> String {
    let s = if n == 1 { "" } else { "s" };
    format!("{} {what}{s}", thousands(n))
}

/// A cell's text with the table's own highlights where it has none.
fn styled(cell: &Cell, head: bool, index: bool) -> Line {
    let hl = match (head, index) {
        (true, false) => BOLD,
        (_, true) => QUIET,
        (false, false) => OUTPUT,
    };
    cell.text
        .iter()
        .map(|(t, own)| match (t.as_str(), own.as_str()) {
            ("..." | "…", _) => ("…".into(), DIM.into()),
            (_, OUTPUT) => (t.clone(), hl.into()),
            _ => (t.clone(), own.clone()),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn table(head: &[&[&str]], body: &[&[&str]], index: usize) -> Table {
        let cell = |s: &str, head: bool| Cell {
            text: vec![(s.into(), OUTPUT.into())],
            head,
            ..Cell::default()
        };
        let head_rows = head
            .iter()
            .map(|r| r.iter().map(|s| cell(s, true)).collect());
        let body_rows = body.iter().map(|r| {
            r.iter()
                .enumerate()
                .map(|(i, s)| cell(s, i < index))
                .collect()
        });
        Table {
            rows: head_rows.chain(body_rows).collect(),
            head_rows: head.len(),
            ..Table::default()
        }
    }

    fn drawn(t: &Table, width: usize, max_lines: usize) -> Vec<String> {
        layout(t, width, max_lines)
            .0
            .iter()
            .map(line_text)
            .collect()
    }

    #[test]
    fn numbers_go_right_text_goes_left() {
        let t = table(
            &[&["", "name", "loss"]],
            &[&["0", "日本", "1.50"], &["10", "small", "NaN"]],
            1,
        );
        assert_eq!(
            drawn(&t, 80, 0),
            [
                "    name   loss",
                "───────────────",
                " 0  日本   1.50",
                "10  small   NaN",
            ]
        );
        let (lines, _) = layout(&t, 80, 0);
        assert_eq!(lines[0][1], ("name".into(), BOLD.into()));
        assert_eq!(lines[2][1], ("0".into(), QUIET.into()));
    }

    #[test]
    fn index_names_share_the_header_line() {
        let t = table(
            &[&["", "loss"], &["run", ""]],
            &[&["a", "1"], &["b", "2"]],
            1,
        );
        assert_eq!(drawn(&t, 80, 0)[0], "run  loss");
        // but not when the columns have a name of their own
        let t = table(
            &[&["predicted", "cat"], &["actual", ""]],
            &[&["cat", "2"]],
            1,
        );
        assert_eq!(drawn(&t, 80, 0)[..2], ["predicted  cat", "actual"]);
    }

    #[test]
    fn spans_cover_their_cells() {
        let mut t = table(
            &[&["", "", "loss"], &["", "", "mean", "std"]],
            &[&["train", "en", "0.10", "0.20"], &["fr", "0.30", "0.40"]],
            2,
        );
        t.rows[0][2].colspan = 2;
        t.rows[2][0].rowspan = 2;
        t.rows[3][0].head = true;
        t.rows[3][1].head = false;
        assert_eq!(
            drawn(&t, 80, 0),
            [
                "              loss",
                "           mean   std",
                "─────────────────────",
                "train  en  0.10  0.20",
                "       fr  0.30  0.40",
            ]
        );
    }

    #[test]
    fn spans_do_not_fill_the_memory() {
        let cell = Cell {
            colspan: 1000,
            rowspan: 1000,
            ..Cell::default()
        };
        let t = Table {
            rows: vec![vec![cell; 50]; 1000],
            ..Table::default()
        };
        assert!(Grid::new(&t).columns <= 4000);
    }

    #[test]
    fn wide_tables_lose_the_middle() {
        let names: Vec<String> = (0..20).map(|i| format!("f{i:02}")).collect();
        let head: Vec<&str> = std::iter::once("")
            .chain(names.iter().map(|s| s.as_str()))
            .collect();
        let row: Vec<&str> = std::iter::once("0").chain([" 1.0"; 20]).collect();
        let t = table(&[&head], &[&row], 1);
        let lines = drawn(&t, 40, 0);
        assert_eq!(lines[0], "    f00   f01   f02  …   f17   f18   f19");
        assert_eq!(lines[0].chars().count(), 40);
        assert_eq!(lines[3], "1 row × 20 columns · <leader>jo shows everything");
    }

    #[test]
    fn long_text_is_shortened_before_columns_go() {
        let long = "word ".repeat(20);
        let t = table(&[&["text", "n"]], &[&[&long, "1"]], 0);
        let lines = drawn(&t, 40, 0);
        assert!(
            lines[2].contains('…') && lines[2].ends_with("  1"),
            "{lines:?}"
        );
        assert!(lines.iter().all(|l| l.chars().count() <= 40));
        // one column wider than the window
        let t = table(&[&["text"]], &[&[&"x".repeat(100)]], 0);
        assert!(drawn(&t, 30, 0).iter().all(|l| l.chars().count() <= 30));
    }

    #[test]
    fn long_tables_lose_the_middle() {
        let rows: Vec<String> = (0..100).map(|i| i.to_string()).collect();
        let body: Vec<Vec<&str>> = rows.iter().map(|r| vec![r.as_str(), "1"]).collect();
        let body: Vec<&[&str]> = body.iter().map(|r| r.as_slice()).collect();
        let t = table(&[&["", "n"]], &body, 1);
        let (lines, hidden) = layout(&t, 80, 14);
        let lines: Vec<String> = lines.iter().map(line_text).collect();
        assert_eq!((lines.len(), hidden), (14, 90));
        assert_eq!(lines[6..9], [" 4  1", " …  …", "95  1"]);
        assert_eq!(
            lines[13],
            "100 rows × 1 column · <leader>jo shows everything"
        );
    }

    #[test]
    fn empty_and_odd_tables() {
        assert!(drawn(&Table::default(), 80, 0).is_empty());
        assert!(drawn(&table(&[&[]], &[], 0), 80, 0).is_empty());
        // rows of different length
        let t = table(&[&["a", "b", "c"]], &[&["1"], &["1", "2", "3"]], 0);
        assert_eq!(drawn(&t, 80, 0).len(), 4);
        assert_eq!(drawn(&t, 1, 0).len(), 5);
    }
}

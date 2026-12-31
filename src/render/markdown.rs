//! Markdown outputs (`display(Markdown(...))`) → styled lines.

use super::latex;
use super::table::{self, Align, Cell, Table};
use super::{BOLD, CODE, ITALIC, LINK, Line, OUTPUT, TABLE_RULE};

const BULLET: &str = "UraynusMdBullet";
const MATH: &str = "UraynusMdMath";

pub fn lines(md: &str, width: usize) -> Vec<Line> {
    let source: Vec<&str> = md.trim_end().lines().collect();
    let mut out: Vec<Line> = Vec::new();
    let mut i = 0;
    while i < source.len() {
        let line = source[i].trim_end();
        let t = line.trim_start();
        i += 1;
        if let Some(fence) = ["```", "~~~", "$$"].iter().find(|f| t.starts_with(**f)) {
            let rest = &source[i..];
            // "$$ x $$" on one line is inline maths
            if *fence == "$$" && t.len() > 2 && t.ends_with("$$") {
                out.extend(latex::to_unicode(t).lines().map(|l| vec![span(l, MATH)]));
                continue;
            }
            let end = rest.iter().position(|l| l.trim_start().starts_with(fence));
            let end = end.unwrap_or(rest.len());
            if *fence == "$$" {
                let math = latex::to_unicode(&rest[..end].join("\n"));
                out.extend(math.lines().map(|l| vec![span(l, MATH)]));
            } else {
                out.extend(
                    rest[..end]
                        .iter()
                        .map(|l| vec![span(&format!("  {l}"), CODE)]),
                );
            }
            i += end + 1;
            continue;
        }
        if let Some(aligns) = source.get(i).and_then(|next| alignment_row(line, next)) {
            let rows = source[i + 1..]
                .iter()
                .take_while(|l| l.contains('|'))
                .count();
            let body = &source[i + 1..i + 1 + rows];
            i += 1 + rows;
            let mut table = Table {
                head_rows: 1,
                ..Table::default()
            };
            for l in std::iter::once(&line).chain(body) {
                let cells = row_cells(l).into_iter().enumerate().map(|(c, text)| Cell {
                    text: inline(text),
                    align: aligns.get(c).copied().flatten(),
                    ..Cell::default()
                });
                table.rows.push(cells.take(aligns.len()).collect());
            }
            out.extend(table::layout(&table, width, 0).0);
            continue;
        }
        let hashes = t.chars().take_while(|c| *c == '#').count();
        if (1..=6).contains(&hashes) && t[hashes..].starts_with(' ') {
            let hl = format!("UraynusMdH{hashes}");
            let mut title = inline(t[hashes..].trim());
            for chunk in &mut title {
                if chunk.1 == OUTPUT || chunk.1 == BOLD {
                    chunk.1 = hl.clone();
                }
            }
            out.push(title);
            continue;
        }
        if matches!(t, "---" | "***" | "___") {
            out.push(vec![span(&"─".repeat(40.min(width)), TABLE_RULE)]);
            continue;
        }
        let indent = &line[..line.len() - t.len()];
        let bullet = ["- ", "* ", "+ "].iter().find_map(|b| t.strip_prefix(b));
        let number = t
            .find(". ")
            .filter(|n| *n > 0 && t[..*n].bytes().all(|b| b.is_ascii_digit()));
        let (mark, rest) = if let Some(rest) = bullet {
            ("• ", rest)
        } else if let Some(rest) = t.strip_prefix("> ") {
            ("▍ ", rest)
        } else if let Some(n) = number {
            t.split_at(n + 2)
        } else {
            ("", t)
        };
        let mut chunks = Line::new();
        if !(indent.is_empty() && mark.is_empty()) {
            chunks.push(span(&format!("{indent}{mark}"), BULLET));
        }
        chunks.extend(inline(rest));
        out.push(chunks);
    }
    out
}

fn span(text: &str, hl: &str) -> (String, String) {
    (text.into(), hl.into())
}

fn row_cells(line: &str) -> Vec<&str> {
    let line = line.trim();
    let line = line.strip_prefix('|').unwrap_or(line);
    let line = line.strip_suffix('|').unwrap_or(line);
    line.split('|').map(str::trim).collect()
}

/// `|:--|--:|` under a line with as many cells makes a table.
fn alignment_row(head: &str, line: &str) -> Option<Vec<Option<Align>>> {
    if !head.contains('|') || !line.contains('-') {
        return None;
    }
    let aligns: Option<Vec<Option<Align>>> = row_cells(line)
        .iter()
        .map(|c| {
            let dashes = c.trim_matches(':');
            if dashes.is_empty() || dashes.bytes().any(|b| b != b'-') {
                return None;
            }
            Some(match (c.starts_with(':'), c.ends_with(':')) {
                (true, true) => Some(Align::Center),
                (false, true) => Some(Align::Right),
                (true, false) => Some(Align::Left),
                (false, false) => None,
            })
        })
        .collect();
    aligns.filter(|a| a.len() == row_cells(head).len())
}

/// **bold**, *italic*, `code`, $maths$, [link](url)
fn inline(s: &str) -> Line {
    let mut out = Line::new();
    let mut plain = String::new();
    let mut rest = s;
    while let Some(c) = rest.chars().next() {
        let after_word = plain.ends_with(char::is_alphanumeric);
        // text between a mark and the same mark further on, if there is any
        let between = |mark: &str| {
            let inner = rest.strip_prefix(mark)?;
            let end = inner.find(mark).filter(|e| *e > 0)?;
            let spaced = inner.starts_with(' ') || inner[..end].ends_with(' ');
            (!spaced || mark == "`").then(|| (&inner[..end], end + 2 * mark.len()))
        };
        let found = match c {
            '`' => between("`").map(|(t, n)| (t.to_string(), CODE, n)),
            '$' => between("$").map(|(t, n)| (latex::to_unicode(t), MATH, n)),
            '*' | '_' if c == '*' || !after_word => {
                let double = if c == '*' { "**" } else { "__" };
                between(double)
                    .map(|(t, n)| (t.to_string(), BOLD, n))
                    .or_else(|| between(&double[1..]).map(|(t, n)| (t.to_string(), ITALIC, n)))
            }
            '[' => rest.find("](").and_then(|close| {
                let end = rest[close..].find(')')?;
                Some((rest[1..close].to_string(), LINK, close + end + 1))
            }),
            '\\' if rest[1..].starts_with(|c: char| c.is_ascii_punctuation()) => {
                plain.push_str(&rest[1..2]);
                rest = &rest[2..];
                continue;
            }
            _ => None,
        };
        match found {
            Some((text, hl, n)) => {
                if !plain.is_empty() {
                    out.push((std::mem::take(&mut plain), OUTPUT.into()));
                }
                out.push((text, hl.into()));
                rest = &rest[n..];
            }
            None => {
                plain.push(c);
                rest = &rest[c.len_utf8()..];
            }
        }
    }
    if !plain.is_empty() || out.is_empty() {
        out.push((plain, OUTPUT.into()));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::super::text::line_text;
    use super::*;

    #[test]
    fn styles() {
        let l = lines("# Title\n- **bold** and `code` [link](http://x)\n", 80);
        assert_eq!(l[0], [span("Title", "UraynusMdH1")]);
        assert_eq!(
            l[1],
            [
                span("• ", BULLET),
                span("bold", BOLD),
                span(" and ", OUTPUT),
                span("code", CODE),
                span(" ", OUTPUT),
                span("link", LINK)
            ]
        );
        assert_eq!(
            inline("*it* snake_case_name 2 * 3 * 4 \\*x\\* é$x^2$"),
            [
                span("it", ITALIC),
                span(" snake_case_name 2 * 3 * 4 *x* é", OUTPUT),
                span("x²", MATH)
            ]
        );
    }

    #[test]
    fn blocks() {
        let md = "| run | loss |\n|:--|--:|\n| base | **1.9** |\n\n1. one\n\n```py\nx = 1\n```\n$$\n\\alpha\n$$\n> q\n---";
        let l: Vec<String> = lines(md, 20).iter().map(line_text).collect();
        assert_eq!(
            l,
            [
                "run   loss",
                "──────────",
                "base   1.9",
                "",
                "1. one",
                "",
                "  x = 1",
                "α",
                "▍ q",
                "────────────────────"
            ]
        );
    }
}

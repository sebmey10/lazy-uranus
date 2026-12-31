//! LaTeX maths → Unicode text to read, not to be exact. In a line of text it stays one line:
//! "\frac{\alpha^2}{n}" → "α²/n". On its own it is set in two dimensions: fractions are
//! stacked, sums have their limits above and below, matrices have rows.

use unicode_width::UnicodeWidthStr;

/// Maths inside a sentence, with or without its `$` signs.
pub fn inline(source: &str) -> String {
    flat(&parse(source))
}

/// Maths on its own lines.
pub fn display(source: &str) -> Vec<String> {
    let mut out = Vec::new();
    for line in parse(source).split(|n| matches!(n, Node::Break)) {
        let block = stacked(line);
        out.extend(block.lines.iter().map(|l| l.trim_end().to_string()));
    }
    // what is empty at the ends comes from the way it is written
    let filled = |l: &String| !l.is_empty();
    let start = out.iter().position(filled).unwrap_or(out.len());
    let end = out.iter().rposition(filled).map_or(start, |i| i + 1);
    out[start..end].to_vec()
}

fn parse(source: &str) -> Vec<Node> {
    let mut inner = source.trim();
    for (open, close) in [("$$", "$$"), ("$", "$"), ("\\[", "\\]"), ("\\(", "\\)")] {
        let without = inner.strip_prefix(open).map(|s| s.strip_suffix(close));
        if let Some(Some(s)) = without {
            inner = s;
            break;
        }
    }
    let mut p = Parser {
        chars: inner.chars().collect(),
        at: 0,
        depth: 0,
    };
    p.nodes(&End::Never)
}

// ───────────────────────────── reading ─────────────────────────────

#[derive(Debug)]
enum Node {
    Text(String),
    /// "=", "≤": has space around it
    Relation(String),
    /// "log", "max": has space around it, but not before a bracket
    Function(String),
    /// "∑", "∏", "∫"
    Sum(String),
    Group(Vec<Node>),
    Fraction(Vec<Node>, Vec<Node>),
    Root(String, Vec<Node>),
    Accent(Vec<Node>, char),
    /// base, below, above
    Script(Box<Node>, Option<Vec<Node>>, Option<Vec<Node>>),
    /// \left( … \right)
    Fence(String, Vec<Node>, String),
    Grid(Grid),
    Break,
}

#[derive(Debug)]
struct Grid {
    rows: Vec<Vec<Vec<Node>>>,
    open: &'static str,
    close: &'static str,
    align: fn(usize) -> Align,
    /// blanks between columns
    gap: usize,
}

#[derive(Debug, Clone, Copy)]
enum Align {
    Left,
    Center,
    Right,
}

/// Where a list of nodes stops.
enum End {
    Never,
    Char(char),
    Right,
    /// the next cell or row of a grid, or its \end
    Cell,
}

/// Deeper than any maths goes: a file full of `{` must not overflow the stack.
const DEEPEST: usize = 50;

struct Parser {
    chars: Vec<char>,
    at: usize,
    depth: usize,
}

impl Parser {
    fn peek(&self) -> Option<char> {
        self.chars.get(self.at).copied()
    }

    fn starts_with(&self, s: &str) -> bool {
        let rest = &self.chars[self.at.min(self.chars.len())..];
        let mut wanted = s.chars();
        rest.iter().zip(&mut wanted).all(|(a, b)| *a == b) && wanted.next().is_none()
    }

    fn skip_blanks(&mut self) {
        while self.peek().is_some_and(char::is_whitespace) {
            self.at += 1;
        }
    }

    /// Everything up to `end`, which is only skipped if it is a character or `\right`.
    fn nodes(&mut self, end: &End) -> Vec<Node> {
        let mut out: Vec<Node> = Vec::new();
        while let Some(c) = self.peek() {
            match end {
                End::Char(e) if c == *e => {
                    self.at += 1;
                    break;
                }
                End::Right if self.starts_with("\\right") && !self.starts_with("\\rightarrow") => {
                    self.at += 6;
                    break;
                }
                End::Cell if c == '&' || self.starts_with("\\\\") || self.starts_with("\\end") => {
                    break;
                }
                _ => {}
            }
            if c == '^' || c == '_' {
                self.at += 1;
                let script = self.argument();
                let base = out.pop();
                let (base, below, above) = match base {
                    Some(Node::Script(base, below, above)) => (base, below, above),
                    // "\log p_i": the script belongs to the last character
                    Some(Node::Text(mut t)) if t.chars().count() > 1 => {
                        let last = t.pop().unwrap_or(' ');
                        out.push(Node::Text(t));
                        (Box::new(Node::Text(last.into())), None, None)
                    }
                    Some(base) => (Box::new(base), None, None),
                    None => (Box::new(Node::Text(String::new())), None, None),
                };
                out.push(match c {
                    '^' => Node::Script(base, below, Some(script)),
                    _ => Node::Script(base, Some(script), above),
                });
                continue;
            }
            self.at += 1;
            self.one(c, &mut out);
        }
        out
    }

    fn one(&mut self, c: char, out: &mut Vec<Node>) {
        if self.depth == DEEPEST {
            return;
        }
        self.depth += 1;
        match c {
            '{' => {
                let inner = self.nodes(&End::Char('}'));
                out.push(Node::Group(inner));
            }
            '}' => {}
            '&' => text(out, "  "),
            '~' => text(out, " "),
            '%' => {
                while self.peek().is_some_and(|c| c != '\n') {
                    self.at += 1;
                }
            }
            '=' | '<' | '>' => out.push(Node::Relation(c.into())),
            '\'' => text(out, "′"),
            '\\' => self.command(out),
            c if c.is_whitespace() => text(out, " "),
            c => text(out, c.encode_utf8(&mut [0; 4])),
        }
        self.depth -= 1;
    }

    /// The argument of a command: a {group} or a single token.
    fn argument(&mut self) -> Vec<Node> {
        self.skip_blanks();
        let mut out = Vec::new();
        if let Some(c) = self.peek() {
            self.at += 1;
            self.one(c, &mut out);
        }
        match out.pop() {
            Some(Node::Group(inner)) if out.is_empty() => inner,
            Some(last) => {
                out.push(last);
                out
            }
            None => out,
        }
    }

    /// An argument that isn't maths: "\text{ if }".
    fn words(&mut self) -> String {
        self.skip_blanks();
        if self.peek() != Some('{') {
            return flat(&self.argument());
        }
        let mut depth = 0;
        let mut out = String::new();
        while let Some(c) = self.peek() {
            self.at += 1;
            match c {
                '{' => depth += 1,
                '}' => depth -= 1,
                '\\' | '$' => {} // "50\%"
                c if c == '~' || c.is_whitespace() => out.push(' '),
                c => out.push(c),
            }
            if depth == 0 {
                break;
            }
        }
        out
    }

    fn option(&mut self) -> Option<Vec<Node>> {
        self.skip_blanks();
        if self.peek() != Some('[') {
            return None;
        }
        self.at += 1;
        Some(self.nodes(&End::Char(']')))
    }

    fn name(&mut self) -> String {
        let start = self.at;
        while self.peek().is_some_and(|c| c.is_ascii_alphabetic()) {
            self.at += 1;
        }
        self.chars[start..self.at].iter().collect()
    }

    fn command(&mut self, out: &mut Vec<Node>) {
        let name = self.name();
        if name.is_empty() {
            let c = self.peek();
            self.at += 1;
            match c {
                Some('\\') => {
                    if self.peek() == Some('[') {
                        self.option(); // \\[4pt]
                    }
                    out.push(Node::Break);
                }
                Some(c) if ",;:>".contains(c) || c.is_whitespace() => text(out, " "),
                Some('!') | None => {}
                Some('|') => text(out, "‖"),
                Some(c) => text(out, c.encode_utf8(&mut [0; 4])),
            }
            return;
        }
        match name.as_str() {
            "frac" | "dfrac" | "tfrac" | "cfrac" => {
                let (over, under) = (self.argument(), self.argument());
                out.push(Node::Fraction(over, under));
            }
            "binom" => {
                let (over, under) = (self.argument(), self.argument());
                let rows = vec![vec![over], vec![under]];
                out.push(grid("pmatrix", rows));
            }
            "sqrt" => {
                let degree = self.option().map(|d| script(&flat(&d), '^', SUPERSCRIPTS));
                out.push(Node::Root(degree.unwrap_or_default(), self.argument()));
            }
            "begin" => self.environment(out),
            "end" | "label" | "tag" | "hspace" | "vspace" | "phantom" | "color" => {
                self.words();
            }
            "left" => {
                let open = self.bracket();
                let inner = self.nodes(&End::Right);
                let close = self.bracket();
                out.push(Node::Fence(open, inner, close));
            }
            "right" | "displaystyle" | "textstyle" | "scriptstyle" | "limits" | "nolimits"
            | "nonumber" | "notag" | "big" | "Big" | "bigg" | "Bigg" | "bigl" | "bigr" | "Bigl"
            | "Bigr" | "biggl" | "biggr" | "bf" | "rm" | "it" | "cal" | "middle" | "centering" => {}
            "quad" | "qquad" => text(out, "   "),
            "text" | "textrm" | "textbf" | "textit" | "texttt" | "textsf" | "mbox" => {
                out.push(Node::Text(self.words()));
            }
            "operatorname" | "mathrm" | "DeclareMathOperator" => {
                if self.peek() == Some('*') {
                    self.at += 1;
                }
                let name = self.words();
                let is_word = name.chars().count() > 1;
                out.push(match is_word {
                    true => Node::Function(name.replace("arg max", "argmax")),
                    false => Node::Text(name),
                });
            }
            "mathbb" => {
                let letters = flat(&self.argument());
                let double = |c| DOUBLE.iter().find(|(from, _)| *from == c);
                let letters = letters.chars().map(|c| double(c).map_or(c, |(_, to)| *to));
                out.push(Node::Text(letters.collect()));
            }
            "not" => {
                let after = flat(&self.argument());
                let mut chars = after.chars();
                let first: String = chars.next().into_iter().collect();
                out.push(Node::Relation(format!("{first}\u{338}{}", chars.as_str())));
            }
            "overset" | "stackrel" => {
                let (above, base) = (self.argument(), self.argument());
                out.push(Node::Script(
                    Box::new(Node::Sum(flat(&base))),
                    None,
                    Some(above),
                ));
            }
            "underset" => {
                let (below, base) = (self.argument(), self.argument());
                out.push(Node::Script(
                    Box::new(Node::Sum(flat(&base))),
                    Some(below),
                    None,
                ));
            }
            "underbrace" | "overbrace" => {
                let inner = self.argument();
                out.push(Node::Group(inner));
            }
            _ => {
                if let Some((_, accent)) = ACCENTS.iter().find(|(n, _)| *n == name) {
                    let inner = self.argument();
                    out.push(Node::Accent(inner, *accent));
                } else if let Some((_, s)) = SUMS.iter().find(|(n, _)| *n == name) {
                    out.push(Node::Sum(s.to_string()));
                } else if let Some((_, s)) = RELATIONS.iter().find(|(n, _)| *n == name) {
                    out.push(Node::Relation(s.to_string()));
                } else if let Some((_, s)) = SYMBOLS.iter().find(|(n, _)| *n == name) {
                    out.push(Node::Text(s.to_string()));
                } else if self.peek() == Some('{') {
                    // \mathbf{x}, \mathcal{L}, …: what is in them
                    let inner = self.argument();
                    out.push(Node::Group(inner));
                } else {
                    // \log, \sin and what nobody knows
                    out.push(Node::Function(name));
                }
            }
        }
    }

    /// What follows \left or \right.
    fn bracket(&mut self) -> String {
        self.skip_blanks();
        let c = self.peek();
        self.at += 1;
        match c {
            Some('.') | None => String::new(),
            Some('\\') => {
                let mut out = Vec::new();
                self.one('\\', &mut out);
                flat(&out)
            }
            Some(c) => c.into(),
        }
    }

    fn environment(&mut self, out: &mut Vec<Node>) {
        let name = self.words();
        let name = name.trim_end_matches('*');
        if name == "array" {
            self.option();
            self.words(); // {cc|c}
        }
        let mut rows = vec![vec![]];
        loop {
            let cell = self.nodes(&End::Cell);
            if let Some(row) = rows.last_mut() {
                row.push(cell);
            }
            if self.peek() == Some('&') {
                self.at += 1;
            } else if self.starts_with("\\\\") {
                self.at += 2;
                if self.peek() == Some('[') {
                    self.option();
                }
                rows.push(vec![]);
            } else {
                break; // \end or the end
            }
        }
        if self.starts_with("\\end") {
            self.at += 4;
            self.words();
        }
        rows.retain(|r| r.iter().any(|c| !flat(c).trim().is_empty()));
        out.push(grid(name, rows));
    }
}

fn grid(name: &str, rows: Vec<Vec<Vec<Node>>>) -> Node {
    let (open, close) = match name {
        "pmatrix" => ("(", ")"),
        "bmatrix" => ("[", "]"),
        "Bmatrix" => ("{", "}"),
        "vmatrix" => ("|", "|"),
        "Vmatrix" => ("‖", "‖"),
        "cases" => ("{", ""),
        _ => ("", ""),
    };
    let equations = matches!(name, "aligned" | "align" | "split" | "alignat" | "eqnarray");
    let align: fn(usize) -> Align = match name {
        _ if equations => |column| [Align::Right, Align::Left][column % 2],
        "cases" => |_| Align::Left,
        _ => |_| Align::Center,
    };
    Node::Grid(Grid {
        rows,
        open,
        close,
        align,
        gap: if equations { 1 } else { 2 },
    })
}

/// Add text to the text before it.
fn text(out: &mut Vec<Node>, s: &str) {
    match out.last_mut() {
        Some(Node::Text(t)) => t.push_str(s),
        _ => out.push(Node::Text(s.into())),
    }
}

// ───────────────────────────── on one line ─────────────────────────────

/// Space that isn't needed at the ends, next to other space or inside brackets.
const SPACE: char = '\u{1}';
/// The same, but also not in front of a bracket.
const THIN: char = '\u{2}';

fn flat(nodes: &[Node]) -> String {
    let mut raw = String::new();
    nodes.iter().for_each(|n| write(n, &mut raw));
    spaced(&raw).trim().to_string()
}

/// Small print, like the limits of a sum: "i=1".
fn tight(nodes: &[Node]) -> String {
    let words = flat(nodes);
    let mut out = String::new();
    for word in words.split(' ') {
        let letters = |c: Option<char>| c.is_some_and(char::is_alphanumeric);
        if letters(out.chars().next_back()) && letters(word.chars().next()) {
            out.push(' ');
        }
        out.push_str(word);
    }
    out
}

/// Turn the space marks into blanks where they are needed.
fn spaced(raw: &str) -> String {
    let mut out = String::new();
    let mut wanted = None;
    for c in raw.chars() {
        if c == ' ' || c == SPACE || c == THIN {
            wanted = Some(match wanted {
                Some(' ' | SPACE) => ' ',
                _ => c,
            });
            continue;
        }
        if let Some(space) = wanted.take() {
            // "-log x": a minus in front of everything isn't one between two things
            let minus = out.strip_suffix('-').is_some_and(|s| {
                let before = s.trim_end().chars().next_back();
                before.is_none_or(|b| "=<>≤≥≈∼∝→([{,;".contains(b))
            });
            let needless = space != ' ' && (")]},;.".contains(c) || out.is_empty() || minus)
                || space != ' ' && out.ends_with(['(', '[', '{'])
                || space == THIN && "([{⟨".contains(c);
            if !needless {
                out.push(' ');
            }
        }
        out.push(c);
    }
    if wanted == Some(' ') {
        out.push(' ');
    }
    out
}

fn write(node: &Node, out: &mut String) {
    match node {
        Node::Text(t) => out.push_str(t),
        Node::Relation(t) | Node::Sum(t) => out.push_str(&format!("{SPACE}{t}{SPACE}")),
        Node::Function(t) => out.push_str(&format!("{SPACE}{t}{THIN}")),
        Node::Group(inner) => inner.iter().for_each(|n| write(n, out)),
        Node::Fraction(over, under) => {
            out.push_str(&format!(
                "{}/{}",
                grouped(&flat(over)),
                grouped(&flat(under))
            ));
        }
        Node::Root(degree, inner) => {
            out.push_str(&format!("{degree}√{}", grouped(&flat(inner))));
        }
        Node::Accent(inner, accent) => {
            let inner = flat(inner);
            out.push_str(&inner);
            // over a longer text it would sit on the last letter
            if inner.chars().count() == 1 {
                out.push(*accent);
            }
        }
        Node::Script(base, below, above) => {
            let mut text = String::new();
            write(base, &mut text);
            let after = text
                .chars()
                .next_back()
                .filter(|c| [SPACE, THIN].contains(c));
            out.push_str(text.trim_end_matches([SPACE, THIN]));
            if let Some(below) = below {
                out.push_str(&script(&tight(below), '_', SUBSCRIPTS));
            }
            if let Some(above) = above {
                out.push_str(&script(&tight(above), '^', SUPERSCRIPTS));
            }
            out.extend(after);
        }
        Node::Fence(open, inner, close) => {
            out.push_str(open);
            out.push_str(&flat(inner));
            out.push_str(close);
        }
        Node::Grid(g) => {
            let row = |r: &Vec<Vec<Node>>| {
                let cells: Vec<String> = r.iter().map(|c| flat(c)).collect();
                cells.join(" ").trim().to_string()
            };
            let rows: Vec<String> = g.rows.iter().map(row).collect();
            out.extend([g.open, &rows.join("; "), g.close]);
        }
        Node::Break => out.push(' '),
    }
}

/// Brackets around anything with more than one term.
fn grouped(s: &str) -> String {
    let mut depth = 0;
    let terms = s.chars().any(|c| {
        depth += (c == '(') as i32 - (c == ')') as i32;
        depth == 0 && " +-−/·×=".contains(c)
    });
    if terms {
        format!("({s})")
    } else {
        s.to_string()
    }
}

// ───────────────────────────── in two dimensions ─────────────────────────────

/// Lines of the same width; `base` is the one that is level with the text around it.
struct Block {
    lines: Vec<String>,
    base: usize,
}

impl Block {
    fn text(s: String) -> Self {
        Block {
            lines: vec![s],
            base: 0,
        }
    }

    fn width(&self) -> usize {
        self.lines[0].width()
    }

    /// Put another one to the right of it.
    fn push(&mut self, other: Block) {
        let above = self.base.max(other.base);
        let below = (self.lines.len() - self.base).max(other.lines.len() - other.base);
        let line = |b: &Block, i: usize| {
            let at = (i + b.base).checked_sub(above);
            let line = at.and_then(|i| b.lines.get(i).cloned());
            line.unwrap_or_else(|| " ".repeat(b.width()))
        };
        self.lines = (0..above + below)
            .map(|i| line(self, i) + &line(&other, i))
            .collect();
        self.base = above;
    }

    /// Other lines above and below, all of them centred.
    fn between(self, above: Option<String>, below: Option<String>) -> Self {
        let base = self.base + above.is_some() as usize;
        let lines: Vec<String> = above.into_iter().chain(self.lines).chain(below).collect();
        let width = lines.iter().map(|l| l.width()).max().unwrap_or(0);
        Block {
            lines: lines.iter().map(|l| pad(l, width, Align::Center)).collect(),
            base,
        }
    }
}

fn pad(s: &str, width: usize, align: Align) -> String {
    let room = width.saturating_sub(s.width());
    let left = match align {
        Align::Left => 0,
        Align::Center => room / 2,
        Align::Right => room,
    };
    format!("{}{s}{}", " ".repeat(left), " ".repeat(room - left))
}

fn stacked(nodes: &[Node]) -> Block {
    stack(nodes).0
}

/// Also tells whether a part of it takes more than one line.
fn stack(nodes: &[Node]) -> (Block, bool) {
    let mut has_tall = false;
    let mut out = Block::text(String::new());
    let mut raw = String::new(); // text not added yet
    for node in nodes {
        if let Some(block) = tall(node) {
            has_tall = true;
            // space at the ends counts here: there is something next to it
            let before = spaced(&format!("{raw}{SPACE}x"));
            let mut before = before.strip_suffix('x').unwrap_or("").to_string();
            if before.ends_with('-') && block.lines[block.base].starts_with('─') {
                before.push(' '); // else the minus looks like a part of the line
            }
            raw.clear();
            if out.width() == 0 {
                before = before.trim_start().into();
            }
            if out.width() + before.trim().width() > 0 || before.len() > 1 {
                out.push(Block::text(before));
            }
            out.push(block);
            raw.push(SPACE);
        } else {
            write(node, &mut raw);
        }
    }
    let mut rest = spaced(&raw);
    if out.width() == 0 {
        rest = rest.trim_start().into();
    }
    // a blank between a tall part and what follows
    let gap = raw.starts_with(SPACE) && !rest.is_empty() && !rest.starts_with([' ', ',', '.', ')']);
    out.push(Block::text(if gap { format!(" {rest}") } else { rest }));
    (out, has_tall)
}

/// A part that takes more than one line, or None.
fn tall(node: &Node) -> Option<Block> {
    match node {
        Node::Group(inner) => {
            let (block, has_tall) = stack(inner);
            has_tall.then_some(block)
        }
        Node::Fraction(over, under) => {
            let (over, under) = (flat(over), flat(under));
            let line = "─".repeat(over.width().max(under.width()) + 2);
            Some(Block::text(line).between(Some(over), Some(under)))
        }
        Node::Script(base, below, above) => {
            let (below, above) = (below.as_deref().map(tight), above.as_deref().map(tight));
            let limits = match &**base {
                Node::Sum(_) => true,
                Node::Function(f) => LIMITS.contains(&f.as_str()),
                _ => false,
            };
            if limits {
                let base = flat(std::slice::from_ref(base));
                return Some(Block::text(base).between(above, below));
            }
            // next to the corners of something tall
            let mut base = tall(base)?;
            let below = below.map(|s| script(&s, '_', SUBSCRIPTS));
            let above = above.map(|s| script(&s, '^', SUPERSCRIPTS));
            let width = [&below, &above].map(|s| s.as_ref().map_or(0, |s| s.width()));
            let width = width[0].max(width[1]);
            let last = base.lines.len() - 1;
            for (i, line) in base.lines.iter_mut().enumerate() {
                let script = match i {
                    0 => above.as_deref(),
                    i if i == last => below.as_deref(),
                    _ => None,
                };
                line.push_str(&pad(script.unwrap_or(""), width, Align::Left));
            }
            Some(base)
        }
        Node::Fence(open, inner, close) => {
            let inner = stacked(inner);
            (inner.lines.len() > 1).then(|| fenced(open, inner, close))
        }
        Node::Grid(g) => {
            let cells: Vec<Vec<String>> = g
                .rows
                .iter()
                .map(|r| r.iter().map(|c| flat(c)).collect())
                .collect();
            let columns = cells.iter().map(Vec::len).max()?;
            let width = |c: usize| {
                cells
                    .iter()
                    .filter_map(|r| r.get(c))
                    .map(|s| s.width())
                    .max()
            };
            let widths: Vec<usize> = (0..columns).map(|c| width(c).unwrap_or(0)).collect();
            let line = |row: &Vec<String>| {
                let cell = |c: usize| {
                    let text = row.get(c).map_or("", String::as_str);
                    pad(text, widths[c], (g.align)(c))
                };
                let row: Vec<String> = (0..columns).map(cell).collect();
                row.join(&" ".repeat(g.gap))
            };
            let lines: Vec<String> = cells.iter().map(line).collect();
            let base = (lines.len() - 1) / 2;
            Some(fenced(g.open, Block { lines, base }, g.close))
        }
        _ => None,
    }
}

/// Brackets as high as what is in them.
fn fenced(open: &str, inner: Block, close: &str) -> Block {
    let height = inner.lines.len();
    let side = |bracket: &str| {
        let one = || vec![bracket.to_string(); height];
        let Some((_, parts)) = TALL.iter().find(|(b, _)| *b == bracket) else {
            return one();
        };
        let [top, middle, bottom, waist] = *parts;
        let part = |i: usize| match i {
            _ if height == 1 => bracket,
            0 => top,
            i if i == height - 1 => bottom,
            i if i == inner.base => waist,
            _ => middle,
        };
        (0..height).map(|i| part(i).to_string()).collect()
    };
    let gap = if height > 1 && !open.is_empty() {
        " "
    } else {
        ""
    };
    let end = if height > 1 && !close.is_empty() {
        " "
    } else {
        ""
    };
    let lines = inner.lines.iter().zip(side(open)).zip(side(close));
    Block {
        lines: lines
            .map(|((line, open), close)| format!("{open}{gap}{line}{end}{close}"))
            .collect(),
        base: inner.base,
    }
}

/// Bracket → its top, middle, bottom, and the part in the middle.
const TALL: &[(&str, [&str; 4])] = &[
    ("(", ["⎛", "⎜", "⎝", "⎜"]),
    (")", ["⎞", "⎟", "⎠", "⎟"]),
    ("[", ["⎡", "⎢", "⎣", "⎢"]),
    ("]", ["⎤", "⎥", "⎦", "⎥"]),
    ("{", ["⎧", "⎪", "⎩", "⎨"]),
    ("}", ["⎫", "⎪", "⎭", "⎬"]),
    ("|", ["│", "│", "│", "│"]),
    ("‖", ["║", "║", "║", "║"]),
];

/// Functions with what is written under them.
const LIMITS: &[&str] = &["max", "min", "lim", "argmax", "argmin", "sup", "inf"];

type Script = (&'static str, &'static str);
const SUPERSCRIPTS: Script = (
    "0123456789+-−=(),abcdefghijklmnoprstuvwxyzTABDEGHIJKLMNOPRUVW′∗*",
    "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁻⁼⁽⁾,ᵃᵇᶜᵈᵉᶠᵍʰⁱʲᵏˡᵐⁿᵒᵖʳˢᵗᵘᵛʷˣʸᶻᵀᴬᴮᴰᴱᴳᴴᴵᴶᴷᴸᴹᴺᴼᴾᴿᵁⱽᵂ′**",
);
const SUBSCRIPTS: Script = (
    "0123456789+-−=(),aehijklmnoprstuvxβγρφχ",
    "₀₁₂₃₄₅₆₇₈₉₊₋₋₌₍₎,ₐₑₕᵢⱼₖₗₘₙₒₚᵣₛₜᵤᵥₓᵦᵧᵨᵩᵪ",
);

/// "x^2" → "x²"; what Unicode has no small letters for stays "x^(2/3)".
fn script(s: &str, sign: char, (from, to): Script) -> String {
    let small: Option<String> = s
        .chars()
        .filter(|c| *c != ' ')
        .map(|c| {
            from.chars()
                .position(|f| f == c)
                .and_then(|i| to.chars().nth(i))
        })
        .collect();
    match small {
        Some(small) if !small.starts_with(',') => small,
        _ if s.chars().all(char::is_alphanumeric) || s.chars().count() == 1 => format!("{sign}{s}"),
        _ => format!("{sign}({s})"),
    }
}

const DOUBLE: &[(char, char)] = &[
    ('R', 'ℝ'),
    ('N', 'ℕ'),
    ('Z', 'ℤ'),
    ('Q', 'ℚ'),
    ('C', 'ℂ'),
    ('E', '𝔼'),
    ('P', 'ℙ'),
    ('1', '𝟙'),
];

#[rustfmt::skip]
const ACCENTS: &[(&str, char)] = &[
    ("hat", '\u{302}'), ("widehat", '\u{302}'), ("bar", '\u{304}'), ("overline", '\u{304}'),
    ("tilde", '\u{303}'), ("widetilde", '\u{303}'), ("vec", '\u{20d7}'), ("dot", '\u{307}'),
    ("ddot", '\u{308}'), ("underline", '\u{332}'),
];

#[rustfmt::skip]
const SUMS: &[(&str, &str)] = &[
    ("sum", "∑"), ("prod", "∏"), ("int", "∫"), ("iint", "∬"), ("oint", "∮"), ("bigcup", "⋃"),
    ("bigcap", "⋂"), ("bigoplus", "⨁"), ("bigotimes", "⨂"),
];

#[rustfmt::skip]
const RELATIONS: &[(&str, &str)] = &[
    ("leq", "≤"), ("le", "≤"), ("geq", "≥"), ("ge", "≥"), ("neq", "≠"), ("ne", "≠"), ("lt", "<"),
    ("gt", ">"), ("approx", "≈"), ("equiv", "≡"), ("sim", "∼"), ("simeq", "≃"), ("cong", "≅"),
    ("propto", "∝"), ("ll", "≪"), ("gg", "≫"), ("in", "∈"), ("notin", "∉"), ("ni", "∋"),
    ("subset", "⊂"), ("subseteq", "⊆"), ("supset", "⊃"), ("supseteq", "⊇"), ("to", "→"),
    ("rightarrow", "→"), ("longrightarrow", "⟶"), ("leftarrow", "←"), ("gets", "←"),
    ("leftrightarrow", "↔"), ("mapsto", "↦"), ("Rightarrow", "⇒"), ("Leftarrow", "⇐"),
    ("Leftrightarrow", "⇔"), ("iff", "⇔"), ("implies", "⇒"), ("mid", "|"), ("parallel", "∥"),
    ("coloneqq", "≔"), ("triangleq", "≜"), ("models", "⊨"), ("vdash", "⊢"),
];

#[rustfmt::skip]
const SYMBOLS: &[(&str, &str)] = &[
    ("alpha", "α"), ("beta", "β"), ("gamma", "γ"), ("delta", "δ"), ("epsilon", "ϵ"),
    ("varepsilon", "ε"), ("zeta", "ζ"), ("eta", "η"), ("theta", "θ"), ("vartheta", "ϑ"),
    ("iota", "ι"), ("kappa", "κ"), ("lambda", "λ"), ("mu", "μ"), ("nu", "ν"), ("xi", "ξ"),
    ("pi", "π"), ("rho", "ρ"), ("sigma", "σ"), ("tau", "τ"), ("upsilon", "υ"), ("phi", "ϕ"),
    ("varphi", "φ"), ("chi", "χ"), ("psi", "ψ"), ("omega", "ω"),
    ("Gamma", "Γ"), ("Delta", "Δ"), ("Theta", "Θ"), ("Lambda", "Λ"), ("Xi", "Ξ"),
    ("Pi", "Π"), ("Sigma", "Σ"), ("Phi", "Φ"), ("Psi", "Ψ"), ("Omega", "Ω"),
    ("partial", "∂"), ("nabla", "∇"), ("infty", "∞"), ("pm", "±"), ("mp", "∓"), ("times", " × "),
    ("cdot", " · "), ("div", " ÷ "), ("odot", " ⊙ "), ("otimes", " ⊗ "), ("oplus", " ⊕ "),
    ("circ", "∘"), ("ast", "∗"), ("star", "⋆"), ("bullet", "•"), ("cup", " ∪ "), ("cap", " ∩ "),
    ("setminus", " ∖ "), ("emptyset", "∅"), ("varnothing", "∅"), ("forall", "∀"), ("exists", "∃"),
    ("neg", "¬"), ("lnot", "¬"), ("land", " ∧ "), ("wedge", " ∧ "), ("lor", " ∨ "),
    ("vee", " ∨ "), ("top", "⊤"), ("bot", "⊥"), ("perp", " ⊥ "), ("uparrow", "↑"),
    ("downarrow", "↓"), ("ldots", "…"), ("cdots", "⋯"), ("dots", "…"), ("dotsc", "…"),
    ("vdots", "⋮"), ("ddots", "⋱"), ("langle", "⟨"), ("rangle", "⟩"), ("lVert", "‖"),
    ("rVert", "‖"), ("Vert", "‖"), ("vert", "|"), ("lvert", "|"), ("rvert", "|"), ("lbrace", "{"),
    ("rbrace", "}"), ("lbrack", "["), ("rbrack", "]"), ("ell", "ℓ"), ("hbar", "ℏ"),
    ("prime", "′"), ("lfloor", "⌊"), ("rfloor", "⌋"), ("lceil", "⌈"), ("rceil", "⌉"),
    ("Re", "ℜ"), ("Im", "ℑ"), ("aleph", "ℵ"), ("degree", "°"), ("checkmark", "✓"),
    ("backslash", "\\"), ("colon", ":"), ("therefore", "∴"), ("because", "∵"),
];

#[cfg(test)]
mod tests {
    use super::{display, inline};

    #[test]
    fn everyday_maths_reads_well() {
        for (source, text) in [
            (r"$\alpha^2 \cdot \sqrt{\beta}$", "α² · √β"),
            (r"x_{i,j}^{T}", "xᵢ,ⱼᵀ"),
            (r"$$\frac{1}{n}\sum_{i=1}^{n}x_i$$", "1/n ∑ᵢ₌₁ⁿ xᵢ"),
            (
                r"$\displaystyle \mathrm{softmax}(x_i)=\frac{e^{x_i}}{\sum_{j=1}^{n} e^{x_j}} \leq 1$",
                "softmax(xᵢ) = e^xᵢ/(∑ⱼ₌₁ⁿ e^xⱼ) ≤ 1",
            ),
            (r"\nabla_\theta \mathcal{L}(\theta)", "∇_θ L(θ)"),
            (r"\hat{y}\in\mathbb{R}^{d}", "y\u{302} ∈ ℝᵈ"),
            (
                r"\left[\begin{matrix}1 & 0\\0 & 1\end{matrix}\right]",
                "[1 0; 0 1]",
            ),
            (r"\log p \; \text{if} \ x", "log p if x"),
            (r"-\log(p)+\log\alpha", "-log(p)+ log α"),
            (
                r"d_{model}, W_{out}^{(1)}, x^{2/3}",
                "d_model, Wₒᵤₜ⁽¹⁾, x^(2/3)",
            ),
            (r"P(x \mid y) = 50\%", "P(x | y) = 50%"),
            (r"\", ""),
            ("{", ""),
            ("", ""),
            (r"\frac", "/"),
            (r"\begin{cases", "{"),
            ("a_", "a"),
            ("^2", "²"),
        ] {
            assert_eq!(inline(source), text, "{source}");
        }
    }

    /// It would take the engine down, and with it every kernel.
    #[test]
    fn depth_costs_neither_the_stack_nor_for_ever() {
        for (open, close) in [
            ("{", "}"),
            ("\\frac{", "}{b}"),
            ("\\hat ", ""),
            ("\\left(", "\\right)"),
            ("\\left\\left", ""),
            ("\\sqrt[", "]{b}"),
            ("\\begin{pmatrix}", "\\end{pmatrix}"),
            ("x^{", "}"),
        ] {
            for n in [40, 100_000] {
                let source = format!("$${}\\frac{{a}}{{b}}{}$$", open.repeat(n), close.repeat(n));
                display(&source);
                inline(&source);
            }
        }
    }

    #[test]
    fn maths_on_its_own_is_stacked() {
        for (source, lines) in [
            (r"$$a = b$$", "a = b"),
            (
                r"$$p_i = \frac{e^{z_i/T}}{\sum_j e^{z_j/T}}$$",
                "
       e^(zᵢ/T)
pᵢ = ─────────────
      ∑ⱼ e^(zⱼ/T)",
            ),
            (
                r"\mathcal{L} = -\frac{1}{N}\sum_{i=1}^{N} y_i \log(p_i)",
                "
       1   N
L = - ───  ∑  yᵢ log(pᵢ)
       N  i=1",
            ),
            (
                r"f(x) = \begin{cases} x & \text{if } x > 0 \\ 0 & \text{otherwise} \end{cases}",
                "
f(x) = ⎧ x  if x > 0
       ⎩ 0  otherwise",
            ),
            (
                r"\begin{aligned} a &= b + c \\ &= d \end{aligned}",
                "
a = b + c
  = d",
            ),
            (
                r"\begin{bmatrix} 1 & 2 \\ 3 & 4 \\ 5 & 6 \end{bmatrix}^T x",
                "
⎡ 1  2 ⎤ᵀ
⎢ 3  4 ⎥  x
⎣ 5  6 ⎦",
            ),
            (
                r"\text{softmax}\left(\frac{QK^T}{\sqrt{d_k}}\right)V",
                "
        ⎛  QKᵀ  ⎞
softmax ⎜ ───── ⎟ V
        ⎝  √dₖ  ⎠",
            ),
            (
                r"\int_{-\infty}^\infty p(x) \log\frac{p(x)}{q(x)} \, dx",
                "
∞            p(x)
∫  p(x) log ────── dx
-∞           q(x)",
            ),
            (r"a = 1 \\ b = 2", "a = 1\nb = 2"),
            (r"\\ \begin{matrix}", ""),
        ] {
            let lines = lines.trim_start_matches('\n');
            assert_eq!(display(source).join("\n"), lines, "{source}");
        }
    }
}

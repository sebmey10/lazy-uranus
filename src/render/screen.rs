//! What a terminal would show for text with cursor movement: `\r` and `\b` progress bars,
//! and the "one line up" codes nested tqdm bars use.
//!
//! The result is ordinary text again. When the cursor isn't at the end of it, the codes
//! that put it back are kept as a suffix, so the next streamed chunk overwrites the right
//! line.

use super::text::{Style, Token, tokens};
use std::collections::VecDeque;

/// How many lines up a program can still change.
const LIVE_ROWS: usize = 64;
/// How much text before the last colour code is replayed: colours are often set in steps.
const LOOK_BACK: usize = 4096;

type Row = Vec<(char, Style)>;

struct Screen {
    done: String,
    /// style in effect at the end of `done`
    written: Style,
    rows: VecDeque<Row>,
    row: usize,
    col: usize,
    style: Style,
}

/// Does the text move the cursor anywhere but forward?
fn moves_cursor(text: &str) -> bool {
    text.contains(['\r', '\x08'])
        || text.match_indices("\x1b[").any(|(i, _)| {
            let rest = &text.as_bytes()[i + 2..];
            let end = rest.iter().position(|b| (0x40..=0x7e).contains(b));
            end.is_some_and(|e| matches!(rest[e], b'A'..=b'G' | b'K'))
        })
}

/// Add streamed text to what a stream printed so far. Costs as much as the new text plus
/// the lines it can change, however long `shown` is.
pub fn append_stream(shown: &mut String, new: &str) {
    let live = live_part(shown);
    if !moves_cursor(new) && !moves_cursor(&shown[live..]) {
        shown.push_str(new);
        return;
    }
    let mut screen = Screen::new(style_before(shown, live));
    screen.write(&shown[live..]);
    screen.write(new);
    shown.truncate(live);
    shown.push_str(&screen.finish());
}

/// The text a terminal would show.
pub fn collapse(text: &str) -> String {
    let mut out = String::new();
    append_stream(&mut out, text);
    out
}

/// Where the last `LIVE_ROWS` lines start.
fn live_part(text: &str) -> usize {
    text.bytes()
        .enumerate()
        .rev()
        .filter(|(_, b)| *b == b'\n')
        .nth(LIVE_ROWS - 1)
        .map_or(0, |(i, _)| i + 1)
}

/// The colours in effect at `at`.
pub fn style_before(text: &str, at: usize) -> Style {
    let Some(last) = text[..at].rfind('\x1b') else {
        return Style::default();
    };
    let mut from = last.saturating_sub(LOOK_BACK);
    while !text.is_char_boundary(from) {
        from += 1;
    }
    let mut style = Style::default();
    for token in tokens(&text[from..at]) {
        if let Token::Csi(params, 'm') = token {
            style.apply(params);
        }
    }
    style
}

impl Screen {
    fn new(style: Style) -> Self {
        Screen {
            done: String::new(),
            written: style,
            rows: VecDeque::from([Row::new()]),
            row: 0,
            col: 0,
            style,
        }
    }

    fn write(&mut self, text: &str) {
        // "\r\n" is a plain line end
        let text = text.replace("\r\n", "\n");
        for token in tokens(&text) {
            match token {
                Token::Text(s) => s.chars().for_each(|c| self.put(c)),
                Token::Csi(params, 'm') => self.style.apply(params),
                Token::Csi(params, code) => self.control(params, code),
            }
        }
    }

    fn put(&mut self, c: char) {
        let line = &mut self.rows[self.row];
        match c {
            '\r' => self.col = 0,
            '\x08' => self.col = self.col.saturating_sub(1),
            '\n' => self.down(1, 0),
            _ => {
                while line.len() < self.col {
                    line.push((' ', Style::default()));
                }
                match line.get_mut(self.col) {
                    Some(cell) => *cell = (c, self.style),
                    None => line.push((c, self.style)),
                }
                self.col += 1;
            }
        }
    }

    fn down(&mut self, n: usize, col: usize) {
        self.col = col;
        for _ in 0..n {
            self.row += 1;
            if self.row == self.rows.len() {
                self.rows.push_back(Row::new());
            }
            if self.rows.len() > LIVE_ROWS {
                self.flush_row();
                self.done.push('\n');
                self.row -= 1;
            }
        }
    }

    fn control(&mut self, params: &str, code: char) {
        let n: usize = params.parse().unwrap_or(0);
        let step = n.clamp(1, 1000);
        match code {
            'A' | 'F' => {
                self.row = self.row.saturating_sub(step);
                if code == 'F' {
                    self.col = 0;
                }
            }
            'B' | 'E' => {
                let col = if code == 'E' { 0 } else { self.col };
                self.down(step.min(LIVE_ROWS), col);
            }
            'C' => self.col += step,
            'D' => self.col = self.col.saturating_sub(step),
            'G' => self.col = step - 1,
            'K' => {
                let line = &mut self.rows[self.row];
                match n {
                    0 => line.truncate(self.col),
                    1 => line
                        .iter_mut()
                        .take(self.col + 1)
                        .for_each(|cell| *cell = (' ', Style::default())),
                    _ => line.clear(),
                }
            }
            // whole-screen codes: an output has no screen to clear
            _ => {}
        }
    }

    fn flush_row(&mut self) {
        for (c, style) in self.rows.pop_front().unwrap_or_default() {
            self.write_style(style);
            self.done.push(c);
        }
    }

    fn write_style(&mut self, style: Style) {
        if style != self.written {
            self.done.push_str(&style.to_ansi());
            self.written = style;
        }
    }

    fn finish(mut self) -> String {
        let (up, col) = (self.rows.len() - 1 - self.row, self.col);
        let at_end = up == 0 && col == self.rows[self.row].len();
        while !self.rows.is_empty() {
            self.flush_row();
            if !self.rows.is_empty() {
                self.done.push('\n');
            }
        }
        self.write_style(self.style);
        if up > 0 {
            self.done.push_str(&format!("\x1b[{up}A"));
        }
        if !at_end {
            self.done.push('\r');
            if col > 0 {
                self.done.push_str(&format!("\x1b[{col}C"));
            }
        }
        self.done
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What is visible: no colours, no cursor suffix.
    fn seen(text: &str) -> String {
        super::super::text::plain(text)
    }

    #[test]
    fn progress_bars_overwrite_their_line() {
        assert_eq!(collapse("10%\r20%\r30%\ndone"), "30%\ndone");
        assert_eq!(collapse("abc\r"), "abc\r");
        assert_eq!(collapse("abc\rx"), "xbc\r\x1b[1C");
        assert_eq!(collapse("a\r\nb"), "a\nb");
        assert_eq!(collapse("|\x08/\x08-"), "-");
        assert_eq!(seen("long text\r\x1b[Kshort"), "short");
    }

    #[test]
    fn overwriting_keeps_colours_whole() {
        let t = collapse("\x1b[32m###\x1b[0m 1/2\r\x1b[32m##");
        assert_eq!(seen(&t), "### 1/2");
        assert_eq!(t, "\x1b[0;32m###\x1b[0m 1/2\x1b[0;32m\r\x1b[2C");
    }

    #[test]
    fn nested_bars_go_up_a_line() {
        // tqdm: the inner bar is drawn below the outer one, then the cursor goes back up
        let chunks = [
            "\router 0/2",
            "\n\rinner 1/9\x1b[A",
            "\n\rinner 9/9\x1b[A",
            "\router 1/2",
            "\router 2/2\n",
        ];
        let mut shown = String::new();
        for c in chunks {
            append_stream(&mut shown, c);
        }
        assert_eq!(seen(&shown), "outer 2/2\ninner 9/9");
        assert_eq!(seen(&chunks.concat()), "outer 2/2\ninner 9/9");
    }

    #[test]
    fn any_split_gives_the_same_text() {
        let text = "a\x1b[31mbc\rx\nsecond\x1b[1A\rfirst\nthird\x08!\n\x1b[2A\x1b[Kz\x1b[0m";
        let whole = collapse(text);
        for at in (0..text.len()).filter(|i| text.is_char_boundary(*i)) {
            // a code cut in two by the kernel's buffering can't be repaired here
            if text[..at]
                .rfind('\x1b')
                .is_some_and(|e| !text[e..at].chars().skip(2).any(|c| c.is_ascii_alphabetic()))
            {
                continue;
            }
            let mut shown = String::new();
            append_stream(&mut shown, &text[..at]);
            append_stream(&mut shown, &text[at..]);
            assert_eq!(shown, whole, "split at {at}");
        }
    }

    #[test]
    fn plain_text_is_only_appended() {
        let mut shown = "x\n".repeat(10);
        append_stream(&mut shown, "\x1b[31mred\n");
        assert!(shown.ends_with("x\n\x1b[31mred\n"));
    }
}

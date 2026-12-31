//! LaTeX maths → the closest Unicode text: "\frac{\alpha^2}{n}" → "α²/n". Meant to be
//! read, not to be exact.

/// Maths source, with or without its `$` signs.
pub fn to_unicode(source: &str) -> String {
    let source = source.trim();
    let mut inner = source;
    for (open, close) in [("$$", "$$"), ("$", "$"), ("\\[", "\\]"), ("\\(", "\\)")] {
        if let Some(s) = source
            .strip_prefix(open)
            .and_then(|s| s.strip_suffix(close))
        {
            inner = s;
            break;
        }
    }
    let mut p = Parser {
        chars: inner.chars().collect(),
        at: 0,
    };
    let text = p.until(None);
    let lines: Vec<String> = text
        .lines()
        .map(|l| l.split_whitespace().collect::<Vec<_>>().join(" "))
        .filter(|l| !l.is_empty())
        .collect();
    lines.join("\n")
}

struct Parser {
    chars: Vec<char>,
    at: usize,
}

impl Parser {
    fn next(&mut self) -> Option<char> {
        let c = self.chars.get(self.at).copied();
        self.at += 1;
        c
    }

    fn until(&mut self, end: Option<char>) -> String {
        let mut out = String::new();
        while let Some(c) = self.next() {
            if Some(c) == end {
                break;
            }
            self.one(c, &mut out);
        }
        out
    }

    /// The argument of a command: a {group} or a single token.
    fn argument(&mut self) -> String {
        let mut out = String::new();
        while let Some(c) = self.next() {
            if c.is_whitespace() {
                continue;
            }
            self.one(c, &mut out);
            break;
        }
        out.trim().to_string()
    }

    fn one(&mut self, c: char, out: &mut String) {
        match c {
            '{' => out.push_str(&self.until(Some('}'))),
            '}' => {}
            '^' => out.push_str(&script(&self.argument(), '^', SUPERSCRIPTS)),
            '_' => out.push_str(&script(&self.argument(), '_', SUBSCRIPTS)),
            '&' => out.push_str("  "),
            '~' | '\n' => out.push(' '),
            '\\' => self.command(out),
            _ => out.push(c),
        }
    }

    fn command(&mut self, out: &mut String) {
        let start = self.at;
        while self
            .chars
            .get(self.at)
            .is_some_and(char::is_ascii_alphabetic)
        {
            self.at += 1;
        }
        let name: String = self.chars[start.min(self.chars.len())..self.at.min(self.chars.len())]
            .iter()
            .collect();
        if name.is_empty() {
            match self.next() {
                Some('\\') => out.push('\n'),
                Some(',' | ';' | ':' | ' ') => out.push(' '),
                Some('!') | None => {}
                Some('|') => out.push('‖'),
                Some(c) => out.push(c),
            }
            return;
        }
        match name.as_str() {
            "frac" | "dfrac" | "tfrac" | "cfrac" => {
                let (over, under) = (self.argument(), self.argument());
                out.push_str(&format!("{}/{}", grouped(&over), grouped(&under)));
            }
            "sqrt" => {
                let degree = match self.chars.get(self.at) {
                    Some('[') => {
                        self.at += 1;
                        script(&self.until(Some(']')), '^', SUPERSCRIPTS)
                    }
                    _ => String::new(),
                };
                out.push_str(&format!("{degree}√{}", grouped(&self.argument())));
            }
            "begin" | "end" => {
                self.argument();
                out.push('\n');
            }
            "left" | "right" | "big" | "Big" | "bigg" | "Bigg" | "bigl" | "bigr" => {
                // "\left." is an invisible bracket
                if self.chars.get(self.at) == Some(&'.') {
                    self.at += 1;
                }
            }
            "displaystyle" | "textstyle" | "limits" | "nolimits" | "label" | "tag" => {}
            "quad" | "qquad" => out.push_str("  "),
            "mathbb" => {
                let letters = self.argument();
                out.extend(letters.chars().map(|c| match c {
                    'R' => 'ℝ',
                    'N' => 'ℕ',
                    'Z' => 'ℤ',
                    'Q' => 'ℚ',
                    'C' => 'ℂ',
                    'E' => '𝔼',
                    'P' => 'ℙ',
                    '1' => '𝟙',
                    c => c,
                }));
            }
            "hat" | "widehat" => out.push_str(&(self.argument() + "\u{302}")),
            "bar" | "overline" => out.push_str(&(self.argument() + "\u{304}")),
            "tilde" | "widetilde" => out.push_str(&(self.argument() + "\u{303}")),
            "vec" => out.push_str(&(self.argument() + "\u{20d7}")),
            "dot" => out.push_str(&(self.argument() + "\u{307}")),
            _ => match SYMBOLS.iter().find(|(n, _)| *n == name) {
                Some((_, symbol)) => out.push_str(symbol),
                // \log, \max … are words; \mathrm{x}, \text{x} … are just x
                None if self.chars.get(self.at) == Some(&'{') => out.push_str(&self.argument()),
                None => out.push_str(&name),
            },
        }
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

type Script = (&'static str, &'static str);
const SUPERSCRIPTS: Script = (
    "0123456789+-−=()abcdefghijklmnoprstuvwxyzTABDEGHIJKLMNOPRUVW",
    "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁻⁼⁽⁾ᵃᵇᶜᵈᵉᶠᵍʰⁱʲᵏˡᵐⁿᵒᵖʳˢᵗᵘᵛʷˣʸᶻᵀᴬᴮᴰᴱᴳᴴᴵᴶᴷᴸᴹᴺᴼᴾᴿᵁⱽᵂ",
);
const SUBSCRIPTS: Script = (
    "0123456789+-−=()aehijklmnoprstuvxβγρφχ",
    "₀₁₂₃₄₅₆₇₈₉₊₋₋₌₍₎ₐₑₕᵢⱼₖₗₘₙₒₚᵣₛₜᵤᵥₓᵦᵧᵨᵩᵪ",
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
        Some(small) => small,
        None if s.chars().count() == 1 => format!("{sign}{s}"),
        None => format!("{sign}({s})"),
    }
}

#[rustfmt::skip]
const SYMBOLS: &[(&str, &str)] = &[
    ("alpha", "α"), ("beta", "β"), ("gamma", "γ"), ("delta", "δ"), ("epsilon", "ϵ"),
    ("varepsilon", "ε"), ("zeta", "ζ"), ("eta", "η"), ("theta", "θ"), ("iota", "ι"),
    ("kappa", "κ"), ("lambda", "λ"), ("mu", "μ"), ("nu", "ν"), ("xi", "ξ"), ("pi", "π"),
    ("rho", "ρ"), ("sigma", "σ"), ("tau", "τ"), ("upsilon", "υ"), ("phi", "ϕ"),
    ("varphi", "φ"), ("chi", "χ"), ("psi", "ψ"), ("omega", "ω"),
    ("Gamma", "Γ"), ("Delta", "Δ"), ("Theta", "Θ"), ("Lambda", "Λ"), ("Xi", "Ξ"),
    ("Pi", "Π"), ("Sigma", "Σ"), ("Phi", "Φ"), ("Psi", "Ψ"), ("Omega", "Ω"),
    ("sum", "∑"), ("prod", "∏"), ("int", "∫"), ("oint", "∮"), ("partial", "∂"), ("nabla", "∇"),
    ("infty", "∞"), ("leq", "≤"), ("le", "≤"), ("geq", "≥"), ("ge", "≥"), ("neq", "≠"),
    ("ne", "≠"), ("approx", "≈"), ("equiv", "≡"), ("sim", "∼"), ("propto", "∝"), ("ll", "≪"),
    ("gg", "≫"), ("pm", "±"), ("mp", "∓"), ("times", "×"), ("cdot", "·"), ("div", "÷"),
    ("odot", "⊙"), ("otimes", "⊗"), ("oplus", "⊕"), ("circ", "∘"), ("ast", "∗"),
    ("in", "∈"), ("notin", "∉"), ("subset", "⊂"), ("subseteq", "⊆"), ("cup", "∪"), ("cap", "∩"),
    ("emptyset", "∅"), ("forall", "∀"), ("exists", "∃"), ("neg", "¬"), ("land", "∧"), ("lor", "∨"),
    ("to", "→"), ("rightarrow", "→"), ("leftarrow", "←"), ("mapsto", "↦"), ("Rightarrow", "⇒"),
    ("Leftrightarrow", "⇔"), ("iff", "⇔"), ("implies", "⇒"), ("top", "⊤"), ("perp", "⊥"),
    ("ldots", "…"), ("cdots", "⋯"), ("dots", "…"), ("vdots", "⋮"), ("ddots", "⋱"),
    ("langle", "⟨"), ("rangle", "⟩"), ("lVert", "‖"), ("rVert", "‖"), ("Vert", "‖"), ("mid", "|"),
    ("vert", "|"), ("lvert", "|"), ("rvert", "|"), ("ell", "ℓ"), ("hbar", "ℏ"), ("prime", "′"),
    ("lfloor", "⌊"), ("rfloor", "⌋"), ("lceil", "⌈"), ("rceil", "⌉"),
];

#[cfg(test)]
mod tests {
    use super::to_unicode;

    #[test]
    fn everyday_maths_reads_well() {
        for (source, text) in [
            (r"$\alpha^2 \cdot \sqrt{\beta}$", "α² · √β"),
            (r"x_{i,j}^{T}", "x_(i,j)ᵀ"),
            (r"$$\frac{1}{n} \sum_{i=1}^{n} x_i$$", "1/n ∑ᵢ₌₁ⁿ xᵢ"),
            (
                r"$\displaystyle \mathrm{softmax}(x_i) = \frac{e^{x_i}}{\sum_{j=1}^{n} e^{x_j}} \leq 1$",
                "softmax(xᵢ) = e^(xᵢ)/(∑ⱼ₌₁ⁿ e^(xⱼ)) ≤ 1",
            ),
            (r"\nabla_\theta \mathcal{L}(\theta)", "∇_θ L(θ)"),
            (r"\hat{y} \in \mathbb{R}^{d}", "y\u{302} ∈ ℝᵈ"),
            (
                r"\left[\begin{matrix}1 & 0\\0 & 1\end{matrix}\right]",
                "[\n1 0\n0 1\n]",
            ),
            (r"\log p \; \text{if} \ x", "log p if x"),
            (r"\", ""),
            ("{", ""),
            ("", ""),
        ] {
            assert_eq!(to_unicode(source), text, "{source}");
        }
    }
}

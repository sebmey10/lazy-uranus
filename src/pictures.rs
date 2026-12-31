//! The pictures of text cells, wherever they are, and pictures for the terminal.

use crate::render;
use crate::state::Shared;
use anyhow::{Context, Result, bail};
use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};
use std::sync::LazyLock;
use std::time::Duration;

/// Larger files are not read, nor downloaded.
const MAX_BYTES: u64 = 30 << 20;

pub fn answer(app: &Shared, method: &str, p: &Value) -> Result<Value> {
    if method == "for_terminal" {
        return render::for_terminal(p).context("can't read this picture");
    }
    let source = p["source"].as_str().context("missing parameter 'source'")?;
    let (opts, dir, attached) = {
        let mut st = app.lock();
        let opts = st.render.clone();
        let doc = st.doc(p["nb"].as_str().context("missing parameter 'nb'")?)?;
        let name = source.strip_prefix("attachment:").map(decode_percent);
        let cell = p["cell"].as_str().and_then(|id| doc.nb.cell(id));
        let attached = name.and_then(|name| Some(cell?.attachment(&name)?.clone()));
        (opts, doc.dir(), attached)
    };
    let bytes = match (attached, source.split_once(':')) {
        (Some(bundle), _) => from_bundle(&bundle)?,
        (None, Some(("attachment", _))) => bail!("no such attachment"),
        (None, Some(("data", data))) => from_data_uri(data)?,
        (None, Some(("http" | "https", _))) if p["remote"] == false => bail!("not loaded"),
        (None, Some(("http" | "https", _))) => download(source, &opts.image_dir)?,
        _ => read(&dir, source)?,
    };
    let width = p["width"].as_u64().filter(|w| (1..=10_000).contains(w));
    let shown = render::text_picture(&bytes, width.map(|w| w as u32), &opts);
    Ok(json!(shown.context("not a picture")?))
}

/// "my%20plot.png" → "my plot.png"
fn decode_percent(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        let hex = s.get(i + 1..i + 3).filter(|_| bytes[i] == b'%');
        if let Some(b) = hex.and_then(|h| u8::from_str_radix(h, 16).ok()) {
            out.push(b);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn from_base64(s: &str) -> Result<Vec<u8>> {
    let s: String = s.split_whitespace().collect();
    BASE64.decode(s).context("damaged picture")
}

/// {"image/png": "base64…"}
fn from_bundle(bundle: &Value) -> Result<Vec<u8>> {
    let forms = bundle.as_object().context("damaged attachment")?;
    let picture = forms.iter().find(|(mime, _)| mime.starts_with("image/"));
    let (mime, data) = picture.context("not a picture")?;
    let text = render::data_text(data);
    if mime == "image/svg+xml" && text.contains("<svg") {
        return Ok(text.into_bytes());
    }
    from_base64(&text)
}

/// What follows "data:" — "image/png;base64,…" or "image/svg+xml,%3Csvg…"
fn from_data_uri(data: &str) -> Result<Vec<u8>> {
    let (kind, data) = data.split_once(',').context("damaged data: address")?;
    let text = decode_percent(data);
    if kind.ends_with("base64") {
        from_base64(&text)
    } else {
        Ok(text.into_bytes())
    }
}

fn read(dir: &Path, source: &str) -> Result<Vec<u8>> {
    let plain = source.strip_prefix("file://").unwrap_or(source);
    let decoded = decode_percent(plain.split(['?', '#']).next().unwrap_or(plain));
    // On Windows this is another machine, and asking it for the file tells it who one is.
    let is_elsewhere = |s: &str| s.starts_with(['/', '\\']) && s[1..].starts_with(['/', '\\']);
    if is_elsewhere(plain) || is_elsewhere(&decoded) {
        bail!("on another machine: not loaded");
    }
    // a name may really hold a `%` or a `#`
    let paths = [dir.join(plain), dir.join(decoded)];
    let path = paths.iter().find(|p| p.is_file()).context("no such file")?;
    if path.metadata()?.len() > MAX_BYTES {
        bail!("too large");
    }
    Ok(std::fs::read(path)?)
}

static HTTP: LazyLock<ureq::Agent> = LazyLock::new(|| {
    let config = ureq::Agent::config_builder()
        .timeout_global(Some(Duration::from_secs(20)))
        .user_agent("lazy-uraynus")
        .tls_config(crate::kernel::remote::tls());
    config.build().into()
});

/// Fetch a picture, or take it from the cache: it is asked for again each time a notebook
/// is opened.
fn download(url: &str, cache: &Path) -> Result<Vec<u8>> {
    let hash = hex::encode(&Sha256::digest(url)[..10]);
    let path: PathBuf = cache.join(format!("{hash}.web"));
    if let Ok(bytes) = std::fs::read(&path) {
        return Ok(bytes);
    }
    let mut response = HTTP.get(url).call()?;
    let body = response.body_mut().with_config().limit(MAX_BYTES);
    let bytes = body.read_to_vec()?;
    std::fs::create_dir_all(cache)?;
    let partial = cache.join(format!("{hash}.{}.tmp", std::process::id()));
    std::fs::write(&partial, &bytes)?;
    std::fs::rename(partial, path)?;
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sources_of_text_cells() {
        assert_eq!(decode_percent("my%20plot%2.png%"), "my plot%2.png%");
        assert_eq!(from_data_uri("image/png;base64,aGk=").unwrap(), b"hi");
        assert_eq!(
            from_data_uri("image/svg+xml,%3Csvg/%3E").unwrap(),
            b"<svg/>"
        );
        assert!(from_data_uri("image/png;base64").is_err());
        assert_eq!(from_bundle(&json!({"image/png": "aG\nk="})).unwrap(), b"hi");
        let dir = std::env::temp_dir().join(format!("uraynus-read-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("a b.png"), "x").unwrap();
        std::fs::write(dir.join("50%.png"), "y").unwrap();
        assert_eq!(read(&dir, "a%20b.png?raw=true").unwrap(), b"x");
        assert_eq!(read(&dir, "50%.png").unwrap(), b"y");
        assert!(read(&dir, "nothing.png").is_err());
        for path in
            ["//x", "%5C%5Cx", "file://\\\\x"].map(|p| format!("{p}{}/a b.png", dir.display()))
        {
            let error = read(&dir, &path).unwrap_err().to_string();
            assert!(error.contains("another machine"), "{path}: {error}");
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }
}

//! Jupyter wire protocol (v5.3): framing, HMAC signing, encode / decode.
//!
//! A message on the wire is:
//!   [identities..., b"<IDS|MSG>", signature, header, parent_header, metadata, content, buffers...]

use anyhow::{Context, Result, anyhow, bail};
use bytes::Bytes;
use hmac::{Hmac, KeyInit, Mac};
use serde_json::{Value, json};
use sha2::Sha256;
use zeromq::ZmqMessage;

const DELIM: &[u8] = b"<IDS|MSG>";
pub const PROTOCOL_VERSION: &str = "5.3";

#[derive(Clone)]
pub struct Signer {
    key: Option<Vec<u8>>,
}

impl Signer {
    pub fn new(key: &str) -> Self {
        Self {
            key: if key.is_empty() {
                None
            } else {
                Some(key.as_bytes().to_vec())
            },
        }
    }

    pub fn sign(&self, parts: &[&[u8]]) -> String {
        match &self.key {
            None => String::new(),
            Some(k) => {
                let mut mac = <Hmac<Sha256> as KeyInit>::new_from_slice(k)
                    .expect("hmac accepts any key length");
                for p in parts {
                    mac.update(p);
                }
                hex::encode(mac.finalize().into_bytes())
            }
        }
    }
}

#[derive(Debug, Clone)]
pub struct Message {
    pub header: Value,
    pub parent_header: Value,
    #[allow(dead_code)]
    pub metadata: Value,
    pub content: Value,
}

impl Message {
    pub fn msg_type(&self) -> &str {
        self.header["msg_type"].as_str().unwrap_or("")
    }
    pub fn parent_id(&self) -> &str {
        self.parent_header["msg_id"].as_str().unwrap_or("")
    }
}

pub fn new_header(session: &str, msg_type: &str) -> Value {
    json!({
        "msg_id": uuid::Uuid::new_v4().to_string(),
        "session": session,
        "username": "uraynus",
        "date": chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Micros, true),
        "msg_type": msg_type,
        "version": PROTOCOL_VERSION,
    })
}

/// Build a signed multipart message. Returns it with the new msg_id.
pub fn encode(
    signer: &Signer,
    session: &str,
    msg_type: &str,
    content: Value,
    parent: Option<&Value>,
) -> Result<(ZmqMessage, String)> {
    let header = new_header(session, msg_type);
    let msg_id = header["msg_id"].as_str().unwrap_or_default().to_string();
    let header_b = serde_json::to_vec(&header)?;
    let parent_b = serde_json::to_vec(parent.unwrap_or(&json!({})))?;
    let meta_b = b"{}".to_vec();
    let content_b = serde_json::to_vec(&content)?;
    let sig = signer.sign(&[&header_b, &parent_b, &meta_b, &content_b]);
    let frames: Vec<Bytes> = vec![
        Bytes::from_static(DELIM),
        Bytes::from(sig),
        Bytes::from(header_b),
        Bytes::from(parent_b),
        Bytes::from(meta_b),
        Bytes::from(content_b),
    ];
    let msg = ZmqMessage::try_from(frames).map_err(|e| anyhow!("{e}"))?;
    Ok((msg, msg_id))
}

pub fn decode(signer: &Signer, msg: ZmqMessage) -> Result<Message> {
    let frames = msg.into_vec();
    let pos = frames
        .iter()
        .position(|f| f.as_ref() == DELIM)
        .context("missing <IDS|MSG> delimiter")?;
    if frames.len() < pos + 6 {
        bail!("truncated message ({} frames)", frames.len());
    }
    let sig = std::str::from_utf8(&frames[pos + 1]).unwrap_or("");
    let expected = signer.sign(&[
        &frames[pos + 2],
        &frames[pos + 3],
        &frames[pos + 4],
        &frames[pos + 5],
    ]);
    if !expected.is_empty() && sig != expected {
        bail!("invalid message signature");
    }
    let parse = |b: &Bytes| -> Value { serde_json::from_slice(b).unwrap_or(Value::Null) };
    Ok(Message {
        header: parse(&frames[pos + 2]),
        parent_header: parse(&frames[pos + 3]),
        metadata: parse(&frames[pos + 4]),
        content: parse(&frames[pos + 5]),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_signed() {
        let s = Signer::new("secret");
        let (m, id) = encode(&s, "sess", "execute_request", json!({"code": "1+1"}), None).unwrap();
        let d = decode(&s, m).unwrap();
        assert_eq!(d.msg_type(), "execute_request");
        assert_eq!(d.header["msg_id"], id);
        assert_eq!(d.content["code"], "1+1");
    }

    #[test]
    fn rejects_bad_signature() {
        let (m, _) = encode(&Signer::new("a"), "s", "x", json!({}), None).unwrap();
        assert!(decode(&Signer::new("b"), m).is_err());
    }

    #[test]
    fn known_hmac_vector() {
        // RFC 4231 test case 2
        let s = Signer::new("Jefe");
        assert_eq!(
            s.sign(&[b"what do ya want ", b"for nothing?"]),
            "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
        );
    }
}

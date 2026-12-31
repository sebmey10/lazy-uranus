//! Interactive charts (plotly, vega): a terminal can't run their JavaScript, so they
//! become standalone HTML pages for the browser.

use super::text::plain;
use serde_json::Value;

const PLOTLY_JS: &str = "https://cdn.plot.ly/plotly-4.4.0.min.js";

/// The page for an output that is an interactive chart, and what to call it.
pub fn page(data: &Value) -> Option<(String, String)> {
    let html = data.get("text/html").map(crate::notebook::join_source);
    let spec = data.as_object()?.iter().find_map(|(mime, spec)| {
        let kind = if mime.starts_with("application/vnd.plotly.") {
            "plotly"
        } else if mime.starts_with("application/vnd.vega") {
            "vega"
        } else {
            return None;
        };
        Some((kind, spec))
    });
    if let Some((kind, spec)) = spec {
        // the library's own page fits its version best
        let page = html.unwrap_or_else(|| chart_page(kind, spec));
        return Some((whole_page(&page), chart_title(kind, spec)));
    }
    let html = html.filter(|h| h.contains("<script"))?;
    let kind = ["plotly", "vega", "bokeh", "echarts"]
        .into_iter()
        .find(|k| html.contains(k))?;
    Some((whole_page(&html), format!("interactive {kind} chart")))
}

fn chart_title(kind: &str, spec: &Value) -> String {
    let title = if kind == "plotly" {
        &spec["layout"]["title"]
    } else {
        &spec["title"]
    };
    match title.as_str().or(title["text"].as_str()) {
        Some(t) => {
            let title = plain(t).replace('\n', " ");
            format!("interactive {kind} chart “{title}”")
        }
        None => format!("interactive {kind} chart"),
    }
}

fn chart_page(kind: &str, spec: &Value) -> String {
    let json = spec.to_string().replace('<', "\\u003c"); // no text in it can end the script
    if kind == "plotly" {
        return format!(
            "<script src=\"{PLOTLY_JS}\"></script>\
             <div id=\"c\" style=\"width:100vw;height:100vh\"></div><script>\
             const f={json};Plotly.newPlot('c',f.data,Object.assign({{autosize:true}},f.layout||{{}}),{{responsive:true}});\
             </script>"
        );
    }
    format!(
        "<script src=\"https://cdn.jsdelivr.net/npm/vega@6\"></script>\
         <script src=\"https://cdn.jsdelivr.net/npm/vega-lite@6\"></script>\
         <script src=\"https://cdn.jsdelivr.net/npm/vega-embed@7\"></script>\
         <div id=\"c\"></div><script>vegaEmbed('#c',{json});</script>"
    )
}

/// A fragment of HTML as a page of its own.
pub fn whole_page(html: &str) -> String {
    let start = html.trim_start().get(..9).unwrap_or("");
    if start.eq_ignore_ascii_case("<!doctype") || html.contains("<html") {
        return html.to_string();
    }
    format!(
        "<!doctype html><html><head><meta charset=\"utf-8\"><title>lazy-uraynus output</title>\
         </head><body style=\"margin:0\">{html}</body></html>"
    )
}

use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use finder_fs::entry::Entry;
use finder_fs::meta::Meta;

const TEXT_BYTES: usize = 64 * 1024;

const IMAGE_EXTENSIONS: [&str; 9] = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "ico", "svg", "svgz"];

pub enum Body {
    Text { text: String, cut: bool },
    Folder { items: usize },
    Plain,
}

pub struct Loaded {
    pub path: PathBuf,
    pub body: Body,
}

pub struct Details {
    pub path: PathBuf,
    pub entry: Option<Entry>,
    pub kind: Option<Arc<str>>,
    pub size: Option<u64>,
    pub meta: Meta,
}

pub fn is_image(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| IMAGE_EXTENSIONS.iter().any(|x| x.eq_ignore_ascii_case(e)))
}

pub fn load(path: PathBuf) -> Loaded {
    let body = if path.is_dir() {
        Body::Folder { items: std::fs::read_dir(&path).map_or(0, |d| d.filter_map(Result::ok).filter(|e| !e.file_name().as_encoded_bytes().starts_with(b".")).count()) }
    } else {
        text_of(&path).unwrap_or(Body::Plain)
    };
    Loaded { path, body }
}

fn text_of(path: &Path) -> Option<Body> {
    let mut bytes = Vec::with_capacity(TEXT_BYTES);
    let file = std::fs::File::open(path).ok()?;
    let read = file.take(TEXT_BYTES as u64 + 1).read_to_end(&mut bytes).ok()?;
    let cut = read > TEXT_BYTES;
    bytes.truncate(TEXT_BYTES);
    if bytes.contains(&0) {
        return None;
    }
    let text = match std::str::from_utf8(&bytes) {
        Ok(text) => text,
        Err(e) if cut && e.error_len().is_none() => std::str::from_utf8(&bytes[..e.valid_up_to()]).ok()?,
        Err(_) => return None,
    };
    Some(Body::Text { text: text.to_owned(), cut })
}

pub fn details(path: PathBuf, deep: bool) -> Details {
    let entry = finder_fs::list::entry_at(&path).ok();
    let kind = entry.as_ref().map(|e| finder_fs::kind::kind_of(e).label);
    let size = deep.then(|| finder_fs::ops::walk_size(&path));
    let meta = finder_fs::meta::meta(&path);
    Details { path, entry, kind, size, meta }
}

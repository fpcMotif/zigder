use std::collections::HashMap;
use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use fsearch::{Engine, Grep, Options, Query};
use finder_fs::privacy::off_limits;

pub fn home() -> PathBuf {
    std::env::var_os("HOME").map_or_else(|| PathBuf::from("/"), PathBuf::from)
}

pub fn store() -> PathBuf {
    let store = home().join("Library/Application Support/Founder");
    std::fs::create_dir_all(&store).ok();
    store
}

pub fn start() {
    engine();
}

fn engine() -> Option<&'static Engine> {
    static ENGINE: OnceLock<Option<Engine>> = OnceLock::new();
    ENGINE
        .get_or_init(|| {
            if std::env::var_os("NG_NO_FSEARCH").is_some() {
                return None;
            }
            let home = home();
            let home_str = home.to_string_lossy().into_owned();
            let skip = fsearch::gated(&home_str).into_iter().map(|p| PathBuf::from(OsStr::from_bytes(&p))).collect();
            Engine::start(Options { dir: store().join("fsearch"), home: home_str, skip: Some(skip) }).ok()
        })
        .as_ref()
}

pub fn search(query: &str, under: &[PathBuf], limit: usize) -> Option<Vec<PathBuf>> {
    let engine = engine()?;
    if !engine.status().ready {
        return None;
    }
    let mut found = Vec::new();
    for root in under.iter().map(Some).chain(under.is_empty().then_some(None)) {
        let mut q = Query::parse(query, engine.home()).ok()?;
        q.limit = limit;
        if let Some(root) = root {
            q.filter("in", &root.to_string_lossy(), engine.home()).ok()?;
        }
        match q.grep.take() {
            Some(pattern) => {
                let grep = Grep::new(&pattern, q.grep_mode).ok()?;
                let (r, _) = engine.grep(&q, &grep).ok()?;
                found.extend(r.files.into_iter().map(|f| PathBuf::from(OsStr::from_bytes(&f.path))));
            }
            None => found.extend(engine.search(&q).ok()?.into_iter().map(|f| f.path)),
        }
    }
    Some(reachable_only(found))
}

fn reachable_only(found: Vec<PathBuf>) -> Vec<PathBuf> {
    let home = home();
    let mut folders = HashMap::new();
    found.into_iter().filter(|path| reachable(path, &home, &mut folders)).collect()
}

fn reachable(path: &Path, home: &Path, folders: &mut HashMap<PathBuf, bool>) -> bool {
    !off_limits(path, home) && path.parent().is_none_or(|dir| folder_reachable(dir, home, folders))
}

fn folder_reachable(dir: &Path, home: &Path, folders: &mut HashMap<PathBuf, bool>) -> bool {
    if let Some(&ok) = folders.get(dir) {
        return ok;
    }
    let ok = reachable(dir, home, folders);
    folders.insert(dir.to_path_buf(), ok);
    ok
}

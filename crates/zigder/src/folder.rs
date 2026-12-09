use std::cmp::Ordering;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use finder_fs::entry::Entry;
use finder_fs::sort::name_cmp;
use rune_kit::SortDir;

pub struct Row {
    pub entry: Entry,
    pub kind: Arc<str>,
    pub date: String,
    pub size: String,
}

impl Row {
    pub fn is_folder(&self) -> bool {
        self.entry.is_dir() && !self.entry.package
    }
}

pub struct Pane {
    pub path: PathBuf,
    pub rows: Vec<Row>,
    pub chosen: String,
}

const PARENT_PANES: usize = 3;

pub struct Folder {
    pub path: PathBuf,
    pub rows: Vec<Row>,
    pub free: Option<u64>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Column {
    Name,
    Date,
    Size,
    Kind,
}

impl Column {
    pub const ALL: [Column; 4] = [Column::Name, Column::Date, Column::Size, Column::Kind];

    pub fn id(self) -> &'static str {
        match self {
            Column::Name => "name",
            Column::Date => "date",
            Column::Size => "size",
            Column::Kind => "kind",
        }
    }

    pub fn from_id(id: &str) -> Column {
        Column::ALL.into_iter().find(|c| c.id() == id).unwrap_or(Column::Name)
    }
}

pub fn load(path: &Path, hidden: bool, by: Column, dir: SortDir) -> Result<Folder, String> {
    let entries = finder_fs::list::list_dir(path).map_err(|e| e.to_string())?;
    let now = SystemTime::now();
    let mut rows: Vec<Row> = entries
        .into_iter()
        .filter(|e| hidden || !e.hidden)
        .map(|entry| {
            let kind = finder_fs::kind::kind_of(&entry).label;
            let date = format_date(entry.modified, now);
            let size = if entry.is_dir() && !entry.package { "--".to_owned() } else { format_size(entry.size) };
            Row { entry, kind, date, size }
        })
        .collect();
    sort(&mut rows, by, dir);
    Ok(Folder { path: path.to_path_buf(), rows, free: available(path) })
}

pub fn parents(path: &Path, home: &Path, hidden: bool, by: Column, dir: SortDir) -> Vec<Pane> {
    let mut panes = Vec::new();
    let mut at = path;
    while panes.len() < PARENT_PANES && at != home {
        let (Some(up), Some(chosen)) = (at.parent(), at.file_name()) else { break };
        let Ok(folder) = load(up, hidden, by, dir) else { break };
        panes.push(Pane { path: folder.path, rows: folder.rows, chosen: chosen.to_string_lossy().into_owned() });
        at = up;
    }
    panes.reverse();
    panes
}

fn available(path: &Path) -> Option<u64> {
    let c = std::ffi::CString::new(path.as_os_str().as_encoded_bytes()).ok()?;
    let mut st = std::mem::MaybeUninit::<libc::statfs>::uninit();
    let ok = unsafe { libc::statfs(c.as_ptr(), st.as_mut_ptr()) } == 0;
    ok.then(|| {
        let st = unsafe { st.assume_init() };
        st.f_bavail.saturating_mul(u64::from(st.f_bsize))
    })
}

pub fn sort(rows: &mut [Row], by: Column, dir: SortDir) {
    let cmp = |a: &Row, b: &Row| -> Ordering {
        let named = || name_cmp(&a.entry.name, &b.entry.name);
        match by {
            Column::Name => named(),
            Column::Date => a.entry.modified.cmp(&b.entry.modified).then_with(named),
            Column::Size => a.entry.size.cmp(&b.entry.size).then_with(named),
            Column::Kind => a.kind.cmp(&b.kind).then_with(named),
        }
    };
    rows.sort_unstable_by(|a, b| dir.apply(cmp(a, b)));
}

pub fn format_size(bytes: u64) -> String {
    const UNITS: [&str; 5] = ["KB", "MB", "GB", "TB", "PB"];
    if bytes < 1000 {
        return format!("{bytes} bytes");
    }
    let mut v = bytes as f64 / 1000.0;
    let mut unit = 0;
    while v >= 1000.0 && unit < UNITS.len() - 1 {
        v /= 1000.0;
        unit += 1;
    }
    if v < 10.0 { format!("{v:.1} {}", UNITS[unit]) } else { format!("{v:.0} {}", UNITS[unit]) }
}

pub fn format_date(at: SystemTime, now: SystemTime) -> String {
    let secs = |t: SystemTime| t.duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64);
    let (t, n) = (local(secs(at)), local(secs(now)));
    let clock = format!("{}:{:02}", t.tm_hour, t.tm_min);
    if t.tm_year == n.tm_year && t.tm_yday == n.tm_yday {
        format!("Today at {clock}")
    } else if t.tm_year == n.tm_year && t.tm_yday + 1 == n.tm_yday {
        format!("Yesterday at {clock}")
    } else {
        format!("{}/{}/{} {clock}", t.tm_mon + 1, t.tm_mday, (t.tm_year + 1900) % 100)
    }
}

fn local(secs: i64) -> libc::tm {
    let mut out: libc::tm = unsafe { std::mem::zeroed() };
    let t: libc::time_t = secs;
    unsafe { libc::localtime_r(&t, &mut out) };
    out
}

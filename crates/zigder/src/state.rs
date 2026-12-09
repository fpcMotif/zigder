use std::path::{Path, PathBuf};
use std::time::Duration;

use finder_fs::sidebar::Listed;
use finder_fs::ops::Op;
use rune::{ClipboardContent, Image, ImageCache, Latest, PointerPress, TextEdit, Tx, Waker};
use rune_kit::shell::PaneState;
use rune_kit::{SortDir, TableState};

use crate::engine;
use crate::folder::{self, Column, Folder, Pane, Row};
use crate::look::{self, Details, Loaded};
use crate::work::{Finished, Work};

pub const SEARCH_LIMIT: usize = 2000;

pub struct Hit {
    pub path: PathBuf,
    pub id: String,
    pub name: String,
    pub dir: String,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Move {
    Push,
    Back,
    Forward,
    Reload,
}

pub struct Arrival {
    pub folder: Result<Folder, String>,
    pub target: PathBuf,
    pub step: Move,
    pub parents: Vec<Pane>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum ViewMode {
    Icon,
    List,
    Column,
    Gallery,
}

impl ViewMode {
    pub const ALL: [ViewMode; 4] = [ViewMode::Icon, ViewMode::List, ViewMode::Column, ViewMode::Gallery];

    pub fn label(self) -> &'static str {
        match self {
            ViewMode::Icon => "Icons",
            ViewMode::List => "List",
            ViewMode::Column => "Columns",
            ViewMode::Gallery => "Gallery",
        }
    }

    pub fn shortcut(c: char) -> Option<ViewMode> {
        ViewMode::ALL.into_iter().zip(['1', '2', '3', '4']).find(|&(_, d)| d == c).map(|(m, _)| m)
    }
}

pub enum Found {
    Hits(Vec<Hit>),
    Indexing,
}

pub enum Search {
    Off,
    Waiting,
    Indexing { retry_at: f64 },
    Shown(Vec<Hit>),
}

const INDEXING_RETRY: f64 = 0.4;

pub struct State {
    pub path: PathBuf,
    pub history: Vec<PathBuf>,
    pub at: usize,
    pub rows: Vec<Row>,
    pub loaded: bool,
    pub table: TableState,
    pub hits_table: TableState,
    pub by: Column,
    pub dir: SortDir,
    pub hidden: bool,
    pub sidebar: PaneState,
    pub favorites: Vec<Listed>,
    pub locations: Vec<Listed>,
    pub query: TextEdit,
    pub search: Search,
    pub notice: Option<String>,
    pub arrivals: Latest<Arrival>,
    pub found: Latest<Found>,
    pub free: Option<u64>,
    pub menu: Option<PointerPress>,
    pub undo: Vec<Op>,
    pub work: Work,
    pub reselect: Vec<String>,
    pub renaming: Option<PathBuf>,
    pub new_name: TextEdit,
    pub images: Option<ImageCache>,
    pub looking: Option<PathBuf>,
    pub look_image: Option<Image>,
    pub looked: Option<Loaded>,
    pub looks: Latest<Loaded>,
    pub inspector: bool,
    pub info_for: Vec<PathBuf>,
    pub details: Option<Details>,
    pub infos: Latest<Details>,
    pub mode: ViewMode,
    pub width: f32,
    pub panes: Vec<Pane>,
    pub hero: Option<(PathBuf, Image)>,
}

impl State {
    pub fn new() -> State {
        let start = std::env::args_os()
            .nth(1)
            .map(PathBuf::from)
            .filter(|p| !p.as_os_str().as_encoded_bytes().starts_with(b"-") && p.is_dir())
            .and_then(|p| p.canonicalize().ok())
            .unwrap_or_else(engine::home);
        State::at(start)
    }

    pub fn at(home: PathBuf) -> State {
        let mut table = TableState::new().key("files").multi_select(true);
        table.set_sort(Column::Name.id(), SortDir::Ascending);
        let mut s = State {
            path: home.clone(),
            history: vec![home.clone()],
            at: 0,
            rows: Vec::new(),
            loaded: false,
            table,
            hits_table: TableState::new().key("hits").multi_select(true),
            by: Column::Name,
            dir: SortDir::Ascending,
            hidden: false,
            sidebar: PaneState::new(200.0).range(150.0, 320.0),
            favorites: Vec::new(),
            locations: Vec::new(),
            query: TextEdit::new(""),
            search: Search::Off,
            notice: None,
            arrivals: Latest::default(),
            found: Latest::default().debounce(Duration::from_millis(30)),
            free: None,
            menu: None,
            undo: Vec::new(),
            work: Work::default(),
            reselect: Vec::new(),
            renaming: None,
            new_name: TextEdit::new(""),
            images: None,
            looking: None,
            look_image: None,
            looked: None,
            looks: Latest::default(),
            inspector: false,
            info_for: Vec::new(),
            details: None,
            infos: Latest::default(),
            mode: ViewMode::List,
            width: 0.0,
            panes: Vec::new(),
            hero: None,
        };
        s.request(home, Move::Reload);
        s
    }

    pub fn wire(&mut self, waker: Waker) {
        self.arrivals.set_waker(waker.clone());
        self.found.set_waker(waker.clone());
        self.looks.set_waker(waker.clone());
        self.infos.set_waker(waker.clone());
        self.images = Some(ImageCache::new(waker.clone()));
        self.work.set_waker(waker);
    }

    pub fn subject(&self) -> Option<PathBuf> {
        let cursor = match &self.search {
            Search::Shown(hits) => self.hits_table.cursor().and_then(|id| hits.iter().find(|h| h.id == id)).map(|h| h.path.clone()),
            _ => self.table.cursor().filter(|id| self.table.is_selected(id)).map(|id| self.path.join(id)),
        };
        cursor.or_else(|| self.selected_paths().into_iter().next())
    }

    pub fn toggle_look(&mut self) {
        if self.looking.is_some() {
            self.close_look();
        } else if let Some(path) = self.subject() {
            self.show_look(path);
        }
    }

    pub fn close_look(&mut self) {
        self.looks.cancel();
        self.looking = None;
        self.looked = None;
        self.look_image = None;
    }

    fn show_look(&mut self, path: PathBuf) {
        if self.looking.as_ref() == Some(&path) {
            return;
        }
        self.look_image = look::is_image(&path).then(|| self.images.as_ref().map(|c| c.file(&path, 1024.0, 2.0))).flatten();
        self.looked = None;
        self.looking = Some(path.clone());
        self.looks.request(path, look::load);
    }

    pub fn toggle_inspector(&mut self) {
        self.inspector = !self.inspector;
        self.info_for.clear();
        self.details = None;
        self.follow();
    }

    pub fn set_mode(&mut self, mode: ViewMode) {
        if mode == self.mode {
            return;
        }
        self.mode = mode;
        self.panes.clear();
        if mode == ViewMode::Column {
            self.reload();
        }
        self.follow();
    }

    pub fn cursor_row(&self) -> Option<&Row> {
        let name = self.table.cursor().filter(|id| self.table.is_selected(id))?;
        self.rows.iter().find(|r| r.entry.name == name)
    }

    pub fn pick(&mut self, name: &str) {
        self.menu = None;
        self.table.select(name.to_owned());
        if self.mode == ViewMode::Column && self.rows.iter().any(|r| r.entry.name == name && r.is_folder()) {
            self.navigate(self.path.join(name));
        }
        self.follow();
    }

    pub fn choose_in_pane(&mut self, pane: &Path, name: &str, folder: bool) {
        self.menu = None;
        if folder {
            self.navigate(pane.join(name));
        } else {
            self.reselect = vec![name.to_owned()];
            self.navigate(pane.to_path_buf());
        }
    }

    fn follow_hero(&mut self) {
        let shown = (self.mode == ViewMode::Gallery).then(|| self.cursor_row()).flatten().map(|r| self.path.join(&r.entry.name)).filter(|p| look::is_image(p));
        if self.hero.as_ref().map(|(p, _)| p) == shown.as_ref() {
            return;
        }
        self.hero = shown.and_then(|p| self.images.as_ref().map(|c| (p.clone(), c.file(&p, 1024.0, 2.0))));
    }

    pub fn follow(&mut self) {
        self.follow_hero();
        if self.looking.is_some()
            && let Some(path) = self.subject()
        {
            self.show_look(path);
        }
        if !self.inspector {
            return;
        }
        let mut paths = self.selected_paths();
        if paths.is_empty() {
            paths.push(self.path.clone());
        }
        if paths == self.info_for {
            return;
        }
        self.info_for = paths;
        self.details = None;
        if let [one] = self.info_for.as_slice() {
            let deep = one.is_dir();
            self.infos.request(one.clone(), move |p| look::details(p, deep));
        } else {
            self.infos.cancel();
        }
    }

    pub fn ready(&mut self) {
        self.favorites = finder_fs::sidebar::listed_favorites();
        self.locations = finder_fs::sidebar::listed_locations();
        if let Err(e) = rune::task::spawn("fsearch", engine::start) {
            self.notice = Some(format!("Search index did not start: {e}"));
        }
    }

    pub fn request(&mut self, target: PathBuf, step: Move) {
        if step != Move::Reload {
            self.notice = None;
        }
        let (hidden, by, dir) = (self.hidden, self.by, self.dir);
        let home = (self.mode == ViewMode::Column).then(engine::home);
        self.arrivals.request((target, step), move |(target, step)| {
            let folder = folder::load(&target, hidden, by, dir);
            let parents = match (&folder, home) {
                (Ok(f), Some(home)) => folder::parents(&f.path, &home, hidden, by, dir),
                _ => Vec::new(),
            };
            Arrival { folder, target, step, parents }
        });
    }

    pub fn navigate(&mut self, target: PathBuf) {
        if target != self.path {
            self.end_search();
            self.request(target, Move::Push);
        }
    }

    pub fn back(&mut self) {
        if let Some(target) = self.at.checked_sub(1).map(|i| self.history[i].clone()) {
            self.end_search();
            self.request(target, Move::Back);
        }
    }

    pub fn forward(&mut self) {
        if let Some(target) = self.history.get(self.at + 1).cloned() {
            self.end_search();
            self.request(target, Move::Forward);
        }
    }

    pub fn up(&mut self) {
        if let Some(parent) = self.path.parent().map(Path::to_path_buf) {
            self.navigate(parent);
        }
    }

    pub fn reload(&mut self) {
        self.request(self.path.clone(), Move::Reload);
    }

    pub fn arrive(&mut self, arrival: Arrival, tx: &mut Tx) {
        let Arrival { folder, target, step, parents } = arrival;
        let folder = match folder {
            Ok(folder) => folder,
            Err(e) => {
                self.notice = Some(format!("“{}” can’t be opened: {e}", display_name(&target)));
                if !self.loaded && target != Path::new("/") {
                    self.request(PathBuf::from("/"), Move::Reload);
                }
                return;
            }
        };
        let same = folder.path == self.path && self.loaded;
        match step {
            Move::Push => {
                self.history.truncate(self.at + 1);
                self.history.push(folder.path.clone());
                self.at = self.history.len() - 1;
            }
            Move::Back => self.at = self.at.saturating_sub(1),
            Move::Forward => self.at = (self.at + 1).min(self.history.len() - 1),
            Move::Reload => self.history[self.at] = folder.path.clone(),
        }
        self.path = folder.path;
        self.rows = folder.rows;
        self.free = folder.free;
        self.panes = parents;
        self.loaded = true;
        if !self.reselect.is_empty() {
            self.table.clear_selection();
            for name in std::mem::take(&mut self.reselect) {
                self.table.select(name);
            }
        } else if same {
            let kept: Vec<String> = self.table.selected().filter(|id| self.rows.iter().any(|r| r.entry.name == *id)).map(str::to_owned).collect();
            self.table.clear_selection();
            kept.into_iter().for_each(|id| self.table.select(id));
        } else {
            self.table.clear_selection();
            if let Some(first) = self.rows.first() {
                self.table.select(first.entry.name.clone());
            }
            tx.scroll_to_instant("files", 0.0, 0.0);
        }
        tx.set_title(display_name(&self.path));
        self.follow();
    }

    pub fn sort_by(&mut self, column: &str, dir: SortDir) {
        self.by = Column::from_id(column);
        self.dir = dir;
        self.table.set_sort(column, dir);
        folder::sort(&mut self.rows, self.by, self.dir);
    }

    pub fn open(&mut self, name: &str, tx: &mut Tx) {
        let Some(row) = self.rows.iter().find(|r| r.entry.name == name) else { return };
        let path = self.path.join(&row.entry.name);
        if row.entry.is_dir() && !row.entry.package {
            self.navigate(path);
        } else if let Err(e) = tx.open_path(&path) {
            self.notice = Some(format!("{e:?}"));
        }
    }

    pub fn open_hit(&mut self, id: &str, tx: &mut Tx) {
        let Search::Shown(hits) = &self.search else { return };
        let Some(hit) = hits.iter().find(|h| h.id == id) else { return };
        let path = hit.path.clone();
        if path.is_dir() && !finder_fs::kind::is_package_name(&hit.name) {
            self.navigate(path);
        } else if let Err(e) = tx.open_path(&path) {
            self.notice = Some(format!("{e:?}"));
        }
    }

    pub fn query_changed(&mut self) {
        let text = self.query.text.trim().to_owned();
        if text.is_empty() {
            self.end_search();
            return;
        }
        if matches!(self.search, Search::Off) {
            self.search = Search::Waiting;
        }
        self.found.request(text, |q| match engine::search(&q, &[], SEARCH_LIMIT) {
            Some(paths) => Found::Hits(paths.into_iter().map(hit_of).collect()),
            None => Found::Indexing,
        });
    }

    pub fn end_search(&mut self) {
        self.found.cancel();
        self.search = Search::Off;
        self.hits_table.clear_selection();
        if !self.query.text.is_empty() {
            self.query = TextEdit::new("");
        }
    }

    pub fn land(&mut self, found: Found, clock: f64, tx: &mut Tx) {
        if self.query.text.trim().is_empty() {
            return;
        }
        match found {
            Found::Hits(hits) => {
                self.hits_table.clear_selection();
                if let Some(first) = hits.first() {
                    self.hits_table.select(first.id.clone());
                }
                self.search = Search::Shown(hits);
                tx.scroll_to_instant("hits", 0.0, 0.0);
                self.follow();
            }
            Found::Indexing => {
                self.search = Search::Indexing { retry_at: clock + INDEXING_RETRY };
                tx.wake_after(Duration::from_secs_f64(INDEXING_RETRY));
            }
        }
    }

    pub fn selected_paths(&self) -> Vec<PathBuf> {
        match &self.search {
            Search::Shown(hits) => hits.iter().filter(|h| self.hits_table.is_selected(&h.id)).map(|h| h.path.clone()).collect(),
            _ => self.rows.iter().filter(|r| self.table.is_selected(&r.entry.name)).map(|r| self.path.join(&r.entry.name)).collect(),
        }
    }

    fn act(&mut self, op: Op, undoing: bool) {
        self.menu = None;
        if let Err(e) = self.work.run(op, undoing) {
            self.notice = Some(format!("The operation did not start: {e}"));
        }
    }

    pub fn trash(&mut self) {
        let items = self.selected_paths();
        if !items.is_empty() {
            self.act(Op::Trash(items), false);
        }
    }

    pub fn duplicate(&mut self) {
        let items = self.selected_paths();
        if !items.is_empty() {
            self.act(Op::Duplicate(items), false);
        }
    }

    pub fn new_folder(&mut self) {
        if matches!(self.search, Search::Off) {
            self.act(Op::NewFolder { into: self.path.clone(), name: "untitled folder".to_owned() }, false);
        }
    }

    pub fn undo(&mut self) {
        match self.undo.pop() {
            Some(op) => self.act(op, true),
            None => self.notice = Some("Nothing to undo".to_owned()),
        }
    }

    pub fn copy_paths(&mut self, tx: &mut Tx) {
        self.menu = None;
        let paths: Vec<String> = self.selected_paths().iter().map(|p| p.to_string_lossy().into_owned()).collect();
        if !paths.is_empty() {
            tx.copy(paths.join("\n"));
        }
    }

    pub fn reveal(&mut self, tx: &mut Tx) {
        self.menu = None;
        if let Some(path) = self.selected_paths().first()
            && let Err(e) = tx.reveal_path(path)
        {
            self.notice = Some(format!("{e:?}"));
        }
    }

    pub fn open_selected(&mut self, tx: &mut Tx) {
        self.menu = None;
        let paths = self.selected_paths();
        match paths.as_slice() {
            [one] if one.is_dir() && !finder_fs::kind::is_package_name(&display_name(one)) => self.navigate(one.clone()),
            _ => {
                for path in &paths {
                    if let Err(e) = tx.open_path(path) {
                        self.notice = Some(format!("{e:?}"));
                    }
                }
            }
        }
    }

    pub fn begin_rename(&mut self, tx: &mut Tx) {
        self.menu = None;
        let paths = self.selected_paths();
        let [path] = paths.as_slice() else { return };
        let name = display_name(path);
        let folder = path.is_dir() && !finder_fs::kind::is_package_name(&name);
        let stem = if folder { name.len() } else { name.rfind('.').filter(|&i| i > 0).unwrap_or(name.len()) };
        self.new_name = TextEdit::new(name);
        self.new_name.set_selection(0, stem);
        self.renaming = Some(path.clone());
        tx.focus("rename", true);
    }

    pub fn commit_rename(&mut self) {
        let Some(path) = self.renaming.take() else { return };
        let name = self.new_name.text.trim().to_owned();
        if name.is_empty() || path.file_name().is_some_and(|n| n.to_string_lossy() == name) {
            return;
        }
        match finder_fs::ops::check_name(&name) {
            Ok(()) => self.act(Op::Rename { path, name }, false),
            Err(e) => self.notice = Some(format!("“{name}” can’t be used: {e}")),
        }
    }

    pub fn copy_files(&mut self, tx: &mut Tx) {
        self.menu = None;
        let paths = self.selected_paths();
        if paths.is_empty() {
            return;
        }
        let names: Vec<String> = paths.iter().map(|p| display_name(p)).collect();
        tx.copy_rich(ClipboardContent::new(names.join("\n")).with_files(paths));
    }

    pub fn paste(&mut self, moving: bool, tx: &mut Tx) {
        self.menu = None;
        if matches!(self.search, Search::Off) {
            tx.read_clipboard(move |s: &mut State, content, _| s.paste_files(content.files().to_vec(), moving));
        }
    }

    fn paste_files(&mut self, items: Vec<PathBuf>, moving: bool) {
        if items.is_empty() {
            self.notice = Some("There are no files to paste".to_owned());
            return;
        }
        let into = self.path.clone();
        let op = if moving { Op::Move { items, into } } else { Op::Copy { items, into } };
        self.act(op, false);
    }

    pub fn finish(&mut self, done: Finished) {
        match done.outcome {
            Ok(done_op) => {
                if !done.undoing
                    && let Some(undo) = done_op.undo
                {
                    self.undo.push(undo);
                }
                self.reselect = done_op
                    .results
                    .iter()
                    .filter(|p| p.parent() == Some(self.path.as_path()))
                    .filter_map(|p| p.file_name().map(|n| n.to_string_lossy().into_owned()))
                    .collect();
                self.notice = None;
            }
            Err(e) => self.notice = Some(e),
        }
        self.reload();
        if matches!(self.search, Search::Shown(_)) {
            self.query_changed();
        }
    }
}

fn hit_of(path: PathBuf) -> Hit {
    let name = path.file_name().map_or_else(|| path.to_string_lossy().into_owned(), |n| n.to_string_lossy().into_owned());
    let dir = path.parent().map_or_else(String::new, |p| p.to_string_lossy().into_owned());
    Hit { id: path.to_string_lossy().into_owned(), path, name, dir }
}

pub fn display_name(path: &Path) -> String {
    match path.file_name() {
        Some(name) => name.to_string_lossy().into_owned(),
        None => "Macintosh HD".to_owned(),
    }
}

pub fn poll(s: &mut State, clock: f64, tx: &mut Tx) -> bool {
    let mut changed = false;
    if let Some(arrival) = s.arrivals.take() {
        s.arrive(arrival, tx);
        changed = true;
    }
    if let Some(found) = s.found.take() {
        s.land(found, clock, tx);
        changed = true;
    }
    while let Some(done) = s.work.take() {
        s.finish(done);
        changed = true;
    }
    if let Some(loaded) = s.looks.take() {
        if s.looking.as_ref() == Some(&loaded.path) {
            s.looked = Some(loaded);
        }
        changed = true;
    }
    if let Some(details) = s.infos.take() {
        if s.info_for.first() == Some(&details.path) {
            s.details = Some(details);
        }
        changed = true;
    }
    if let Search::Indexing { retry_at } = s.search
        && clock >= retry_at
        && !s.found.is_pending()
    {
        s.query_changed();
    }
    changed
}

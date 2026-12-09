use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use rune::{Env, Key, KeyEvent, Mods, Runtime};

use crate::look::Body;
use crate::state::{self, State};
use crate::view;

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("zigder-test-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(dir.join("dest")).unwrap();
    fs::write(dir.join("a.txt"), "alpha").unwrap();
    fs::write(dir.join("b.txt"), "beta").unwrap();
    dir.canonicalize().unwrap()
}

fn runtime(dir: &Path) -> Runtime<State> {
    let mut rt = Runtime::new(State::at(dir.to_path_buf()), view::view, (900.0, 500.0), Env::new(false, 1.0));
    rt.use_clipboard(&rune::clipboard::memory());
    settle(&mut rt, |s| s.loaded);
    rt
}

fn settle(rt: &mut Runtime<State>, done: impl Fn(&State) -> bool) {
    let start = Instant::now();
    let mut t = 0.0;
    while !done(&rt.state) {
        assert!(start.elapsed() < Duration::from_secs(10), "timed out");
        std::thread::sleep(Duration::from_millis(5));
        t += 0.016;
        rt.update_if(|s, tx| state::poll(s, t, tx));
        rt.frame(t);
    }
}

fn idle(s: &State) -> bool {
    s.work.running == 0 && !s.arrivals.is_pending()
}

fn select(rt: &mut Runtime<State>, name: &str) {
    let name = name.to_owned();
    rt.update(move |s, _| {
        s.table.clear_selection();
        s.table.select(name);
    });
}

fn open(rt: &mut Runtime<State>, dir: PathBuf) {
    rt.update(move |s, _| s.navigate(dir));
    settle(rt, |s| s.loaded && !s.arrivals.is_pending());
}

#[test]
fn copy_then_paste_copies_the_file_into_the_open_folder() {
    let dir = scratch("paste");
    let mut rt = runtime(&dir);
    select(&mut rt, "a.txt");
    rt.update(|s, tx| s.copy_files(tx));
    rt.frame(1.0);
    open(&mut rt, dir.join("dest"));
    rt.update(|s, tx| s.paste(false, tx));
    rt.frame(1.1);
    settle(&mut rt, |s| idle(s) && s.table.is_selected("a.txt"));
    assert_eq!(fs::read_to_string(dir.join("dest/a.txt")).unwrap(), "alpha");
    assert!(dir.join("a.txt").exists(), "a copy leaves the original");
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn move_here_moves_the_file_and_undo_puts_it_back() {
    let dir = scratch("move");
    let mut rt = runtime(&dir);
    select(&mut rt, "b.txt");
    rt.update(|s, tx| s.copy_files(tx));
    rt.frame(1.0);
    open(&mut rt, dir.join("dest"));
    rt.update(|s, tx| s.paste(true, tx));
    rt.frame(1.1);
    settle(&mut rt, |s| dir.join("dest/b.txt").exists() && idle(s));
    assert!(!dir.join("b.txt").exists(), "a move removes the original");
    rt.update(|s, _| s.undo());
    settle(&mut rt, |s| dir.join("b.txt").exists() && idle(s));
    assert!(!dir.join("dest/b.txt").exists());
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn rename_selects_the_stem_and_renames_on_commit() {
    let dir = scratch("rename");
    let mut rt = runtime(&dir);
    select(&mut rt, "a.txt");
    rt.update(|s, tx| s.begin_rename(tx));
    assert_eq!(rt.state.renaming.as_deref(), Some(dir.join("a.txt").as_path()));
    assert_eq!(rt.state.new_name.selected(), "a");
    rt.update(|s, _| {
        s.new_name = rune::TextEdit::new("renamed.txt");
        s.commit_rename();
    });
    settle(&mut rt, |s| idle(s) && s.table.is_selected("renamed.txt"));
    assert!(dir.join("renamed.txt").exists());
    assert!(!dir.join("a.txt").exists());
    rt.update(|s, _| s.undo());
    settle(&mut rt, |s| dir.join("a.txt").exists() && idle(s));
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn quick_look_shows_text_then_follows_the_selection_to_a_folder() {
    let dir = scratch("look");
    fs::write(dir.join("dest/inner.txt"), "x").unwrap();
    let mut rt = runtime(&dir);
    select(&mut rt, "a.txt");
    rt.update(|s, _| s.toggle_look());
    settle(&mut rt, |s| s.looked.is_some());
    match rt.state.looked.as_ref().map(|l| &l.body) {
        Some(Body::Text { text, cut: false }) => assert_eq!(text, "alpha"),
        _ => panic!("a.txt previews as its text"),
    }
    select(&mut rt, "dest");
    rt.update(|s, _| s.follow());
    settle(&mut rt, |s| s.looked.as_ref().is_some_and(|l| l.path.ends_with("dest")));
    assert!(matches!(rt.state.looked.as_ref().map(|l| &l.body), Some(Body::Folder { items: 1 })));
    rt.update(|s, _| s.toggle_look());
    assert!(rt.state.looking.is_none() && rt.state.looked.is_none());
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn quick_look_marks_text_past_64_kb_as_cut() {
    let dir = scratch("cut");
    fs::write(dir.join("big.txt"), "z".repeat(70_000)).unwrap();
    let mut rt = runtime(&dir);
    select(&mut rt, "big.txt");
    rt.update(|s, _| s.toggle_look());
    settle(&mut rt, |s| s.looked.is_some());
    match rt.state.looked.as_ref().map(|l| &l.body) {
        Some(Body::Text { text, cut: true }) => assert_eq!(text.len(), 64 * 1024),
        _ => panic!("big.txt previews as cut text"),
    }
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn inspector_reports_a_folders_deep_size() {
    let dir = scratch("inspect");
    fs::write(dir.join("dest/inner.txt"), "x".repeat(5000)).unwrap();
    let mut rt = runtime(&dir);
    select(&mut rt, "dest");
    rt.update(|s, _| s.toggle_inspector());
    settle(&mut rt, |s| s.details.is_some());
    let d = rt.state.details.as_ref().unwrap();
    assert_eq!(d.path, dir.join("dest"));
    assert!(d.size.is_some_and(|n| n >= 5000), "deep size counts the folder's contents");
    assert_eq!(d.kind.as_deref(), Some("Folder"));
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn rename_refuses_a_name_with_a_slash() {
    let dir = scratch("badname");
    let mut rt = runtime(&dir);
    select(&mut rt, "a.txt");
    rt.update(|s, tx| s.begin_rename(tx));
    rt.update(|s, _| {
        s.new_name = rune::TextEdit::new("x/y.txt");
        s.commit_rename();
    });
    assert!(rt.state.notice.is_some());
    assert!(dir.join("a.txt").exists());
    fs::remove_dir_all(dir).unwrap();
}

fn command(rt: &mut Runtime<State>, c: char) {
    let ev = KeyEvent { key: Key::Command(c), mods: Mods { cmd: true, ..Mods::default() } };
    rt.key(ev.clone());
    rt.key_up(ev);
    rt.frame(2.0);
}

fn shows(rt: &mut Runtime<State>, key: &str) -> bool {
    rt.frame(2.0);
    rt.find(key).is_some()
}

fn double_click(rt: &mut Runtime<State>, key: &str) {
    let (x, y) = rt.find(key).unwrap_or_else(|| panic!("{key} is on screen"));
    for _ in 0..2 {
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
    }
    rt.frame(2.0);
}

fn click(rt: &mut Runtime<State>, key: &str) {
    let (x, y) = rt.find(key).unwrap_or_else(|| panic!("{key} is on screen"));
    rt.pointer_down(x, y);
    rt.pointer_up(x, y);
    rt.frame(2.0);
}

fn keyed(dir: &Path) -> Runtime<State> {
    let mut rt = runtime(dir);
    rt.on_key = Some(crate::on_key);
    rt.frame(2.0);
    rt
}

#[test]
fn command_digits_switch_between_icon_list_column_and_gallery() {
    let dir = scratch("modes");
    let mut rt = keyed(&dir);
    assert!(shows(&mut rt, "files") && !shows(&mut rt, "tile-a.txt"));
    command(&mut rt, '1');
    assert!(shows(&mut rt, "tile-a.txt") && !shows(&mut rt, "files"));
    command(&mut rt, '3');
    assert!(shows(&mut rt, "pane-here/a.txt"));
    command(&mut rt, '4');
    assert!(shows(&mut rt, "strip-a.txt") && shows(&mut rt, "gallery-caption"));
    command(&mut rt, '2');
    assert!(shows(&mut rt, "files") && !shows(&mut rt, "strip-a.txt"));
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn the_toolbar_switch_shows_the_picked_mode() {
    let dir = scratch("switch");
    let mut rt = keyed(&dir);
    click(&mut rt, "view-mode/segment0");
    assert!(shows(&mut rt, "tile-a.txt"));
    click(&mut rt, "view-mode/segment3");
    assert!(shows(&mut rt, "strip-a.txt"));
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn double_click_on_an_icon_enters_the_folder() {
    let dir = scratch("icon");
    fs::write(dir.join("dest/inner.txt"), "x").unwrap();
    let mut rt = keyed(&dir);
    command(&mut rt, '1');
    double_click(&mut rt, "tile-dest");
    settle(&mut rt, |s| s.path.ends_with("dest") && !s.arrivals.is_pending());
    assert!(shows(&mut rt, "tile-inner.txt") && !shows(&mut rt, "tile-a.txt"));
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn double_click_in_the_gallery_filmstrip_enters_the_folder() {
    let dir = scratch("gallery");
    fs::write(dir.join("dest/inner.txt"), "x").unwrap();
    let mut rt = keyed(&dir);
    command(&mut rt, '4');
    click(&mut rt, "strip-b.txt");
    assert!(rt.state.table.is_selected("b.txt"), "a click picks the cell the stage shows");
    double_click(&mut rt, "strip-dest");
    settle(&mut rt, |s| s.path.ends_with("dest") && !s.arrivals.is_pending());
    assert!(shows(&mut rt, "strip-inner.txt") && !shows(&mut rt, "strip-a.txt"));
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn column_view_opens_a_list_per_level_and_a_click_enters_a_folder() {
    let dir = scratch("column");
    fs::write(dir.join("dest/inner.txt"), "x").unwrap();
    let mut rt = keyed(&dir);
    command(&mut rt, '3');
    settle(&mut rt, |s| !s.panes.is_empty());
    click(&mut rt, "pane-here/dest");
    settle(&mut rt, |s| s.path.ends_with("dest") && !s.arrivals.is_pending());
    assert!(shows(&mut rt, "pane-here/inner.txt"), "the folder's contents fill the last column");
    assert!(shows(&mut rt, "a.txt") && shows(&mut rt, "dest"), "its parent stays open beside it");
    click(&mut rt, "b.txt");
    settle(&mut rt, |s| s.path == dir && !s.arrivals.is_pending());
    assert!(rt.state.table.is_selected("b.txt"), "a file in a parent column opens that folder with the file picked");
    fs::remove_dir_all(dir).unwrap();
}

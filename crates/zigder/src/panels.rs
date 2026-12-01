use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use rune::{El, ScrollSpec, col, el, row, text};
use rune_kit::Kit;

use crate::folder::{format_date, format_size};
use crate::look::Body;
use crate::state::{State, display_name};

const LOOK_W: f32 = 640.0;
const LOOK_H: f32 = 440.0;
const INSPECTOR_W: f32 = 260.0;
const APPLE_EPOCH: f64 = 978_307_200.0;

pub fn quick_look(s: &State, k: &Kit, layer: &mut Vec<El>) {
    let Some(path) = &s.looking else { return };
    let header = row()
        .key("look-header")
        .w_full()
        .h(36.0)
        .px(14.0)
        .center_y()
        .child(text(display_name(path)).font(k.ty.ui_medium).color(k.c.text_base).truncate());
    let body = col().key("look-body").w_full().grow(1.0).min_h(0.0).center().child(look_body(s, k, path));
    let card = col()
        .key("quick-look")
        .w(LOOK_W)
        .h(LOOK_H)
        .fill(k.c.layer_01)
        .radius(12.0)
        .border(1.0, k.c.border_muted)
        .child(header)
        .child(body)
        .label(format!("Quick Look: {}", display_name(path)));
    let card = k.elevate(card, &k.elevation.overlay);
    layer.push(row().key("look-place").pin(Some(0.0), Some(56.0), Some(0.0), None).center().child(card));
}

fn look_body(s: &State, k: &Kit, path: &Path) -> El {
    if let Some(image) = &s.look_image {
        if let Some([w, h]) = image.size() {
            let (bw, bh) = (LOOK_W - 32.0, LOOK_H - 36.0 - 24.0);
            let fit = (bw / w as f32).min(bh / h as f32).min(1.0);
            return el().key("look-image").size(w as f32 * fit, h as f32 * fit).pixels(image.pixels());
        }
        if image.error().is_none() {
            return faint("Loading…", k);
        }
    }
    match s.looked.as_ref().filter(|l| l.path == *path).map(|l| &l.body) {
        None => faint("", k),
        Some(Body::Text { text: body, cut }) => {
            let mut t = col().key("look-text").w_full().h_full().px(16.0).py(8.0).scroll(ScrollSpec::default()).child(
                text(body.clone()).font(k.ty.mono).color(k.c.text_base).wrap().selectable(true),
            );
            if *cut {
                t = t.child(text("Only the first 64 KB is shown.").font(k.ty.text_small).color(k.c.text_faint));
            }
            t
        }
        Some(Body::Folder { items }) => summary(path, &count(*items), k),
        Some(Body::Plain) => summary(path, "No preview", k),
    }
}

fn summary(path: &Path, line: &str, k: &Kit) -> El {
    col()
        .key("look-summary")
        .gap(6.0)
        .center()
        .child(text(display_name(path)).font(k.ty.body_medium).color(k.c.text_base))
        .child(text(line.to_owned()).font(k.ty.text_small).color(k.c.text_muted))
}

fn faint(label: &str, k: &Kit) -> El {
    text(label.to_owned()).font(k.ty.text_small).color(k.c.text_faint)
}

pub fn inspector(s: &State, k: &Kit) -> El {
    let mut pane = col()
        .key("inspector")
        .w(INSPECTOR_W)
        .h_full()
        .min_h(0.0)
        .fill(k.c.layer_01)
        .border(1.0, k.c.border_muted)
        .px(14.0)
        .py(12.0)
        .gap(4.0)
        .scroll(ScrollSpec::default())
        .label("Info");
    match s.info_for.as_slice() {
        [] => {}
        [one] => {
            pane = pane.child(text(display_name(one)).font(k.ty.body_medium).color(k.c.text_base).wrap());
            pane = facts(pane, s, one, k);
        }
        many => {
            let shallow: u64 = s.rows.iter().filter(|r| many.contains(&s.path.join(&r.entry.name))).map(|r| r.entry.size).sum();
            pane = pane
                .child(text(format!("{} Items", many.len())).font(k.ty.body_medium).color(k.c.text_base))
                .child(fact("Size", format_size(shallow), k));
        }
    }
    pane
}

fn facts(mut pane: El, s: &State, path: &Path, k: &Kit) -> El {
    let Some(d) = s.details.as_ref().filter(|d| d.path == path) else {
        return pane.child(faint("Loading…", k));
    };
    let now = SystemTime::now();
    pane = pane.child(section("General", k));
    if let Some(kind) = &d.kind {
        pane = pane.child(fact("Kind", kind.to_string(), k));
    }
    if let Some(e) = &d.entry {
        let size = match d.size {
            Some(deep) => format!("{} on disk", format_size(deep)),
            None if e.is_dir() => "--".to_owned(),
            None => format_size(e.size),
        };
        pane = pane.child(fact("Size", size, k));
        if let Some(children) = e.children {
            pane = pane.child(fact("Contains", count(children as usize), k));
        }
    }
    if let Some(dir) = path.parent() {
        pane = pane.child(fact("Where", dir.to_string_lossy().into_owned(), k));
    }
    if let Some(e) = &d.entry {
        pane = pane.child(fact("Created", format_date(e.created, now), k)).child(fact("Modified", format_date(e.modified, now), k));
        if let Some(added) = e.added {
            pane = pane.child(fact("Added", format_date(added, now), k));
        }
        if e.locked {
            pane = pane.child(fact("Locked", "Yes".to_owned(), k));
        }
    }
    let m = &d.meta;
    let mut more = Vec::new();
    if let Some((w, h)) = m.pixels {
        more.push(("Dimensions", format!("{w} × {h}")));
    }
    if let Some(space) = &m.color_space {
        more.push(("Color space", space.clone()));
    }
    if let Some(pages) = m.pages {
        more.push(("Pages", pages.to_string()));
    }
    if let Some(secs) = m.duration {
        more.push(("Duration", duration(secs)));
    }
    if let Some(version) = &m.version {
        more.push(("Version", version.clone()));
    }
    if let Some(last) = m.last_used {
        let at = UNIX_EPOCH + Duration::from_secs_f64((last + APPLE_EPOCH).max(0.0));
        more.push(("Last opened", format_date(at, now)));
    }
    if !more.is_empty() {
        pane = pane.child(section("More Info", k));
        for (label, value) in more {
            pane = pane.child(fact(label, value, k));
        }
    }
    pane
}

fn section(title: &str, k: &Kit) -> El {
    row().key(format!("sec-{title}")).w_full().pt(12.0).pb(2.0).child(text(title.to_owned()).font(k.ty.small_medium).color(k.c.text_muted))
}

fn fact(label: &str, value: String, k: &Kit) -> El {
    col()
        .key(format!("fact-{label}"))
        .w_full()
        .gap(1.0)
        .child(text(label.to_owned()).font(k.ty.text_small).color(k.c.text_faint))
        .child(text(value).font(k.ty.text_small).color(k.c.text_base).wrap().selectable(true))
}

fn duration(secs: f64) -> String {
    let total = secs.round() as u64;
    let (h, m, s) = (total / 3600, total / 60 % 60, total % 60);
    if h > 0 { format!("{h}:{m:02}:{s:02}") } else { format!("{m:02}:{s:02}") }
}

pub fn count(n: usize) -> String {
    if n == 1 { "1 item".to_owned() } else { format!("{n} items") }
}

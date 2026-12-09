use std::borrow::Cow;

use rune::{El, GrowthSpec, Icon, PointerPress, ScrollSpec, Tx, col, el, icon, row, text};
use rune_kit::{Kit, TableStyle, file_icon, glyphs};

use crate::folder::{Pane, Row};
use crate::state::State;

const TILE_W: f32 = 92.0;
const PLATE: f32 = 61.0;
const TILE_ICON: f32 = 49.0;
const TILE_H: f32 = PLATE + 26.0;
const TILE_GAP: f32 = 8.0;
const GRID_PAD: f32 = 14.0;
const STRIP_H: f32 = 84.0;
const CELL: f32 = 72.0;
const WELL: f32 = 50.0;
const HERO: f32 = 160.0;
const COLUMN_W: f32 = 188.0;
const COLUMN_ROW_H: f32 = 24.0;

fn icon_columns(width: f32) -> usize {
    ((TILE_W.max(width - 2.0 * GRID_PAD) / (TILE_W + TILE_GAP)).floor() as usize).max(1)
}

fn glyph(r: &Row) -> &'static Icon {
    if r.is_folder() { &glyphs::FOLDER } else { file_icon(&r.entry.name) }
}

fn item(el: El, name: &str) -> El {
    let (pick, open, menu) = (name.to_owned(), name.to_owned(), name.to_owned());
    el.label(name.to_owned())
        .on_press(move |s: &mut State| s.pick(&pick))
        .on_double_press_tx(move |s: &mut State, tx: &mut Tx| s.open(&open, tx))
        .on_secondary_press(move |s: &mut State, p: PointerPress, _: &mut Tx| {
            if !s.table.is_selected(&menu) {
                s.table.select(menu.clone());
            }
            s.menu = Some(p);
        })
}

fn tile(s: &State, i: usize, k: &Kit) -> El {
    let r = &s.rows[i];
    let chosen = s.table.is_selected(&r.entry.name);
    let sel = TableStyle::from_kit(k).selected;
    let mut plate = row().size(PLATE, PLATE).center().radius(8.0).child(icon(glyph(r), TILE_ICON).color(k.c.icon_base));
    let mut label = row()
        .max_w(TILE_W - 6.0)
        .px(6.0)
        .py(1.5)
        .radius(5.0)
        .child(text(r.entry.name.clone()).font(k.ty.small).color(k.c.text_base).truncate_middle());
    if chosen {
        plate = plate.fill(sel);
        label = label.fill(sel);
    }
    let tile = col().key(format!("tile-{}", r.entry.name)).role("button").size(TILE_W, TILE_H).gap(4.0).center().child(plate).child(label);
    item(tile, &r.entry.name)
}

pub fn icons(s: &State, k: &Kit) -> El {
    let cols = icon_columns(s.width);
    let lines = s.rows.len().div_ceil(cols);
    let k = k.clone();
    let rows = col().key("icon-rows").w_full().gap(10.0).growth(GrowthSpec::default()).virtual_rows(
        lines,
        TILE_H + 10.0,
        move |_: &State, i| Cow::Owned(format!("line-{cols}-{i}")),
        move |s: &State, i| {
            let end = ((i + 1) * cols).min(s.rows.len());
            row().w_full().h(TILE_H).gap(TILE_GAP).children((i * cols..end).map(|j| tile(s, j, &k)))
        },
    );
    col().key("icons").w_full().grow(1.0).min_h(0.0).padding(GRID_PAD).scroll(ScrollSpec::default()).child(rows)
}

fn hero(s: &State, k: &Kit) -> El {
    let Some(r) = s.cursor_row() else { return el() };
    if let Some((_, image)) = &s.hero
        && let Some([w, h]) = image.size()
    {
        let fit = ((s.width - 64.0).max(HERO) / w as f32).min(320.0 / h as f32).min(1.0);
        return el().key("gallery-image").size(w as f32 * fit, h as f32 * fit).radius(4.0).pixels(image.pixels());
    }
    let caption = col()
        .key("gallery-caption")
        .gap(2.0)
        .center()
        .child(text(r.entry.name.clone()).font(k.ty.body_medium).color(k.c.text_base).truncate_middle())
        .child(text(format!("{} · {}", r.kind, r.size)).font(k.ty.text_small).color(k.c.text_muted));
    col().gap(12.0).center().child(icon(glyph(r), HERO).color(k.c.icon_base)).child(caption)
}

fn cell(s: &State, i: usize, k: &Kit) -> El {
    let r = &s.rows[i];
    let chosen = s.table.is_selected(&r.entry.name);
    let mut well = row().size(WELL, WELL).center().radius(8.0).child(icon(glyph(r), 38.0).color(k.c.icon_base));
    if chosen {
        well = well.fill(TableStyle::from_kit(k).selected).border(1.5, k.c.border_focus);
    }
    let ink = if chosen { k.c.text_base } else { k.c.text_muted };
    let label = row().max_w(CELL - 4.0).center().child(text(r.entry.name.clone()).font(k.ty.text_xsmall).color(ink).truncate_middle());
    let cell = col().key(format!("strip-{}", r.entry.name)).role("button").size(CELL, CELL).gap(3.0).center().child(well).child(label);
    item(cell, &r.entry.name)
}

pub fn gallery(s: &State, k: &Kit) -> El {
    let stage = col().key("gallery-stage").w_full().grow(1.0).min_h(0.0).padding(24.0).center().child(hero(s, k));
    let strip = row()
        .key("filmstrip")
        .w_full()
        .h(STRIP_H)
        .px(12.0)
        .py(6.0)
        .gap(6.0)
        .center_y()
        .fill(k.c.layer_01)
        .scroll_x()
        .children((0..s.rows.len()).map(|i| cell(s, i, k)));
    col().key("gallery").w_full().grow(1.0).min_h(0.0).child(stage).child(strip)
}

fn column_row(r: &Row, chosen: bool, focused: bool, k: &Kit) -> El {
    let name = r.entry.name.as_str();
    let mut e = row()
        .w_full()
        .h(COLUMN_ROW_H)
        .px(6.0)
        .gap(6.0)
        .center_y()
        .radius(6.0)
        .role("row")
        .label(name.to_owned())
        .child(icon(glyph(r), 16.0).color(k.c.icon_muted))
        .child(text(name.to_owned()).font(k.ty.body).color(k.c.text_base).truncate_middle().grow(1.0).min_w(0.0));
    if r.is_folder() {
        e = e.child(icon(&glyphs::CARET_RIGHT, 10.0).color(k.c.icon_faint));
    }
    if chosen {
        e = e.fill(if focused { TableStyle::from_kit(k).selected } else { k.c.hover });
    }
    e
}

fn pane_list(
    key: String,
    len: usize,
    k: &Kit,
    name: impl for<'a> Fn(&'a State, usize) -> &'a str + 'static,
    build: impl Fn(&State, usize, &Kit) -> El + 'static,
) -> El {
    let k = k.clone();
    let rows = col()
        .w_full()
        .growth(GrowthSpec::default())
        .virtual_rows(len, COLUMN_ROW_H, move |s: &State, i| Cow::Borrowed(name(s, i)), move |s: &State, i| build(s, i, &k));
    col().key(key).w(COLUMN_W).h_full().px(6.0).py(4.0).scroll(ScrollSpec::default()).child(rows)
}

fn ancestor(at: usize, pane: &Pane, k: &Kit) -> El {
    pane_list(
        format!("pane-{at}"),
        pane.rows.len(),
        k,
        move |s: &State, i| s.panes.get(at).and_then(|p| p.rows.get(i)).map_or("", |r| r.entry.name.as_str()),
        move |s: &State, i, k: &Kit| {
            let pane = &s.panes[at];
            let r = &pane.rows[i];
            let (path, name, folder) = (pane.path.clone(), r.entry.name.clone(), r.is_folder());
            column_row(r, pane.chosen == name, false, k).on_press(move |s: &mut State| s.choose_in_pane(&path, &name, folder))
        },
    )
}

fn here(s: &State, k: &Kit) -> El {
    pane_list(
        "pane-here".to_owned(),
        s.rows.len(),
        k,
        |s: &State, i| s.rows.get(i).map_or("", |r| r.entry.name.as_str()),
        |s: &State, i, k: &Kit| {
            let r = &s.rows[i];
            item(column_row(r, s.table.is_selected(&r.entry.name), true, k), &r.entry.name)
        },
    )
}

pub fn columns(s: &State, k: &Kit) -> El {
    let shown = ((s.width / COLUMN_W).floor() as usize).max(2);
    let skip = (s.panes.len() + 1).saturating_sub(shown);
    let mut strip = row().key("columns").w_full().grow(1.0).min_h(0.0);
    for (at, pane) in s.panes.iter().enumerate().skip(skip) {
        strip = strip.child(ancestor(at, pane, k)).child(el().w(1.0).h_full().fill(k.c.border_weak));
    }
    strip.child(here(s, k))
}

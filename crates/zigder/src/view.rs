use std::borrow::Cow;
use std::path::PathBuf;

use finder_fs::sidebar::Listed;
use rune::{Align, Cx, El, Icon, Tx, col, row, text};
use rune_kit::shell::{Sidebar, SidebarRow, SidebarSection, SplitView, Toolbar};
use rune_kit::{
    Button, ButtonVariant, Cell, Dialog, IconButton, IconButtonVariant, Kit, MenuItem, SegmentedControl, Table, TableColumn, TextInput, context_menu,
    glyphs,
};

use crate::folder::{Column, format_size};
use crate::modes;
use crate::panels::{self, count};
use crate::state::{Search, State, ViewMode, display_name};

static BACK: Icon = Icon {
    name: "zigder-back",
    view: 16.0,
    body: r#"<path d="M10 3.5L5.5 8L10 12.5" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" fill="none"/>"#,
};
static FORWARD: Icon = Icon {
    name: "zigder-forward",
    view: 16.0,
    body: r#"<path d="M6 3.5L10.5 8L6 12.5" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" fill="none"/>"#,
};
static DISK: Icon = Icon {
    name: "zigder-disk",
    view: 16.0,
    body: r#"<rect x="2.5" y="4.5" width="11" height="7" rx="1.5" stroke="currentColor" stroke-width="1.2" fill="none"/><circle cx="11" cy="9" r="0.8" fill="currentColor"/>"#,
};

pub fn view(s: &State, cx: &mut Cx<State>) -> El {
    let k = Kit::neutral(cx.system_dark());
    let mut layer = Vec::new();
    let searching = !matches!(s.search, Search::Off);
    let body = if searching { results(s, &k) } else { browser(s, &k) };
    let body = menu(s, &k, body, &mut layer);
    rename_dialog(s, &k, &mut layer);
    let mut main = col().key("main").w_full().h_full().min_h(0.0).on_layout(|s: &mut State, r: [f32; 4]| s.width = r[2]).child(body);
    if !searching {
        main = main.child(path_bar(s, &k));
    }
    let main = main.child(status(s, &k));
    let mut main = row().key("with-inspector").w_full().h_full().min_h(0.0).child(main.grow(1.0).min_w(0.0));
    if s.inspector {
        main = main.child(panels::inspector(s, &k));
    }
    panels::quick_look(s, &k, &mut layer);
    let page = SplitView::new(main)
        .sidebar(&s.sidebar, |s: &mut State| &mut s.sidebar, sidebar(s, &k))
        .toolbar(toolbar(s, &k))
        .titlebar_inset(cx.titlebar_inset())
        .build(&k);
    rune_kit::root(page, layer)
}

fn menu(s: &State, k: &Kit, body: El, layer: &mut Vec<El>) -> El {
    let any = !s.selected_paths().is_empty();
    let browsing = matches!(s.search, Search::Off);
    let mut m = context_menu("item-menu", body, s.menu)
        .item(MenuItem::new("Open").shortcut("⌘↓").disabled(!any).on_select_tx(|s: &mut State, tx: &mut Tx| s.open_selected(tx)))
        .item(MenuItem::new("Show in Finder").disabled(!any).on_select_tx(|s: &mut State, tx: &mut Tx| s.reveal(tx)))
        .separator()
        .item(MenuItem::new("Move to Trash").shortcut("⌘⌫").disabled(!any).on_select(|s: &mut State| s.trash()))
        .separator()
        .item(MenuItem::new("Rename…").shortcut("↩").disabled(s.selected_paths().len() != 1).on_select_tx(|s: &mut State, tx: &mut Tx| s.begin_rename(tx)))
        .item(MenuItem::new("Duplicate").shortcut("⌘D").disabled(!any).on_select(|s: &mut State| s.duplicate()))
        .separator()
        .item(MenuItem::new("Copy").shortcut("⌘C").disabled(!any).on_select_tx(|s: &mut State, tx: &mut Tx| s.copy_files(tx)))
        .item(MenuItem::new("Copy Path").shortcut("⌥⌘C").disabled(!any).on_select_tx(|s: &mut State, tx: &mut Tx| s.copy_paths(tx)));
    if browsing {
        m = m
            .item(MenuItem::new("Paste").shortcut("⌘V").on_select_tx(|s: &mut State, tx: &mut Tx| s.paste(false, tx)))
            .item(MenuItem::new("Move Here").shortcut("⌥⌘V").on_select_tx(|s: &mut State, tx: &mut Tx| s.paste(true, tx)))
            .separator()
            .item(MenuItem::new("New Folder").shortcut("⇧⌘N").on_select(|s: &mut State| s.new_folder()));
    }
    m.on_close(|s: &mut State| s.menu = None).build(k, layer).w_full().grow(1.0).min_h(0.0)
}

fn rename_dialog(s: &State, k: &Kit, layer: &mut Vec<El>) {
    let Some(path) = &s.renaming else { return };
    let field = TextInput::new(&s.new_name)
        .label("Name")
        .on_edit(|s: &mut State| &mut s.new_name)
        .on_submit(|s: &mut State, _| s.commit_rename())
        .build(k)
        .key("rename");
    let actions = row()
        .w_full()
        .gap(8.0)
        .justify_end()
        .child(Button::new("Cancel").variant(ButtonVariant::Ghost).on_press(|s: &mut State| s.renaming = None).build(k).key("rename-cancel"))
        .child(Button::new("Rename").on_press(|s: &mut State| s.commit_rename()).build(k).key("rename-ok"));
    Dialog::new("rename-dialog", format!("Rename “{}”", display_name(path)))
        .width(380.0)
        .fit()
        .open(true)
        .on_close(|s: &mut State| s.renaming = None)
        .child(col().w_full().padding(16.0).gap(12.0).child(field).child(actions))
        .build(k, layer);
}

fn path_bar(s: &State, k: &Kit) -> El {
    let mut bar = row().key("path-bar").w_full().h(24.0).px(12.0).gap(4.0).center_y();
    let mut crumbs: Vec<PathBuf> = s.path.ancestors().map(PathBuf::from).collect();
    crumbs.reverse();
    let last = crumbs.len().saturating_sub(1);
    for (i, crumb) in crumbs.into_iter().enumerate() {
        if i > 0 {
            bar = bar.child(text("›").font(k.ty.text_small).color(k.c.text_faint));
        }
        let color = if i == last { k.c.text_base } else { k.c.text_muted };
        let label = text(display_name(&crumb)).font(k.ty.text_small).color(color).truncate();
        let mut crumb_el = row().key(format!("crumb-{i}")).child(label).on_press(move |s: &mut State| s.navigate(crumb.clone()));
        if i != last {
            crumb_el = crumb_el.shrink();
        }
        bar = bar.child(crumb_el);
    }
    bar
}

fn toolbar(s: &State, k: &Kit) -> Toolbar {
    let nav = row()
        .gap(2.0)
        .center_y()
        .child(
            IconButton::new(&BACK)
                .variant(IconButtonVariant::GhostMuted)
                .label("Back")
                .disabled(s.at == 0)
                .on_press(|s: &mut State| s.back())
                .build(k)
                .key("back"),
        )
        .child(
            IconButton::new(&FORWARD)
                .variant(IconButtonVariant::GhostMuted)
                .label("Forward")
                .disabled(s.at + 1 >= s.history.len())
                .on_press(|s: &mut State| s.forward())
                .build(k)
                .key("forward"),
        )
        .child(text(display_name(&s.path)).font(k.ty.ui_medium).color(k.c.text_base).truncate());
    let search = TextInput::new(&s.query)
        .label("Search")
        .placeholder("Search")
        .width(Some(220.0))
        .on_edit(|s: &mut State| &mut s.query)
        .on_change(|s: &mut State, _| s.query_changed())
        .build(k)
        .key("search");
    let labels: Vec<&str> = ViewMode::ALL.iter().map(|m| m.label()).collect();
    let modes = SegmentedControl::new(&labels, ViewMode::ALL.iter().position(|&m| m == s.mode))
        .label("View")
        .fit()
        .on_pick(|s: &mut State, i, _| s.set_mode(ViewMode::ALL[i]))
        .build(k)
        .key("view-mode");
    Toolbar::new().leading(nav).trailing(row().gap(8.0).center_y().child(modes).child(search))
}

fn place_row(place: &Listed, s: &State, k: &Kit, key: String) -> Option<El> {
    let path: PathBuf = place.path.clone()?;
    let selected = matches!(s.search, Search::Off) && s.path == path;
    let icon = if path.parent().is_none() || path.starts_with("/Volumes") { &DISK } else { &glyphs::FOLDER };
    Some(
        SidebarRow::new(place.title.clone())
            .icon(icon)
            .selected(selected)
            .on_select(move |s: &mut State, _| s.navigate(path.clone()))
            .build(k)
            .key(key),
    )
}

fn sidebar(s: &State, k: &Kit) -> El {
    let section = |title: &str, places: &[Listed], prefix: &str| {
        SidebarSection::new(title).rows(places.iter().enumerate().filter_map(|(i, p)| place_row(p, s, k, format!("{prefix}{i}"))))
    };
    let mut bar = Sidebar::new().label("Places").section(section("Favorites", &s.favorites, "fav-"));
    if s.locations.iter().any(|p| p.path.is_some()) {
        bar = bar.section(section("Locations", &s.locations, "loc-"));
    }
    bar.build(k)
}

fn columns(table: Table<State>) -> Table<State> {
    table
        .column(TableColumn::new(Column::Name.id(), "Name").flex(2.0).min(160.0).sortable())
        .column(TableColumn::new(Column::Date.id(), "Date Modified").width(170.0).min(110.0).max(260.0).sortable())
        .column(TableColumn::new(Column::Size.id(), "Size").width(90.0).min(60.0).max(160.0).align(Align::End).sortable())
        .column(TableColumn::new(Column::Kind.id(), "Kind").flex(1.0).min(90.0).max(280.0).sortable())
}

fn browser(s: &State, k: &Kit) -> El {
    if s.loaded && s.rows.is_empty() && s.mode != ViewMode::Column {
        return empty("Empty Folder", k);
    }
    match s.mode {
        ViewMode::List => files(s, k),
        ViewMode::Icon => modes::icons(s, k),
        ViewMode::Column => modes::columns(s, k),
        ViewMode::Gallery => modes::gallery(s, k),
    }
}

fn files(s: &State, k: &Kit) -> El {
    let table = Table::new(
        |s: &State| &s.table,
        |s: &mut State| &mut s.table,
        |s: &State| s.rows.len(),
        |s: &State, i| Cow::Borrowed(s.rows[i].entry.name.as_str()),
    )
    .name("Files");
    columns(table)
        .cell(|s: &State, i, column| {
            let r = &s.rows[i];
            match Column::from_id(column) {
                Column::Name => Cell::text(r.entry.name.as_str()),
                Column::Date => Cell::text(r.date.as_str()).muted(),
                Column::Size => Cell::text(r.size.as_str()).muted(),
                Column::Kind => Cell::text(&*r.kind).muted(),
            }
        })
        .on_sort(|s: &mut State, column, dir, _| s.sort_by(column, dir))
        .on_open(|s: &mut State, _, tx| s.begin_rename(tx))
        .on_select(|s: &mut State, _, _| s.follow())
        .row(|s: &State, i, r| {
            let id = s.rows[i].entry.name.clone();
            let open = id.clone();
            r.on_double_press_tx(move |s: &mut State, tx: &mut Tx| s.open(&open, tx)).on_secondary_press(move |s: &mut State, p, _| {
                if !s.table.is_selected(&id) {
                    s.table.select(id.clone());
                }
                s.menu = Some(p);
            })
        })
        .build(s, k)
        .key("files")
        .grow(1.0)
        .min_h(0.0)
}

fn results(s: &State, k: &Kit) -> El {
    match &s.search {
        Search::Shown(hits) if !hits.is_empty() => {}
        Search::Shown(_) => return empty("No Results", k),
        Search::Indexing { .. } => return empty("Indexing…", k),
        Search::Waiting | Search::Off => return empty("", k),
    }
    Table::new(
        |s: &State| &s.hits_table,
        |s: &mut State| &mut s.hits_table,
        |s: &State| if let Search::Shown(h) = &s.search { h.len() } else { 0 },
        |s: &State, i| match &s.search {
            Search::Shown(h) => Cow::Borrowed(h[i].id.as_str()),
            _ => Cow::Borrowed(""),
        },
    )
    .name("Search results")
    .column(TableColumn::new("name", "Name").flex(1.0).min(160.0))
    .column(TableColumn::new("where", "Where").flex(2.0).min(160.0))
    .cell(|s: &State, i, column| {
        let Search::Shown(h) = &s.search else { return Cell::text("") };
        match column {
            "name" => Cell::text(h[i].name.as_str()),
            _ => Cell::text(h[i].dir.as_str()).muted(),
        }
    })
    .on_open(|s: &mut State, _, tx| s.begin_rename(tx))
    .on_select(|s: &mut State, _, _| s.follow())
    .row(|s: &State, i, r| {
        let Search::Shown(h) = &s.search else { return r };
        let id = h[i].id.clone();
        let open = id.clone();
        r.on_double_press_tx(move |s: &mut State, tx: &mut Tx| s.open_hit(&open, tx)).on_secondary_press(move |s: &mut State, p, _| {
            if !s.hits_table.is_selected(&id) {
                s.hits_table.select(id.clone());
            }
            s.menu = Some(p);
        })
    })
    .build(s, k)
    .key("hits")
    .grow(1.0)
    .min_h(0.0)
}

fn empty(label: &str, k: &Kit) -> El {
    col().key("empty").w_full().grow(1.0).min_h(0.0).center().child(text(label.to_owned()).font(k.ty.ui).color(k.c.text_faint))
}

fn status(s: &State, k: &Kit) -> El {
    let line = match (&s.notice, &s.search) {
        (Some(notice), _) => notice.clone(),
        (None, Search::Shown(hits)) => count(hits.len()),
        (None, Search::Off) if s.table.selected_len() > 1 => format!("{} of {} selected", s.table.selected_len(), s.rows.len()),
        (None, Search::Off) => match s.free {
            Some(free) => format!("{}, {} available", count(s.rows.len()), format_size(free)),
            None => count(s.rows.len()),
        },
        (None, _) => String::new(),
    };
    row().key("status").w_full().h(24.0).px(12.0).center().child(text(line).font(k.ty.text_small).color(k.c.text_muted))
}

mod engine;
mod folder;
mod state;
mod view;
mod work;

#[cfg(test)]
mod tests;

use rune::{AppSpec, Chrome, Key, KeyEvent, Tx};

use crate::state::State;

fn on_key(s: &mut State, ev: &KeyEvent, tx: &mut Tx) -> bool {
    if s.renaming.is_some() {
        return false;
    }
    if tx.focused() != Some("search") {
        if ev.key == Key::Enter && !ev.mods.cmd {
            s.begin_rename(tx);
            return true;
        }
        if ev.is_command('c') && !ev.mods.alt {
            s.copy_files(tx);
            return true;
        }
        if ev.is_command('v') {
            s.paste(ev.mods.alt, tx);
            return true;
        }
        if ev.key == Key::Backspace && ev.mods.cmd {
            s.trash();
            return true;
        }
        if ev.is_command('d') {
            s.duplicate();
            return true;
        }
        if ev.is_command('n') && ev.mods.shift {
            s.new_folder();
            return true;
        }
        if ev.is_command('z') && !ev.mods.shift {
            s.undo();
            return true;
        }
        if ev.is_command('c') && ev.mods.alt {
            s.copy_paths(tx);
            return true;
        }
        if ev.key == Key::Down && ev.mods.cmd {
            s.open_selected(tx);
            return true;
        }
    }
    if rune_kit::shell::is_sidebar_toggle(ev) {
        s.sidebar.toggle();
        return true;
    }
    if ev.is_command('[') {
        s.back();
        return true;
    }
    if ev.is_command(']') {
        s.forward();
        return true;
    }
    if ev.key == Key::Up && ev.mods.cmd {
        s.up();
        return true;
    }
    if ev.is_command('r') {
        s.reload();
        return true;
    }
    false
}

fn main() {
    rune::prewarm_gpu();
    let spec = AppSpec {
        setup: Some(|s: &mut State, waker| s.wire(waker)),
        poll: Some(state::poll),
        on_key: Some(on_key),
        min_size: Some((520.0, 320.0)),
        ..AppSpec::new("zigder", (1100.0, 680.0), State::new, view::view)
    };
    let chrome = Chrome { full_size_content: true, traffic_lights: Some((16.0, 18.0)), drag_regions: true };
    let app = rune::App::new(spec).chrome(chrome);
    let handle = app.handle();
    app.on_ready(move |_| handle.update(|s: &mut State, _| s.ready())).run();
}

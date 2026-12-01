use std::sync::mpsc::{Receiver, Sender, channel};

use finder_fs::ops::{self, Conflict, Done, Op};
use rune::Waker;

pub struct Finished {
    pub undoing: bool,
    pub outcome: Result<Done, String>,
}

pub struct Work {
    sender: Sender<Finished>,
    finished: Receiver<Finished>,
    waker: Option<Waker>,
    pub running: usize,
}

impl Default for Work {
    fn default() -> Work {
        let (sender, finished) = channel();
        Work { sender, finished, waker: None, running: 0 }
    }
}

impl Work {
    pub fn set_waker(&mut self, waker: Waker) {
        self.waker = Some(waker);
    }

    pub fn run(&mut self, op: Op, undoing: bool) -> Result<(), String> {
        let sender = self.sender.clone();
        let waker = self.waker.clone();
        rune::task::spawn("file-op", move || {
            let outcome = ops::perform(op, Conflict::KeepBoth).map_err(|e| e.to_string());
            if sender.send(Finished { undoing, outcome }).is_ok()
                && let Some(wake) = waker
            {
                wake();
            }
        })
        .map_err(|e| e.to_string())?;
        self.running += 1;
        Ok(())
    }

    pub fn take(&mut self) -> Option<Finished> {
        let finished = self.finished.try_recv().ok()?;
        self.running = self.running.saturating_sub(1);
        Some(finished)
    }
}
